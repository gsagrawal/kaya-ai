# 03 · Architecture

Status: proposed · Depends on spikes S1–S7 ([08](08-feasibility-and-risks.md#spikes)).

## 1. System context

```mermaid
flowchart LR
  subgraph Phone["iPhone (trusted)"]
    HK[(HealthKit)]
    APP["Kaya iOS app<br/>read-only, no third-party code"]
    HK --> APP
  end

  subgraph Vercel["Vercel Hobby (free): two projects, one repo"]
    ING["kaya-ingest<br/>FastAPI: POST /v1/batches"]
    MCP["kaya-mcp<br/>FastMCP: POST /mcp"]
  end

  subgraph Supabase["Supabase project (free tier)"]
    subgraph PG["Postgres"]
      RAW["health schema<br/>(private tables, RLS on)"]
      API["api schema<br/>(read-only views)"]
      RAW --> API
    end
  end

  APP -- "HTTPS, Bearer INGEST_TOKEN" --> ING
  ING -- "pooler, role: ingest_writer" --> RAW
  CL["Claude web and mobile<br/>custom connector"] -- "HTTPS, Bearer MCP_TOKEN" --> MCP
  MCP -- "pooler, role: mcp_reader<br/>SELECT on api views only" --> API
```

## 2. Components

| Component | Responsibility | Runs on | Talks to |
|---|---|---|---|
| Kaya iOS app ([11](11-ios-app-design.md)) | Reads HealthKit, builds `kaya.v1` batches, sends them, advances anchors only on acknowledgement | iPhone (installed from Xcode, free signing) | Ingest service |
| Ingest service (`kaya-ingest`) | Authenticate, size-check, validate, upsert on stable keys, window-replace, soft-delete, log | Vercel Hobby, Python (FastAPI) | Postgres as `ingest_writer` through the Supabase pooler |
| Postgres `health` schema | System of record for samples; RLS on all tables; not exposed through the Data API | Supabase | – |
| Postgres `api` schema | Views that implement rollups and expose only numbers, dates and enums | Supabase | – |
| MCP service (`kaya-mcp`) | Stateless Streamable HTTP MCP server; 8 read-only tools | Vercel Hobby, Python (FastMCP with `stateless_http`) | Postgres as `mcp_reader` through the pooler |
| Scheduled jobs | Purge raw payloads after 14 days; keep-alive; optional staleness alert | `pg_cron` if available on Free, or GitHub Actions | Postgres |

## 3. Trust boundaries

1. **Phone → ingest:** public internet, authenticated by a static secret kept in the iOS Keychain; TLS only.
2. **Claude → MCP:** Anthropic's cloud calls your URL; authenticated by a different static secret. Tool results flow into the conversation, so they are treated as data the model will read and are constrained to numbers, dates and enums.
3. **Services → Postgres:** two distinct database roles with disjoint privileges, held by two separate Vercel projects, so the ingest service never has the reader credential and the MCP service never has the writer credential. The all-powerful `service_role` key is not used by either service.
4. **Public repo:** contains design, code and synthetic fixtures only.

## 4. Data flows

### 4.1 Sync (steady state)

```mermaid
sequenceDiagram
  participant HK as HealthKit
  participant APP as iOS app
  participant ING as Ingest service
  participant DB as Postgres
  Note over APP: trigger: launch, observer, background refresh, unlock, manual
  APP->>HK: query changes since stored anchor (or hourly statistics window)
  HK-->>APP: samples, deleted UUIDs
  APP->>ING: POST kaya.v1 batch (Bearer token)
  ING->>ING: check token, size, schema; validate items
  ING->>DB: BEGIN; insert ingest_batch, raw_payload; upsert rows; mark deletes; COMMIT
  ING-->>APP: 200 {received, upserted, deleted, rejected}
  APP->>APP: store new anchor (only now)
```

A 2xx is returned only after the transaction commits. A failure returns a 5xx and the app keeps its old anchor, so it resends; replays are harmless because every write is keyed ([05](05-ingestion-design.md#5-idempotency)).

### 4.2 Question answered by Claude

```mermaid
sequenceDiagram
  participant U as You
  participant C as Claude
  participant M as MCP service
  participant DB as Postgres
  U->>C: "How was my sleep and resting HR last month?"
  C->>M: tools/call get_sleep, get_metric_trend (Bearer token)
  M->>M: check token, validate arguments, apply row caps
  M->>DB: SELECT from api views (parameterised)
  M->>DB: insert mcp_audit row
  M-->>C: compact JSON with units and a _meta block
  C-->>U: Answer
```

## 5. Freshness and the phone

Data reaches the database only when the app runs, and the app can read HealthKit only while the phone is unlocked. Freshness therefore depends on which triggers are available ([11 §5.4](11-ios-app-design.md#54-background-strategy-under-free-signing)). Completeness does not: anchors and trailing windows mean any gap is filled the next time the app runs. `get_sync_status` lets Claude say how stale the data is.

## 6. Environments and configuration

| Item | Value | Where it lives |
|---|---|---|
| `INGEST_TOKEN`, `INGEST_TOKEN_NEXT` | 256-bit random secrets (two slots for rotation) | Vercel env vars (ingest project); iOS Keychain (entered once) |
| `MCP_TOKEN`, `MCP_TOKEN_NEXT` | different 256-bit secrets | Vercel env vars (MCP project); Claude connector API-key field |
| `INGEST_DB_URL` | connection string for `ingest_writer` through the Supabase pooler (transaction mode) | Vercel env var, ingest project only |
| `MCP_DB_URL` | connection string for `mcp_reader` through the pooler | Vercel env var, MCP project only |
| `USER_TZ` | default `Asia/Kolkata`; **fallback only** for items without a UTC offset (the app always sends one) | env var |
| Environments | `local` (Supabase CLI for Postgres, `uvicorn` for the services, iOS Simulator and synthetic fixtures), `prod` (one Supabase project, two Vercel projects). No staging, to stay within free tiers | – |

Secrets never appear in the repo; `.env.example` lists names only, and iOS signing identifiers live in an ignored `.xcconfig`.

## 7. Observability

| Signal | Where | Use |
|---|---|---|
| Ingest batches (time, stream, counts, status) | `ingest_batch` | Detect missing syncs and rejected items |
| MCP calls (tool, arguments, rows, ms, status) | `mcp_audit` | See what Claude asked for; detect abuse |
| Data freshness per stream | `api.v_sync_status`, tool `get_sync_status` | Claude can tell you when data is stale |
| App status screen | on the phone | Per-stream last sync, last error, signing expiry warning |
| Function logs | Vercel dashboard | Debugging; payload bodies are not logged |
| Optional alert if no batch in 24 h | scheduled job, email | Phone locked for long, app expired, or token wrong |

## 8. Failure modes and behaviour

| Failure | Effect | Behaviour |
|---|---|---|
| Phone locked or offline for hours | No new data | Next unlocked run catches up from the anchor and re-reads trailing hourly windows; `get_sync_status` shows staleness |
| Free signing profile expires (missed weekly rebuild) | App will not open | No data loss; rebuild, open once, it catches up; in-app warning from day 5 |
| Background Delivery unavailable | Syncs only when the app runs | Documented fallback ([11 §5.4](11-ios-app-design.md#54-background-strategy-under-free-signing)) |
| Duplicate or overlapping payload | None | Keyed upserts |
| Vercel timeout, cold start or oversized body | Request fails | Transaction rolls back; the app keeps its anchor and retries; batches stay small |
| Vercel Hobby limit exceeded | Feature paused for about 30 days | Usage is a tiny fraction of the allowance; if it happens, switch the affected service to Cloud Run |
| Supabase project paused (idle) | Ingest fails | Regular syncs prevent it; if it happens, restore from the dashboard and run the in-app backfill |
| Token leaked | Unauthorised writes or reads | Rotate to the `_NEXT` slot, update the app or connector, retire the old one ([07](07-security-and-privacy.md#secret-rotation)) |
| Free-tier cap approached | Throttle or errors | Sizing leaves a large margin; check database size quarterly |
