# 10 · Decision log

Format: context, decision, alternatives, consequences. Status is one of **Accepted**, **Proposed** (needs your confirmation or a spike), **Superseded**. Dates are 2026-12-07 unless noted.

## ADR-001 — Ingest path: Health Auto Export

**Status:** Accepted, subject to spikes S1 and S4.

**Context.** Data must leave HealthKit on an iPhone automatically. A custom iOS app needs a Mac and Xcode and, on a free Apple account, re-signing every 7 days; a paid account costs USD 99/year.

**Decision.** Use Health Auto Export Premium with REST API automations posting to our ingest endpoint.

**Alternatives.** (A) custom Swift app, rejected for cost, signing expiry and maintenance; manual XML export, rejected as not automatic; other exporters (Shortcuts, HealthPost, Health Webhook, HealthSave and similar), listed in [02](02-options-analysis.md#other-off-the-shelf-exporters-checked-2026-12-07-shallow) but not tested; HAE is chosen for its published payload format, community tooling and a free 7-day trial.

**Consequences.** No per-sample ids for metrics, so hourly natural keys are used. Scheduling is best-effort, so freshness is surfaced and windows overlap. The ingest adapter isolates the dependency.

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

**Consequences.** Data deleted from Health is not propagated (documented limitation). Loss of the project is recoverable at the cost of one backfill, provided the iPhone retains its history.

## ADR-009 — Repository name `kaya-ai`

**Status:** Accepted (chosen by the owner). Note: other unrelated projects use "Kaya AI" (see R15).

**Context.** The repo holds the whole pipeline, not just the MCP server; the name should be distinct from an existing product, `health4ai`.

**Decision.** `kaya-ai` ("Kaya" is Hindi for body), with a descriptive repository description and topics.

**Consequences.** Short and distinct from health4ai. Some name overlap with other "Kaya AI" projects; mitigated by a clear description and topics.
