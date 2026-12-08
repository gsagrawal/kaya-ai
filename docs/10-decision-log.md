# 10 · Decision log

Format: context, decision, alternatives, consequences. Status is one of **Accepted**, **Proposed** (needs your confirmation or a spike), **Superseded**. Dates are 2026-12-07 unless noted.

## ADR-001 — Ingest path: custom iOS app

**Status:** Accepted, subject to spike S1 (freshness only). Supersedes the earlier choice of a third-party exporter (Health Auto Export), dropped on 2026-12-07 when you ruled out third-party apps for this.

**Context.** HealthKit data must leave the iPhone automatically, and you do not want health data to pass through a third party's app. A custom app needs a Mac and Xcode (you have one) and, on a free Apple account, re-signing every 7 days.

**Decision.** Write a small read-only iOS app that reads HealthKit and posts `kaya.v1` batches to our ingest endpoint ([11](11-ios-app-design.md), [05](05-ingestion-design.md)). No third-party code in the app.

**Alternatives.** Health Auto Export and other exporters (Shortcuts, HealthPost, Health Webhook, HealthSave and similar), listed in [02](02-options-analysis.md#other-off-the-shelf-exporters-checked-2026-12-07-shallow), rejected by you as third-party; manual XML export, rejected as not automatic.

**Consequences.** We own the payload format, so rows can carry HealthKit UUIDs and deletions can propagate. We own the maintenance (iOS and Xcode changes) and the weekly rebuild ([ADR-011](#adr-011--signing-free-account-with-weekly-rebuild)). Freshness depends on what free signing allows ([11 §5.4](11-ios-app-design.md#54-background-strategy-under-free-signing)).

## ADR-002 — Database: Supabase Postgres on the Free plan

**Status:** Accepted.

**Context.** Needs relational queries, RLS, free hosting, and a place to run the functions.

**Decision.** One Supabase Free project; custom schemas `health` (private) and `api` (views).

**Alternatives.** Neon, self-hosted Postgres, SQLite on a VM; rejected for lack of an integrated function runtime or for operational cost.

**Consequences.** 500 MB cap (ample, see [04](04-data-model.md#7-sizing)); pausing after a week idle (mitigated by hourly traffic); no PITR (the data is rebuildable from HealthKit).

## ADR-003 — Granularity: hourly continuous metrics, event-level sparse metrics, nightly sleep

**Status:** Accepted.

**Context.** Per-minute heart rate would consume the free tier; daily-only would lose intraday shape.

**Decision.** Hourly buckets for steps, active and resting energy, heart rate (min, avg, max); one row per measurement for weight, body fat, waist, blood pressure and VO2 max; one row per night for sleep; one row per workout.

**Consequences.** Daily average heart rate is approximate and labelled. Intraday curves finer than an hour are not available.

## ADR-004 — Read side: purpose-built MCP server, not Supabase's MCP

**Status:** Accepted.

**Context.** Supabase's server exposes general SQL, authenticates with your Supabase account, and is documented as not intended for production data; prompt injection is a recognised risk even read-only.

**Decision.** Build a small server with eight typed tools over `api` views and a SELECT-only role.

**Alternatives.** Supabase MCP with `read_only=true` and `project_ref`; acceptable for a quick experiment on synthetic data but not for the real dataset.

**Consequences.** More code than zero, but a minimal blast radius and cheaper, more reliable answers (pre-aggregated, unit-labelled).

## ADR-005 — MCP and ingest hosting

**Status:** Accepted (Python chosen by the owner). Subject to spike S7; fallback is Google Cloud Run.

**Context.** Both services must be remote HTTPS, small, and stateless. You want Python. Free Python hosts differ sharply: Render and similar free container tiers sleep for about a minute, Fly and Koyeb no longer offer free tiers to new users, and Cloud Run needs a billing account.

**Decision.** Vercel Hobby, using its Python (ASGI) runtime: FastAPI for ingest and FastMCP in stateless mode for reading. It is free for personal use, scales to zero without a minute-long wake, and an overrun pauses the feature instead of billing.

**Alternatives.** Cloud Run (fallback, needs a card and a budget cap), Render free (rejected: cold starts), Supabase Edge Functions in TypeScript (rejected by language choice).

**Consequences.** Hobby is for non-commercial use only; function region and cold starts must be measured (S7); FastMCP on Vercel is community-documented. The tool and ingest contracts do not depend on the host, so moving to Cloud Run changes only deployment.

## ADR-010 — Two Python services, one repository

**Status:** Accepted.

**Context.** A single service holding both the writer and the reader database credentials, and both tokens, would weaken the separation designed in [04](04-data-model.md#5-roles-and-privileges) and [07](07-security-and-privacy.md).

**Decision.** One repository and one Python package, deployed as two Vercel projects: `kaya-ingest` (holds `INGEST_TOKEN` and the `ingest_writer` credential) and `kaya-mcp` (holds `MCP_TOKEN` and the `mcp_reader` credential). Shared code (time, units, validation) lives in the package.

**Consequences.** A compromise or bug in the MCP service cannot write, and one in the ingest service cannot read. Two deployments to maintain, but both are small and use the same tooling.

## ADR-006 — MCP authentication

**Status:** Accepted for the primary path; the fallback is a contingency.

**Context.** Claude's connector supports OAuth and API-key sign-in (documented, with the key sent as `Authorization: Bearer`). On Pro you add the connector yourself under Customize → Connectors. Several public reports show OAuth flows to self-hosted servers failing on claude.ai.

**Decision.** Primary: static bearer token entered once in the connector's API-key field, with two rotation slots, distinct from the ingest token. Fallback if S3 fails: OAuth 2.1 using Supabase Auth or a minimal authorisation shim.

**Consequences.** Simple and robust, but a bearer token is a long-lived secret: rotate it, never paste it into chats, and treat the connector settings as sensitive. Reliance on a beta feature is recorded as R14.

## ADR-007 — Store no free text from the source

**Status:** Accepted.

**Context.** Third-party apps can write workout names and metadata into HealthKit; device names are user-controlled. Free text returned to a model is an injection channel.

**Decision.** Map workout type to an enum; drop source, metadata, names and routes from analytics tables; keep the full body only in `raw_payload` for 14 days, which the MCP role cannot read.

**Consequences.** Slightly less debuggable analytics tables; much smaller attack surface; MCP responses can be contract-tested for "no strings except enums and dates".

## ADR-008 — The database is a derived cache of HealthKit

**Status:** Accepted.

**Context.** The free tier has no point-in-time recovery, and HealthKit remains the source of truth.

**Decision.** Do not invest in backup tooling in v1; rely on backfill to rebuild; keep an optional periodic export as Phase 6.

**Consequences.** Deletions and edits in Health are propagated through soft deletes and window-replace ([ADR-012](#adr-012--deletions-window-replace-and-soft-delete)), within the re-read windows. Loss of the project is recoverable at the cost of one in-app backfill, provided the iPhone retains its history.

## ADR-009 — Repository name `kaya-ai`

**Status:** Accepted (chosen by the owner). Note: other unrelated projects use "Kaya AI" (see R15).

**Context.** The repo holds the whole pipeline, not just the MCP server; the name should be distinct from an existing product, `health4ai`.

**Decision.** `kaya-ai` ("Kaya" is Hindi for body), with a descriptive repository description and topics.

**Consequences.** Short and distinct from health4ai. Some name overlap with other "Kaya AI" projects; mitigated by a clear description and topics.

## ADR-011 — Signing: free account with weekly rebuild

**Status:** Accepted by you; revisit after spike S1.

**Context.** A free Apple account (Personal Team) signs apps for 7 days; the USD 99 per year Developer Program signs for about a year. Whether the free team can use HealthKit Background Delivery is unverified ([08 · S1](08-feasibility-and-risks.md#spikes)).

**Decision.** Use the free account and rebuild and reinstall every 6 days from the Mac, with the same bundle identifier. The app warns from day 5.

**Alternatives.** Pay USD 99 per year, which removes the weekly chore and may be required for background delivery. TestFlight and the App Store are not used.

**Upgrade triggers.** S1 shows Background Delivery is unavailable and freshness matters; or two weekly rebuilds are missed.

**Consequences.** Recurring chore and a risk of gaps (R2). No data loss, because HealthKit retains the history and the app catches up from its anchors.

## ADR-012 — Deletions: window-replace and soft delete

**Status:** Accepted.

**Context.** Samples can be deleted or edited in the Health app. A write-only upsert would leave stale rows, and the writer role has no `DELETE`.

**Decision.** Sample tables are keyed by HealthKit UUID, and anchored queries send deleted UUIDs as `deleted` items, which set `is_deleted`. Hourly statistics use window-replace: hours inside a declared window that are absent from the payload are marked deleted. Views exclude deleted rows.

**Alternatives.** Hard deletes (needs a `DELETE` privilege, loses audit trail); ignore deletions (silent drift).

**Consequences.** Corrections propagate within the trailing 3-day re-read and any backfill window. Older hourly deletions appear only after a backfill ([05 §5](05-ingestion-design.md#5-idempotency)).

## ADR-013 — Database implementation choices that refine doc 04

**Status:** Accepted (implemented in `supabase/`).

**Context.** Turning [04](04-data-model.md) into migrations exposed one contradiction and several gaps. With `security_invoker` views, `mcp_reader` must hold `SELECT` on the base tables, yet 04 §5 says it has no `SELECT` on `health.*`. Likewise `ON CONFLICT DO UPDATE` and window-replace need `ingest_writer` to read rows, yet 04 §6 grants it only INSERT and UPDATE policies.

**Decision.**

1. **`mcp_reader` reaches `health` only through the views.** It holds table `SELECT` but no `USAGE` on schema `health`, so it cannot name a table in its own queries; the invoker views still work. Because it cannot name `health.mcp_audit` either, it records calls through `api.log_call(...)`, a narrow `SECURITY DEFINER` function that can only append one audit row. Table-level `INSERT` on `mcp_audit` is not granted. RLS on the base tables still hides soft-deleted rows from `mcp_reader`.
2. **`ingest_writer` gets SELECT, INSERT and UPDATE** (privileges and policies) on the ingest tables, and INSERT only on `raw_payload`. Still no DELETE, DDL or `api` access.
3. **`local_date` is a generated column** (timestamp plus offset), so it cannot disagree with them; writers never send it. This replaces "derived at ingest".
4. **`ingest_batch_id` is `NOT NULL` with a foreign key**, so every row traces to a batch. Rows of a request are written after its `ingest_batch` row, inside the same transaction.
5. **`api.v_sleep` has one row per session** (a night or a nap), not per night, because 04 §2.6 makes a nap its own session. The date is `night_date`. `api.v_daily_summary` adds the nap to the day it ends.
6. **Additions to the views:** `coverage_hours` (smaller of the active and basal hour counts, the reason `total_kcal` is null), `bp_systolic` and `bp_diastolic` daily means, `is_partial` (today in the offset of the newest hourly bucket), and `unit` on `v_metric_series` and `v_body`. `v_blood_pressure` classes use the AHA bands, labelled descriptive only.
7. **Purge scheduling is manual.** `health.purge_expired()` is in a migration; the `pg_cron` schedule is a one-off command in `supabase/README.md`, because the extension is not available on every local stack and cannot be tested here.
8. **Workout enum** is the 04 list plus `rowing`, `elliptical`, `stairs`, `pilates`, `dance`; extending it needs `ALTER TYPE ... ADD VALUE` in a new migration.

**Alternatives.** Granting `mcp_reader` schema `USAGE` and relying on views by convention (rejected: the "only through views" guarantee would be gone); non-invoker views (rejected: 04 requires `security_invoker`); a hard-coded audit grant (impossible without `USAGE`).

**Consequences.** The MCP agent calls `api.log_call` rather than inserting into `mcp_audit` (the ingest role has no access to `api`), and the ingest agent omits `local_date` on insert. Tests in `supabase/tests/` pin every point above.

## ADR-014 — Ingest implementation choices that refine doc 05

**Status:** Accepted (implemented in `src/kaya/ingest/`).

**Context.** Building the service from [05](05-ingestion-design.md) exposed a few gaps and one hazard in window-replace.

**Decision.**

1. **Reject code `bad_enum`** for a value outside a fixed set (metric, stage), which the section 4 table had no code for. Hourly items that are off the hour boundary are `bad_date`; outside their window, `date_out_of_range`.
2. **Window-replace is skipped when any item of the batch is rejected.** A rejected item may be an hour that exists, so the window is not known to be complete and nothing is soft-deleted. The next clean sync (the app re-sends the trailing window every time) repairs it.
3. **A window is at most 31 days** and must have `from < to`, otherwise 400. A buggy client that sends a huge window with few items would otherwise soft-delete most of the history. Window-replace covers all four hourly metrics, so the app sends the whole window for all of them in one request. An empty hourly payload never removes anything either (a locked phone reads nothing, and that must not erase a week).
4. **Rate limit is stateless:** the 120 per hour is counted from committed `ingest_batch` rows, because serverless instances share nothing but the database. Replays and rejected requests are not counted. The limit is global, which is per token for a single-user system.
5. **Envelope is parsed before the rate limit and replay check**, not after, so a malformed request costs no database round trip. It still gets 429 or 400 by the same rules otherwise.
6. **Counts in the response**: `deleted` includes hours removed by window-replace. `app_version` must be a short token (`[0-9A-Za-z.+-]`, up to 32 characters), because it is the one stored string that is not an enum.
7. **Tests** run against a disposable Postgres only: `supabase/tests/standalone.sh uv run pytest` (the script now accepts a command), or `KAYA_DB_IS_DISPOSABLE=1` against a local stack.
8. **One batch is admitted at a time.** Every ingest transaction takes a transaction-scoped advisory lock first. Under READ COMMITTED, concurrent batches could otherwise both pass the rate-limit count (so 120 would not be a hard limit) or both replace the same hourly window without seeing each other's rows, leaving the union of two payloads. A single user sends a few batches an hour, so serialising costs nothing; a waiting batch is bounded by the statement timeout and the app retries.
9. **Decoded text is checked, not raw bytes.** Strings and object keys containing NUL or a lone surrogate are a 400, since jsonb cannot store them and a 500 would make the app retry forever. Valid surrogate pairs (emoji) pass.

**Alternatives.** An in-memory rate limiter (useless across serverless instances); window-replace limited to the metrics present in the payload (cannot propagate the deletion of every hour of a metric).

**Consequences.** The iOS app (P3) must send complete windows and treat 429 as retryable. The HealthKit activity-type numbers in `validate.WORKOUT_TYPES` are confirmed in P3.

## ADR-015 — MCP implementation choices that refine doc 06

**Status:** Accepted (implemented in `src/kaya/mcp/`).

**Context.** Building the server from [06](06-mcp-design.md) left several details open.

**Decision.**

1. **SDK:** the official `mcp` package, pinned below 2.0 (`mcp.server.fastmcp.FastMCP`). Version 2 renames the class and changes the API; the pin keeps this code and the doc's wording in step until a deliberate upgrade.
2. **One choke point.** `KayaServer.call_tool` applies the rate limit, a read transaction with a 5 s statement timeout, typed errors and the audit row for every tool, so a new tool cannot forget them. Tools only validate arguments and call a query.
3. **Typed errors for every failure,** including schema violations that the SDK would otherwise report with its own text (which can echo the input). The set gains `rate_limited`. Unknown tool names are `invalid_argument` and are not audited, because the name is caller-supplied text.
4. **Rate limit (60 per minute)** is counted from `mcp_audit` through the new `api.calls_in_last_minute()` (migration `…000008`), since instances share nothing but the database. Rate-limited calls are not audited, so a flood cannot grow the table.
5. **Audit fails closed:** if the audit row cannot be written, the call returns `internal` and no data.
6. **Responses are compact JSON text only** (no structured-content duplicate), trimmed to 8,000 bytes by dropping trailing rows; `_meta.truncated` is set, the note `truncated_narrow_the_range` is added, and `_meta.range` then states the dates the returned rows cover. Row caps (50 workouts, 200 body or BP rows) set `truncated` too. A 92-day daily summary does not fit in 8 KB; it is returned truncated, as the doc's "about 8 KB by default" implies.
7. **`get_metric_trend`:** buckets are Monday-start weeks and calendar months over daily values; `compare_to_previous` returns summary statistics (min, avg, max, count) and the percent change of the average for the equal-length preceding period, not a second bucket series. `get_sync_status` is `fresh` if any stream was ingested within 24 hours.
8. **Best effort, not exact:** the 60-per-minute count is read before the call and the audit row written after it, so a burst of simultaneous calls can overshoot. That is acceptable for a single-user connector. Each call is also bounded to 10 s overall, covering connecting, the rate check, the queries and the audit write; on expiry nothing is returned. The rate check and the audit write have their own statement timeout, and all reads of one call share one `REPEATABLE READ` snapshot, so a trend's buckets and its comparison cannot straddle an ingest commit. `USER_TZ` should match the phone's zone, because the views decide "today" from the phone's offset. Trimming for size, and the 200-row caps, drop the oldest rows of date-ascending lists, so the newest survive. When blood-pressure rows are trimmed, `_meta.range` covers the returned rows while `summary_range` states the requested period that `count` and the averages cover.
9. **Transport hardening:** requests over 16 KB are refused, and DNS-rebinding protection is off because the host is public and every request is token-authenticated.

**Alternatives.** Per-tool decorators for audit and limits (easy to forget on a new tool); an in-memory rate limiter (useless across serverless instances); letting the SDK report validation errors (they can quote the input).

**Consequences.** The deployment spike (P5) must confirm that the Vercel Python runtime runs the ASGI lifespan that FastMCP's session manager needs.
