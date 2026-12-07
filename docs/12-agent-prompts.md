# 12 · Agent prompts

One prompt per implementation task, for running separate agents. Each agent starts cold, so every prompt is self-contained and points at the design docs, which are the source of truth. Run in the order shown; tasks marked parallel can run together once the contract (doc 05 §2) is frozen.

| # | Task | Depends on | Parallel with |
|---|---|---|---|
| P0 | Shared preamble (paste at the top of every prompt) | – | – |
| P1 | Database: migrations, roles, RLS, views, tests | – | P2 |
| P2 | Ingest service and `kaya.v1` fixtures | P1 schema agreed | P1, P3 |
| P3 | iOS app | fixtures from P2 | P2 |
| P4 | MCP server | P1 | P3 |
| P5 | Hosting spikes S2, S3, S7 (Vercel and connector) | – | any |
| P6 | CI, security checks, runbooks | P1 to P4 | – |

Spikes S0 and S1 are done by you in Xcode (about 15 minutes), not by an agent.

## P0 · Shared preamble

```
You are working in the private GitHub repo gsagrawal/kaya-ai. It is a personal,
zero-cost pipeline: Apple Health data -> own iOS app -> Python ingest service
on Vercel -> Supabase Postgres -> read-only Python MCP server on Vercel ->
Claude. The design is complete and lives in docs/. Read README.md and the doc(s)
named in your task BEFORE writing anything. The docs are the source of truth:
if you think a doc is wrong, stop and say so instead of silently deviating,
and record any approved deviation in docs/10-decision-log.md.

Rules:
- Python 3.12+, uv, ruff, pytest. FastAPI for ingest, FastMCP (stateless HTTP,
  json_response) for MCP. Swift/SwiftUI for iOS with ZERO third-party packages.
- Never commit secrets, real health data, team IDs, bundle IDs or project URLs.
  Fixtures are synthetic and labelled as invented. Run gitleaks before pushing.
- Work on a branch, open a PR, keep commits small. Do not touch files outside
  your task's scope.
- Everything must be idempotent, read-only for Claude, and free-text-free in
  MCP responses (docs 05, 06, 07).
- Write tests first where practical. Finish by running the full test suite and
  listing what you verified and what you could not.
- Do not deploy or create cloud resources unless the task says so.
```

## P1 · Database

```
[paste P0]

Task: implement the database layer from docs/04-data-model.md.
Deliver in supabase/: forward-only migrations (schemas health and api; all
tables, enums, keys, checks, indexes; views v_daily_summary, v_workouts,
v_sleep, v_body, v_blood_pressure, v_metric_series, v_sync_status with
security_invoker; roles ingest_writer, mcp_reader, purge_job with the exact
privileges in section 5; RLS enabled AND forced per section 6; purge job for
raw_payload 14d and mcp_audit 90d), supabase/seed/ with synthetic data, and
supabase/tests/ with automated tests: anon/authenticated read nothing;
mcp_reader reads only api views; ingest_writer cannot DELETE or read api;
local_date derivation across offsets; night/session logic (3 h gap, date of
last end); total_kcal null under 20 h coverage; soft-deleted rows excluded.
Use the Supabase CLI local stack. Do not create a hosted project.
Done when all DB tests pass from a clean `supabase db reset`.
```

## P2 · Ingest service

```
[paste P0]

Task: implement the ingest service per docs/05-ingestion-design.md and
docs/03-architecture.md. FastAPI app in apps/ingest/ with logic in
src/kaya/core and src/kaya/ingest. POST /v1/batches and GET /health only.
Implement: constant-time bearer check against INGEST_TOKEN and
INGEST_TOKEN_NEXT, 1 MB limit, content type check, kaya.v1 envelope and item
validation with the bounds and reject codes in section 4, unexpected-field
rejection, client_batch_id replay short-circuit, one transaction per request,
keyed upserts, soft deletes, window-replace for hourly, rate limit 120/h,
counts-only logging, DB access as ingest_writer via the pooler (transaction
mode, no prepared statements). Create fixtures/ with synthetic kaya.v1 JSON
for every stream (these are shared with the iOS tests; add fixtures/README.md
stating they are invented) plus pytest tests for every idempotency case in
section 5 (replay x3, overlap both orders, correction, window-replace removal,
delete then re-add, one invalid item, mid-transaction failure) against the
local Supabase stack from P1. Include a Vercel entrypoint but do not deploy.
Done when all tests pass and wrong/missing token returns 401 with no detail.
```

