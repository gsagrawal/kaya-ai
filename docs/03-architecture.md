# 03 · Architecture

Status: proposed · Depends on spikes S1–S5 ([08](08-feasibility-and-risks.md#spikes)).

## 1. System context

```mermaid
flowchart LR
  subgraph Phone["iPhone (trusted)"]
    HK[(HealthKit)]
    HAE["Health Auto Export<br/>4 automations"]
    HK --> HAE
  end

  subgraph Vercel["Vercel Hobby (free): two projects, one repo"]
    ING["kaya-ingest<br/>FastAPI: POST /v1/hae"]
    MCP["kaya-mcp<br/>FastMCP: POST /mcp"]
  end

  subgraph Supabase["Supabase project (free tier)"]
    subgraph PG["Postgres"]
      RAW["health schema<br/>(private tables, RLS on)"]
      API["api schema<br/>(read-only views)"]
      RAW --> API
    end
  end

  HAE -- "HTTPS, Bearer INGEST_TOKEN" --> ING
  ING -- "pooler, role: ingest_writer" --> RAW
  CL["Claude web and mobile<br/>custom connector"] -- "HTTPS, Bearer MCP_TOKEN" --> MCP
  MCP -- "pooler, role: mcp_reader<br/>SELECT on api views only" --> API
  BF["One-shot backfill tool<br/>(your laptop)"] -. "same endpoint, same token" .-> ING
```

## 2. Components

| Component | Responsibility | Runs on | Talks to |
|---|---|---|---|
| Health Auto Export | Reads HealthKit on a schedule; POSTs JSON | iPhone | Ingest endpoint |
| Ingest service (`kaya-ingest`) | Authenticate, size-check, validate, normalise units and time, upsert, log | Vercel Hobby, Python (FastAPI) | Postgres as `ingest_writer` through the Supabase pooler |
| Postgres `health` schema | System of record for samples; RLS on all tables; not exposed through the Data API | Supabase | – |
| Postgres `api` schema | Views that implement rollups and expose only numbers, dates and enums | Supabase | – |
| MCP service (`kaya-mcp`) | Stateless Streamable HTTP MCP server; 8 read-only tools | Vercel Hobby, Python (FastMCP with `stateless_http`) | Postgres as `mcp_reader` through the pooler |
| Backfill tool | Reads HAE JSON exports from disk and replays them through the ingest endpoint in 7-day chunks | Your laptop | Ingest endpoint |
| Scheduled jobs | Purge raw payloads after 14 days; keep-alive; optional staleness alert | `pg_cron` (if available on Free) or GitHub Actions | Postgres |

## 3. Trust boundaries

1. **Phone → ingest:** public internet, authenticated by a static secret in a header; TLS only.
2. **Claude → MCP:** Anthropic's cloud calls your URL; authenticated by a different static secret. Tool results flow into the conversation, so they are treated as data that the model will read, and are constrained to numbers, dates and enums.
3. **Services → Postgres:** two distinct database roles with disjoint privileges, held by two separate Vercel projects so that the ingest service never has the reader credential and the MCP service never has the writer credential. The all-powerful `service_role` key is not used by either service.
4. **Public repo:** contains design, code and synthetic fixtures only.

## 4. Data flows

### 4.1 Ingest (steady state)

```mermaid
sequenceDiagram
  participant HAE as Health Auto Export
  participant ING as Ingest function
  participant DB as Postgres
  HAE->>ING: POST payload (Bearer token, automation headers)
  ING->>ING: Check token, size, content type
  ING->>ING: Parse, validate, normalise units and local time
  ING->>DB: BEGIN; insert ingest_batch; store raw_payload
  ING->>DB: UPSERT rows on natural keys
  ING->>DB: UPDATE ingest_batch counts; COMMIT
  ING-->>HAE: 200 {received, upserted, rejected}
```

A 2xx is returned only after the transaction commits. Any failure returns a 5xx so that a retrying client resends; replays are harmless because every write is an upsert ([05](05-ingestion-design.md#5-idempotency)).

### 4.2 Question answered by Claude

```mermaid
sequenceDiagram
  participant U as You
  participant C as Claude
  participant M as MCP function
  participant DB as Postgres
  U->>C: "How was my sleep and resting HR last month?"
  C->>M: tools/call get_sleep, get_metric_trend (Bearer token)
  M->>M: Check token, validate arguments, apply row caps
  M->>DB: SELECT from api views (parameterised)
  M->>DB: insert mcp_audit row
  M-->>C: compact JSON with units and a _meta block
  C-->>U: Answer
```

## 5. Health Auto Export automation set

Four automations keep payloads small and let each stream use the right aggregation. Exact option names and availability are confirmed in spike S1; this is the target configuration.

| Automation | Metrics | Format | Aggregation | Cadence | Date range | Batch |
|---|---|---|---|---|---|---|
| `kaya-activity` | step_count, active_energy, basal_energy_burned, heart_rate | JSON, Health Metrics | Summarize **on**, group by **hours** | every 1 h | Default (previous day and today) | on |
| `kaya-daily` | resting_heart_rate, vo2_max, sleep_analysis | JSON, Health Metrics | Summarize **on**, group by **days** (sleep: one object per night) | every 6 h | Previous 7 days | on |
| `kaya-body` | weight_body_mass, body_fat_percentage, waist_circumference, blood_pressure | JSON, Health Metrics | Summarize **off** (individual readings) | every 12 h | Previous 7 days | on |
| `kaya-workouts` | all workouts | JSON, Workouts **v2** | Summary heart rate only; no routes, no per-second HR | every 1 h | Previous 7 days | on |

Each automation sets `Authorization: Bearer <INGEST_TOKEN>` and posts to the same URL. Overlapping date ranges are deliberate: every run re-sends the recent window, which self-heals late-arriving Watch data and missed runs, and the idempotent upsert makes that free.

## 6. Environments and configuration

| Item | Value | Where it lives |
|---|---|---|
| `INGEST_TOKEN`, `INGEST_TOKEN_NEXT` | 256-bit random secrets (two slots for rotation) | Vercel env vars (ingest project); HAE header |
| `MCP_TOKEN`, `MCP_TOKEN_NEXT` | different 256-bit secrets | Vercel env vars (MCP project); Claude connector API-key field |
| `INGEST_DB_URL` | connection string for `ingest_writer` through the Supabase pooler (transaction mode) | Vercel env var, ingest project only |
| `MCP_DB_URL` | connection string for `mcp_reader` through the pooler | Vercel env var, MCP project only |
| `USER_TZ` | default `Asia/Kolkata`; **fallback only** for samples that carry no UTC offset (normally the day follows the offset Apple recorded) | env var |
| Environments | `local` (Supabase CLI for Postgres, `uvicorn` for the services, synthetic fixtures), `prod` (one Supabase project, two Vercel projects). No staging, to stay within the free tiers | – |

Secrets never appear in the repo; `.env.example` lists names only.

## 7. Observability

| Signal | Where | Use |
|---|---|---|
| Ingest batches (time, automation, counts, status) | `ingest_batch` | Detect missing runs and rejected rows |
| MCP calls (tool, arguments, rows, ms, status) | `mcp_audit` | See what Claude asked for; detect abuse |
| Data freshness per stream | `api.v_sync_status`, tool `get_sync_status` | Claude can tell you when data is stale |
| Function logs | Supabase dashboard | Debugging; payload bodies are not logged |
| Optional alert if no batch in 24 h | scheduled job, email | Phone locked, HAE off, or token expired |

## 8. Failure modes and behaviour

| Failure | Effect | Behaviour |
|---|---|---|
| Phone locked or offline for hours | No new data | Next unlocked run uses a rolling window and catches up; `get_sync_status` shows staleness |
| HAE run skipped by iOS | Gap | Same as above; window re-sends the previous 1–7 days |
| Duplicate or overlapping payload | None | Upsert on natural keys |
| Vercel function timeout, cold start or oversized body on a large payload | Request fails | Whole transaction rolls back; HAE retries or the next run covers it; batching keeps bodies small; a cold start only delays the response |
| Vercel Hobby limit exceeded | Feature paused for about 30 days | Usage is a tiny fraction of the allowance; if it happens, switch the affected service to Cloud Run |
| Supabase project paused (idle) | Ingest fails | Hourly ingest prevents it; if it happens, restore from the dashboard and run a replay |
| Token leaked | Unauthorised writes or reads | Rotate to the `_NEXT` slot, update HAE or connector, retire the old one ([07](07-security-and-privacy.md#secret-rotation)) |
| HAE changes format | Rows rejected | `ingest_batch` shows rejections; adapter is the only code to update |
| Free-tier cap approached | Throttle or errors | Sizing leaves a large margin; monitor `db size` quarterly |
