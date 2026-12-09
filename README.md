# kaya-ai

*Kaya* is Hindi for "body".

A personal, near-zero-cost pipeline that moves Apple Health / Apple Watch data into a Postgres database you control, and exposes it to Claude through a **read-only remote MCP server** (usable from claude.ai web and the Claude mobile app).

> **Status: design phase. This repository contains documentation only; there is no code yet.**
> Implementation starts after the design is reviewed and the feasibility spikes in [docs/08](docs/08-feasibility-and-risks.md) are run.

> **Privacy note.** This is a public repository for a private dataset. It must never contain health data, tokens, project URLs with secrets, or real payload samples. See [docs/07](docs/07-security-and-privacy.md#5-public-repository-hygiene).

## What it does

```mermaid
flowchart LR
  W[Apple Watch] --> H[(HealthKit on iPhone)]
  H --> APP["Kaya iOS app<br/>read-only, no third-party code"]
  APP -- "HTTPS POST + bearer token" --> ING["Ingest service<br/>Python on Vercel"]
  ING -- "validated, idempotent upsert" --> DB[("Postgres<br/>private schema, RLS on")]
  DB -- "SELECT on views only" --> MCP["Read-only MCP server<br/>FastMCP on Vercel, stateless"]
  C["Claude web / mobile<br/>custom connector"] -- "HTTPS + bearer header" --> MCP
```

Ask Claude things like "how did my resting heart rate and sleep trend over the last 6 weeks?", "compare this month's runs with last month's", or "is my data fresh?", and it answers from your own database.

## Recommended design in one table

| Concern | Decision | Why (details in [decision log](docs/10-decision-log.md)) |
|---|---|---|
| iPhone to cloud | **Your own iOS app** reading HealthKit directly, installed from your Mac with a free Apple account (rebuild every 6 days) | No third party ever sees the data; sample IDs give exact de-duplication and deletions. Whether background sync works under free signing is the first spike ([ADR-011](docs/10-decision-log.md#adr-011--signing-free-account-with-weekly-rebuild)). |
| Database | **Supabase Postgres, free tier**, private schema, RLS enabled | Free, managed, SQL. Pausing after a week idle is a known risk, mitigated by regular syncs. |
| Ingest | **Python (FastAPI) service on Vercel Hobby**, bearer token, validate, upsert on natural keys | Idempotent by construction; the app's in-app backfill replays 90 days. |
| Reading | **Purpose-built read-only MCP server (FastMCP, Python)** with 8 narrow tools. Not Supabase's own MCP. | No arbitrary SQL, no free-text in responses, minimal blast radius. |
| Hosting | **Vercel Hobby** (free, personal use): two projects from one repo, one for ingest and one for MCP. Cloud Run is the fallback | Python-native, scales to zero without a minute-long wake-up, and a Hobby overrun pauses the feature rather than billing you. See [ADR-005](docs/10-decision-log.md#adr-005--mcp-and-ingest-hosting). |
| MCP auth | **Static bearer token** via the connector's API-key sign-in (`Authorization: Bearer`); OAuth as fallback | Simple and reliable; verified in spike S3 before build. |
| Granularity | Hourly for continuous metrics, event-level for sparse ones, per-night sleep | Fits the 500 MB free tier for many years. |

Alternatives that were evaluated and rejected, with reasons, are in [docs/02](docs/02-options-analysis.md).

## Documentation

| # | Document | Purpose |
|---|---|---|
| 00 | [Open questions](docs/00-open-questions.md) | Clarifying questions, each with the default I will assume |
| 01 | [Requirements](docs/01-requirements.md) | Scope, data inventory, functional and non-functional requirements |
| 02 | [Options analysis](docs/02-options-analysis.md) | Option A (custom iOS app, chosen) vs B (HAE, rejected as third-party); MCP read-side alternatives |
| 03 | [Architecture](docs/03-architecture.md) | Components, data flows, trust boundaries, failure modes |
| 04 | [Data model](docs/04-data-model.md) | Schema, keys, units, derivations, roles, RLS, sizing |
| 05 | [Ingestion design](docs/05-ingestion-design.md) | Endpoint contract, `kaya.v1` payload, validation, idempotency, backfill |
| 06 | [MCP server design](docs/06-mcp-design.md) | Tools, response conventions, injection defences, connector setup |
| 07 | [Security and privacy](docs/07-security-and-privacy.md) | Threat model, controls, secrets, public-repo hygiene |
| 08 | [Feasibility and risks](docs/08-feasibility-and-risks.md) | Verified facts, unknowns, risk register, spikes |
| 09 | [Implementation plan](docs/09-implementation-plan.md) | Phases, exit criteria, test strategy, target repo layout |
| 10 | [Decision log](docs/10-decision-log.md) | Architecture decisions and their status |
| 12 | [Agent prompts](docs/12-agent-prompts.md) | One prompt per implementation task |
| 11 | [iOS app design](docs/11-ios-app-design.md) | Permissions, sync streams and engine, background strategy, signing, testing |
| 13 | [Personal setup](docs/13-personal-setup.md) | Step-by-step setup, simulator checks and the device checklist; the iOS app's own requirements are in [ios/README](ios/README.md#what-you-need) |

## Non-goals

Multi-user support, a web dashboard, write access from Claude, medical interpretation, GPS routes, ECG, menstrual-cycle or mental-health data, and any paid infrastructure.

## Cost

USD 0 recurring: free Apple account, Supabase Free, Vercel Hobby, GitHub. The USD 99 per year Apple Developer Program is only an optional upgrade. Detail and free-tier limits are in [docs/02](docs/02-options-analysis.md#3-cost-summary).

## License

Not yet chosen. See [open question Q13](docs/00-open-questions.md).