## P3 · iOS app

```
[paste P0]

Task: implement the iOS app per docs/11-ios-app-design.md, using the kaya.v1
contract in docs/05-ingestion-design.md section 2 and the fixtures/ from P2.
Xcode project in ios/, Swift + SwiftUI + Swift concurrency, iOS 27 target,
Apple frameworks only. Implement: read-only HealthKit authorization for exactly
the types in section 3; the five streams in section 4 (statistics collection
queries for hourly, anchored queries for the rest, units converted on device,
no free text, ISO 8601 with UTC offset); sync engine in section 5 (anchors
advance only after a 2xx, retry/backoff table, locked-device handling,
batch halving on 413/400); triggers: launch/foreground, HKObserverQuery with
background delivery behind a capability flag (it may be unavailable on a free
team), BGAppRefreshTask, protectedDataDidBecomeAvailable, manual; Keychain
token (AfterFirstUnlock); single status/settings screen incl. per-type counts,
earliest sample, install date and day-5 expiry warning, Backfill 90 days and
Reset anchors buttons. Signing identifiers go only in ios/Config.xcconfig
(git-ignored); commit Config.example.xcconfig. Tests (XCTest) validate the
encoder against the shared fixtures, window maths across offset changes,
anchor persistence and retry logic. You cannot test on a real device or
background delivery; list what the owner must verify on device (docs 08 S4, S5).
Done when it builds for the simulator and all unit tests pass.
```

## P4 · MCP server

```
[paste P0]

Task: implement the read-only MCP server per docs/06-mcp-design.md.
FastMCP, stateless streamable HTTP with json_response, in apps/mcp/ and
src/kaya/mcp. Bearer auth on every request including tools/list (MCP_TOKEN and
MCP_TOKEN_NEXT, constant time). The 8 tools exactly as specified, typed
arguments only (dates, numbers, enums), row caps, response size default
about 8 KB, _meta block, units in every response, mcp_audit row per call.
DB access only as mcp_reader on api views, parameterised queries. Contract
tests must fail if any response schema contains a free-text field. Add tests
for caps, bad arguments, 401 paths and audit logging against the local
Supabase stack and seed data from P1. Do not deploy.
Done when all tests pass and a local MCP client can list and call every tool.
```

## P5 · Hosting spikes (S2, S3, S7)

```
[paste P0]

Task: run spikes S2, S3 and S7 from docs/08-feasibility-and-risks.md. Use
throwaway minimal apps in a scratch directory, NOT the real services. You will
need the owner to supply a Vercel login and a throwaway Supabase project; ask
for them and stop if unavailable. Measure and report: Vercel Python request
body limit and duration, cold and warm latency of a FastMCP tool, pooler query
time, available regions, and whether Cloud Run is needed. The owner will test
the Claude connector (API-key bearer sign-in on web and mobile) himself; give
him exact steps. Write results into docs/08 under each spike and update
affected ADRs. Delete all throwaway resources and report that you did.
```

## P6 · CI, security and runbooks

```
[paste P0]

Task: after P1 to P4 are merged, implement .github/workflows (ruff, pytest,
database tests, gitleaks; no macOS runners), pre-commit gitleaks hook,
.env.example, Dependabot config; run the pre-launch checklist in docs/07 §7a
and report each item pass/fail with evidence; write runbooks under
docs/runbooks/: weekly app rebuild, rotate tokens, restore a paused Supabase
project, rebuild from HealthKit by backfill, investigate a missing day, add a
metric. Update docs to match what was built and record deviations in docs/10.
```
