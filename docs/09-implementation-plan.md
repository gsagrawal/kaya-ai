# 09 · Implementation plan

Status: proposed, **no implementation until the design is approved** and the Phase 0 spikes pass. Effort is rough working time for one person.

## 1. Phases

| Phase | Goal | Deliverables | Exit criteria | Effort |
|---|---|---|---|---|
| 0. Prove it | Retire the unknowns | Spike results S1–S3 (and S5, S7 as needed) written into [08](08-feasibility-and-risks.md); S4 running | S1, S2, S3 pass; decisions in [10](10-decision-log.md) confirmed or amended | 1.5 days plus 7 days of S4 |
| 1. Database | Schema, roles, RLS, views | Versioned migrations; roles and grants; seed script with synthetic data; automated RLS and privilege tests | `anon` reads nothing; `mcp_reader` reads only `api`; `ingest_writer` cannot delete; views return expected rollups on seeded data | 1–2 days |
| 2. Ingest | Safe, idempotent write path | Ingest service; adapter; validation; synthetic fixtures; unit and replay tests; HAE automations configured | Replay ×3 changes nothing; overlapping and out-of-order windows converge; bad rows rejected and counted; wrong token → 401 | 2–3 days |
| 3. Backfill | 90 days of history | Backfill tool (reads exports, 7-day chunks, same endpoint); runbook | 90-day acceptance check in [01 §8](01-requirements.md#8-acceptance-criteria-system-level) passes; re-run changes nothing | 1 day |
| 4. MCP | Read-only tools | MCP server with 8 tools; response contract tests; audit logging | Contract tests pass (no free text, caps honoured); tools answer from seeded and real data within limits | 2–3 days |
| 5. Connect and harden | Use it from Claude | Connector configured; security checklist ([07 §7a](07-security-and-privacy.md#7a-pre-launch-security-checklist)) completed; rotation rehearsed; 7-day soak | All system acceptance criteria (01 §8) met from the Claude mobile app | 1 day plus 7 days soak |
| 6. Optional | Operations polish | Staleness alert, periodic encrypted export, reconciliation of deletions | Chosen items working | as wanted |

## 2. Target repository layout (not created yet)

```
kaya-ai/
  README.md
  docs/                       this design
  pyproject.toml              one Python project, managed with uv
  src/kaya/
    core/                     auth, time and offsets, units, validation, db access
    ingest/                   HAE adapter and upsert logic
    mcp/                      FastMCP tools and response models
  apps/
    ingest/                   Vercel project entrypoint for kaya-ingest (FastAPI)
    mcp/                      Vercel project entrypoint for kaya-mcp (FastMCP)
  supabase/
    migrations/               versioned SQL migrations (schema, roles, RLS, views)
    tests/                    database tests (RLS, privileges, idempotency)
    seed/                     synthetic seed data
  tools/
    backfill/                 one-shot loader for exported JSON
  tests/                      unit, contract and end-to-end tests (pytest)
  fixtures/                   synthetic HAE-shaped payloads (labelled as invented)
  .github/workflows/          CI: ruff, pytest, database tests, gitleaks
  .env.example                variable names only
```

If option A is ever needed, an `ios/` directory is added without changing the rest.

## 3. Test strategy

| Layer | What | How |
|---|---|---|
| Unit (pytest) | Date and offset parsing, unit conversion, bounds, enum mapping, sleep folding, night attribution | Synthetic inputs including DST-like offsets and midnight-crossing sleep |
| Contract | HAE adapter against fixtures for each metric type; MCP response schemas | Fixtures from S1, reduced to invented values; schema assertions that fail on any free-text field |
| Idempotency | Replay, overlap, reorder, correction, partial invalid, mid-transaction failure | Run against a local Postgres with the real migrations |
| Security | anon key reads nothing; role privilege matrix; wrong or missing token → 401; `tools/list` unauthenticated → 401 | Automated, part of CI |
| Property | For random synthetic days, the daily view totals equal the sum of the hourly inputs | Property-based test |
| End to end | Fixture → ingest → view → MCP tool returns the expected numbers | Local stack |
| Manual | 5-day spot check against the Health app; mobile connector check | Checklist |

## 4. CI and quality gates

- GitHub Actions (free for public repositories): `ruff` format and lint, `pytest` unit and contract tests, database tests against a local Supabase stack, and **gitleaks** on every push.
- Merges to `main` require green CI. Direct pushes allowed for a solo project but CI still runs.
- Migrations are forward-only; each has a short rationale in its header.
- Dependency updates via Dependabot; the dependency set is deliberately tiny (FastAPI, FastMCP, a Postgres driver, a schema-validation library).

## 5. Deployment and operations

| Topic | Plan |
|---|---|
| Deploy | Supabase CLI applies migrations; the Vercel CLI or Git integration deploys the two projects (`kaya-ingest`, `kaya-mcp`) from the same repo with their own environment variables. One documented command per step |
| Environments | Local (CLI, synthetic data) and production (single free project) |
| Runbooks (to write in Phase 5) | Rotate tokens; restore a paused project; rebuild from HealthKit (backfill); investigate a missing day; add a new metric to the catalog |
| Monitoring | `get_sync_status`, `ingest_batch` view, optional alert |
| Cost watch | Quarterly check of database size and function invocations in the Supabase dashboard |

## 6. Definition of done for the whole project

1. All criteria in [01 §8](01-requirements.md#8-acceptance-criteria-system-level) pass.
2. Security checklist complete.
3. Runbooks written.
4. Docs updated to match what was built; every deviation recorded in the decision log.
5. Public repo scan clean and push protection on.

## 7. Decisions already made, and what is still needed

Made: iOS 27.2 with Apple Watch (grant All Recorded Data), Python, local day follows the Watch's offset, Claude Pro, Vercel Hobby for both services.

Still needed before Phase 0 starts: a Vercel account (GitHub login is enough), a Supabase account with MFA, and Health Auto Export Premium on the iPhone. The remaining low-priority open questions are in [00](00-open-questions.md).
