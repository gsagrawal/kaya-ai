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

### Decision

**Option A: your own iOS app** (owner decision, 2026-12-07). You ruled out third-party apps for health data, you have a Mac, and you accepted a free Apple account with a weekly rebuild. Option B stays in this document as the evaluated alternative and the fallback if the app cannot be maintained. The ingest contract is defined by this project (`kaya.v1`, [05 §2](05-ingestion-design.md#2-payload-format-kayav1)), so a different sender could still post to it. Consequences and the freshness gate are in [ADR-001](10-decision-log.md#adr-001--ingest-path-custom-ios-app), [ADR-011](10-decision-log.md#adr-011--signing-free-account-with-weekly-rebuild) and [08 · S1](08-feasibility-and-risks.md#spikes).

### Other off-the-shelf exporters (checked 2026-12-07, shallow)

I compared option B mainly against building an app (A). These alternatives surfaced in a later search and were **not** tested; none has been verified for reliability.

| Alternative | What it claims | Why it is not the default |
|---|---|---|
| iOS Shortcuts ("Find Health Samples" plus "Get Contents of URL") | Free, no third-party app | Forum reports say Health actions do not run reliably inside unattended personal automations, and sensitive-data actions may ask for approval; unsuitable for an unattended pipeline (🟡 secondary reports) |
| HealthPost (App Store price listed as USD 0.99) | Posts to your own HTTPS webhooks; multi-destination, retries, logs; HealthKit background delivery or periodic sync | New and unproven; payload format not seen; worth a trial if HAE fails spike S4 |
| Health Webhook (listed at USD 14.99) | Real-time POST to any URL | Dearer; payload format unknown |
| HealthSave (Pro tier) | Sync to your own server or API; pairs with an open-source "Health Data Hub" (TimescaleDB and Grafana) | Built around its own backend assumptions |
| Health Bridge, HealthMirror | Sync to a private database or to iCloud files | Little detail; HealthMirror's own MCP is local (stdio), which does not meet the remote-connector constraint |

**Why HAE was the earlier default (now superseded by option A):** its JSON format is published in a vendor wiki (including workouts v2 and per-night sleep), independent open-source receivers exist, and all Premium features can be tried free for seven days before paying. The adapter boundary keeps this choice reversible. If S4 shows poor reliability, the next candidate to trial is HealthPost, then option A.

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
| Auth | Static bearer via the connector's API-key sign-in (sent as `Authorization: Bearer`; Anthropic's engineering docs describe static headers as beta) or OAuth later |
| Cost | Free on either hosting option below |
| Effort | Low: eight small tools |

### C2 hosting options (Python, per your decision)

| Option | Fit | Notes |
|---|---|---|
| **H1: Vercel Hobby (Python runtime, ASGI)** | **Preferred** | Free for personal, non-commercial use. FastAPI runs natively on the Python runtime (3.12 to 3.14). Scale-to-zero with no minute-long wake-up; exceeding a Hobby limit makes the feature unavailable for about 30 days rather than billing you. Caveats: serverless cold starts (unmeasured), function region versus database region, request-body size limit (to verify), and FastMCP on Vercel is documented by the community rather than by Vercel (S7) |
| **H2: Google Cloud Run** | Fallback | Generous free tier and an official FastMCP streamable-HTTP tutorial, but it needs a billing account (card). Deploy as publicly invokable and enforce our own bearer token, because the tutorial's IAM-only mode cannot be used by Claude's connector |
| H3: Render free | Rejected | Spins down after 15 idle minutes and takes about a minute to wake: connector calls would time out |
| H4: Fly.io, Koyeb | Rejected | No free tier for new accounts; Koyeb requires a paid plan since February 2026 |
| H5: Supabase Edge Functions (TypeScript) | Rejected by language choice | Remains the no-Python option if hosting problems appear |

### Recommendation

**C2 on H1.** Two small Vercel projects from one repository: `kaya-ingest` (FastAPI) and `kaya-mcp` (FastMCP). Keeping them separate means each holds only its own token and database credential. If spike S7 shows unacceptable cold starts or limits, move to H2 without changing the tool contract in [06](06-mcp-design.md).

## 3. Cost summary

| Item | Cost | Notes |
|---|---|---|
| Supabase Free | USD 0 | 500 MB DB, 5 GB egress, 500k function invocations/month, 2 active projects; **pauses after 1 week of inactivity**, which hourly ingest prevents |
| Vercel Hobby | USD 0 | Personal, non-commercial use only; two projects; overrun pauses the feature for about 30 days instead of billing |
| Claude plan | existing (Pro) | Custom connectors are available on Free (limited to one), Pro, Max, Team and Enterprise |
| GitHub public repo and Actions | USD 0 | |
| Apple Developer Program | USD 0 | Free Apple account with a weekly rebuild. USD 99 per year is the upgrade if background delivery needs it or the rebuild chore fails ([ADR-011](10-decision-log.md#adr-011--signing-free-account-with-weekly-rebuild)) |

Capacity: under about 7 MB of growth per year at the chosen grain plus a constant raw-payload buffer, so the 500 MB cap is not a constraint for decades ([04](04-data-model.md#7-sizing)). Vercel usage: roughly 100 function invocations a day, far below Hobby's monthly allowances.
