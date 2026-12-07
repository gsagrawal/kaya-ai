# 02 · Options analysis

Two decisions are evaluated: how data gets **off the iPhone** (A vs B) and how Claude **reads** it (C). Evidence status uses ✅ verified from a source on 2026-12-07, 🟡 partly verified, ❓ not yet verified (a spike will settle it). Details of each source are in [08](08-feasibility-and-risks.md#verified-facts).

## 1. Getting data off the iPhone

### Option A: custom iOS app (HealthKit observers and background delivery)

An app you write in Swift that registers `HKObserverQuery` with background delivery, reads new samples using anchored queries, and posts them to a backend or directly to Postgres.

| Aspect | Finding | Status |
|---|---|---|
| Build tooling | Needs Xcode, which runs only on macOS, so a Mac is required | ✅ general platform fact |
| Free Apple Account ("Personal Team") | Can run on your own device, but provisioning profiles, App IDs and registered devices expire after **7 days**; at most 10 App IDs and 3 devices. The app stops opening until rebuilt and reinstalled from Xcode | ✅ Apple membership comparison |
| HealthKit on a free account | The HealthKit capability itself is available on a free team. Whether the *Background Delivery* sub-capability is available is not confirmed | 🟡 / ❓ |
| Paid Apple Developer Program | USD 99/year. Development builds last about a year instead of 7 days; TestFlight builds expire after 90 days | ✅ / 🟡 |
| Background behaviour | iOS decides when to wake the app; frequency is capped per data type (commonly hourly), and HealthKit data is unreadable while the device is locked | 🟡 |
| Idempotency | Strong: anchored queries expose each sample's UUID, so exact de-duplication is possible | ✅ by API design |
| Build effort | Swift app, permission flow, anchor persistence, retry queue, Keychain token handling, plus yearly re-signing or weekly rebuilds | n/a |
| iOS 27 permissions | HealthKit can grant "Past 30 Days and Future Data" instead of all history, so the app must request and the user must choose full history for backfill | ✅ Apple docs (see R4) |

**Verdict.** Highest fidelity, but it needs a Mac, a weekly rebuild or USD 99/year, and a Swift app to maintain forever. Free signing makes an unattended pipeline impossible: when the 7 days lapse, ingestion silently stops.

### Option B: Health Auto Export (HAE) REST API automation

A third-party app that reads HealthKit on the phone and POSTs JSON to a URL you control on a schedule.

| Aspect | Finding | Status |
|---|---|---|
| Cost | REST API export is a Premium feature. US App Store: Premium USD 1.99/month, 6.99/year, 24.99 lifetime; Basic 2.99 | ✅ App Store listing |
| Data coverage | 150+ metrics, workouts with heart rate, sleep, blood pressure; export as JSON | ✅ vendor docs |
| Transport | HTTP POST of JSON; custom headers (for example `Authorization: Bearer …`); also sends `automation-name`, `automation-id`, `automation-aggregation`, `automation-period`, `session-id` | ✅ vendor docs |
| Batching | "Batch Requests" splits data across several POSTs for endpoints that reject large bodies | ✅ vendor docs |
| Cadence | Minutes, hours, days or weeks; documented as a desired background cadence, **not a guaranteed schedule** | ✅ vendor docs |
| Date range | Default (previous day and today), Since Last Sync, Today, Yesterday, Previous 7 Days | ✅ vendor docs |
| Device state | The device must be unlocked when data is read; Background App Refresh on, Low Power Mode off; iOS may delay or skip runs | ✅ vendor docs |
| Idempotency | Workouts (v2) carry an `id`; quantity metrics carry **no sample id**, so de-duplication must use natural keys (metric + time bucket). Whether the workout `id` is stable across exports is not documented | ✅ / ❓ |
| Retries and size | Retry behaviour, default timeout and maximum payload size are not documented | ❓ |
| Summarisation | "Summarize Data" groups readings into time buckets (steps totalled, weight averaged). Whether *hourly* grouping is offered for each metric is not documented | 🟡 |
| Vendor risk | A single-developer app; pricing or format can change. The ingest layer isolates this behind one adapter | 🟡 |

**Verdict.** Meets every requirement with no Mac, no Apple developer fee and no signing expiry. The costs are a third-party dependency, no per-sample ids for metrics (solved with natural keys and hourly buckets), and best-effort scheduling (surfaced by a freshness tool).

### Comparison

| Criterion | A: custom app | B: HAE |
|---|---|---|
| Recurring cost | USD 0 (7-day expiry) or 99/year | USD 6.99/year or 24.99 once |
| Needs a Mac | Yes | No |
| Unattended for months | Only with the paid account | Yes |
| Time to first data | Days to weeks | Hours |
| Fidelity and exact de-duplication | Best (sample UUIDs) | Good (bucketed natural keys) |
| Backfill | Anchored query from the beginning, full control | Manual export for a date range, replay through the same endpoint (spike S5) |
| Maintenance | You own Swift and iOS updates | Vendor owns it; you own one adapter |
| Privacy | Fully first-party | Data goes device → your endpoint only; vendor states it does not collect or share data and has no third-party SDKs |
| Risk if abandoned | None | Medium; mitigated by the adapter boundary |

### Recommendation

**Option B.** Keep the ingest contract source-agnostic (one adapter normalises HAE v2 JSON into canonical rows), so a future Swift app, or a different exporter, can post through its own adapter without touching the schema or the MCP layer. Revisit A only if spike S4 shows unacceptable gaps in HAE's background runs.

## 2. Reading side

### C1: Supabase's official MCP server (`read_only=true`, `project_ref=…`)

| Aspect | Finding | Status |
|---|---|---|
| Hosting and auth | Hosted at `mcp.supabase.com`; authenticates with OAuth (dynamic client registration) against **your Supabase organisation login** | ✅ Supabase docs |
| Scoping | `project_ref` limits which tools the session exposes; the docs note it does not by itself restrict the OAuth token unless a project-scoped grant is used. `read_only=true` runs queries as a read-only Postgres user | ✅ Supabase docs |
| Intended use | Supabase states the MCP server is for development and testing and advises against connecting it to production data | ✅ Supabase docs |
| Prompt injection | Supabase calls it the main risk even in read-only mode and wraps results with warnings to the model | ✅ Supabase blog |
| Tool shape | General SQL, schema, advisors, logs. Claude must write correct SQL against your schema on every question | ✅ |
| claude.ai compatibility | Several open issues show OAuth flows to third-party servers failing on claude.ai; whether Supabase's server works from the claude.ai mobile app is untested | 🟡 / ❓ |

**Verdict.** Quick to try, but it gives Claude arbitrary SQL over everything in the project (including raw payload tables), ties access to a Supabase account login, and Supabase itself recommends against production data.

### C2: purpose-built remote MCP server

A small server exposing a handful of typed tools that run fixed, parameterised queries over **views**, using a database role that can only `SELECT` from those views.

| Aspect | Finding |
|---|---|
| Blast radius | A leaked connector token exposes only what the tools can return: dated numbers, no SQL, no schema, no raw payloads |
| Injection surface | Responses are numbers, dates and enums only; free text from HealthKit is never stored in analytics tables or returned |
| Token efficiency | Tools return pre-aggregated, unit-labelled JSON (for example a daily summary) instead of making the model compose SQL and aggregate rows |
| Auth | Static bearer via the connector's request headers (beta, documented) or OAuth later |
| Cost | Free on either hosting option below |
| Effort | Low: eight small tools |

### C2 hosting options

| Option | Fit | Notes |
|---|---|---|
| **H1: Supabase Edge Function (TypeScript)**, stateless Streamable HTTP | **Preferred** | Same free project and one vendor; no instance to spin down; co-located with Postgres. Not FastMCP |
| **H2: FastMCP (Python) on a free container host** | Fallback | Python matches your skills. Free hosts commonly sleep idle services and add tens of seconds of cold start, which risks connector timeouts. Free-tier terms for Cloud Run, Render and others are ❓ and need spike S7 before choosing |
| H3: Cloudflare Workers (Python beta) | Not recommended now | Beta runtime for Python; unproven with FastMCP |

### Recommendation

**C2 on H1.** If you prefer to maintain it in Python (question Q9), use H2 after spike S7 confirms a host with acceptable cold starts. The tool contract in [06](06-mcp-design.md) is identical either way.

## 3. Cost summary

| Item | Cost | Notes |
|---|---|---|
| Health Auto Export Premium | USD 6.99/year or 24.99 lifetime (US prices) | Confirm in your App Store region |
| Supabase Free | USD 0 | 500 MB DB, 5 GB egress, 500k function invocations/month, 2 active projects; **pauses after 1 week of inactivity**, which hourly ingest prevents |
| Claude plan | existing | Custom connectors are available on Free, Pro, Max, Team and Enterprise (Free limited to one) |
| GitHub public repo and Actions | USD 0 | |
| Apple Developer Program | USD 0 | Not needed for option B |

Capacity: under about 7 MB of growth per year at the chosen grain plus a constant raw-payload buffer, so the 500 MB cap is not a constraint for decades ([04](04-data-model.md#7-sizing)). Edge Function usage: roughly 100 invocations/day, far below 500k/month.
