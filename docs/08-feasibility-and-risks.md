# 08 · Feasibility and risks

Conclusion up front: **the design is feasible at zero running cost.** The phone side is your own iOS app, installed from your Mac with a free Apple account. One question decides how fresh the data will be and must be answered first: **can a free Personal Team enable HealthKit Background Delivery (S1)?** If not, the app still works and stays complete, but it syncs only when it runs, and the fallbacks are listed below. The API-key connector on your Pro plan and on mobile (S3) and Python on Vercel (S2, S7) are the other gates. None is a blocker today, and each has a fallback.

## Verified facts

Checked on 2026-12-07 against the sources listed. "Partial" means the source says part of it.

| # | Claim | Source | Status |
|---|---|---|---|
| F1 | HealthKit exists only on the device; reading requires an app on the iPhone. There is no cloud API | developer.apple.com → HealthKit | ✅ |
| F2 | The HealthKit store is locked while the device is locked: reads fail, writes are queued | Apple developer forums (Apple engineer guidance) | ✅ |
| F3 | Background delivery for step count is limited to about once an hour even with immediate frequency; callbacks are best-effort | Apple documentation, `HKUpdateFrequency` | ✅ |
| F4 | From iOS 15, `enableBackgroundDelivery` requires the `com.apple.developer.healthkit.background-delivery` entitlement (Xcode: HealthKit capability → Background Delivery) | Apple documentation, developer forums | ✅ |
| F5 | Whether a **free Personal Team** can enable that entitlement is not stated in Apple documentation | – | ❓ spike S1 |
| F6 | Free Apple Account: profiles, App IDs (max 10) and devices (max 3) expire after 7 days. Apple Developer Program is USD 99/year | developer.apple.com → Choosing a membership | ✅ |
| F7 | HealthKit read-authorization denial is hidden from apps by design (a denied type returns no data) | Apple documentation | ✅ |
| F8 | Supabase Free: 500 MB database per project, 5 GB egress, 2 active projects, **pause after 1 week of inactivity**; Free projects have no point-in-time recovery | supabase.com/pricing, docs → billing and project pausing | ✅ |
| F9 | Supabase hosted MCP: OAuth (dynamic client registration) against your Supabase org; `project_ref` and `read_only` options; `project_ref` alone limits tools, not the token; docs advise against connecting production data; prompt injection is called the main risk even in read-only mode | supabase.com/docs/guides/ai-tools/mcp, MCP scoped-access doc, supabase.com/blog/mcp | ✅ |
| F10 | Claude custom connectors: remote MCP over HTTPS called from Anthropic's cloud; OAuth, or static bearer tokens / API keys via request headers (documented as beta); available on Free (one connector), Pro, Max, Team, Enterprise; same infrastructure serves web, desktop and mobile | claude.com/docs/connectors (building/authentication, custom), support.claude.com custom connectors | ✅ (beta flag noted) |
| F11 | Several open issues on the claude.ai MCP tracker report OAuth flows to third-party or self-hosted servers failing on claude.ai web while working elsewhere | github.com/anthropics/claude-ai-mcp issues | ✅ that the reports exist; unverified for any specific server |
| F12 | iOS 27: HealthKit lets a person share "Past 30 Days and Future Data" or "All Recorded Data and Future Data" | developer.apple.com → HealthKit research entitlement page | 🟡 stated for a related entitlement; applicability to this app confirmed in S5 |
| F13 | Vercel Hobby is free and restricted to personal, non-commercial use; if a Hobby limit is exceeded the feature stays unavailable until about 30 days have passed. Published Hobby allowances differ between doc versions (invocations 100,000 vs 1,000,000 a month; maximum duration 10 s default up to 60 s vs 300 s), all far above this workload | vercel.com/docs/plans/hobby, vercel.com/docs/accounts/plans/hobby-plan | ✅ for the rules; 🟡 for exact numbers |
| F14 | Vercel's Python runtime runs ASGI apps (FastAPI preset) as Vercel Functions on Python 3.12, 3.13 or 3.14, supports streaming, and has a 500 MB bundle limit | vercel.com/docs/functions/runtimes/python | ✅ |
| F15 | A stateless FastMCP server (`stateless_http`, JSON responses) on Vercel is shown in community examples; Vercel's own MCP guidance targets TypeScript (`mcp-handler`) | community repositories and posts; vercel.com MCP guide | 🟡 |
| F16 | Google Cloud Run: free tier of 180,000 vCPU-seconds and 2 million requests a month, scales to zero, needs a billing account; budget-based spend caps became generally available on 2026-10-12; Google publishes a FastMCP streamable-HTTP tutorial that deploys with IAM-only access | Google Cloud docs; third-party 2026 free-tier comparisons | ✅ tutorial; 🟡 free-tier numbers |
| F17 | Render free web services spin down after 15 minutes and take about a minute to wake; Fly.io has no free tier for new accounts; Koyeb requires a paid plan for new users since February 2026 | render.com articles; third-party 2026 comparisons | ✅ / 🟡 |
| F18 | Claude Pro and Max users add their own custom connectors under Customize → Connectors; sign-in can be an API key sent as `Authorization: Bearer`; Free is limited to one custom connector. The page does not say which plans get API-key sign-in | support.claude.com → custom connectors | ✅ / ❓ for plan availability |

## Not yet verified

| # | Unknown | Why it matters | Settled by |
|---|---|---|---|
| U1 | Whether a free Personal Team can enable Background Delivery, and how often observer wake-ups really arrive on a Watch-fed phone | Freshness of data; whether $99 is worth it | S1, S4 |
| U2 | Vercel function request-body limit, duration and cold-start time for the Python runtime; whether Hobby lets you choose the function region | Batch sizing and MCP latency | S2, S7 |
| U3 | Static `Authorization` header available on your plan and working from the Claude mobile app; tool-call timeout | The auth decision | S3 |
| U4 | Whether HealthKit statistics queries match the Health app's totals (iPhone and Watch merged) | Double counting | S5 |
| U5 | Whether "All Recorded Data" on iOS 27.2 gives a full 90 days to a freely signed app | Backfill | S5 |
| U6 | Whether Supabase counts ingest traffic as enough activity to prevent pausing; backup options on Free | Reliability | S6 |
| U7 | FastMCP (stateless) on Vercel: cold start, import time, connection handling through the Supabase pooler; Cloud Run as the fallback | Latency of the read path | S7 |
| U8 | Xcode and macOS versions needed for the iOS 27.2 SDK, and whether your Mac meets them | Whether you can build at all | S0 |

## Risk register

Likelihood and impact are L/M/H. "Residual" is after the mitigation.

| ID | Risk | L | I | Mitigation | Residual |
|---|---|---|---|---|---|
| R1 | Phone locked or app not running, so no sync (HealthKit is unreadable when locked) | H | M | Sync on unlock and launch; anchors and trailing windows repair gaps; `get_sync_status` exposes staleness | Low |
| R2 | Free signing profile expires after 7 days; missed rebuild stops the app | H | M | Rebuild every 6 days with a reminder; in-app warning from day 5; no data loss because HealthKit keeps the data; upgrade to the paid program if it keeps happening ([ADR-011](10-decision-log.md#adr-011--signing-free-account-with-weekly-rebuild)) | Medium |
| R3 | Static header connector unavailable on your plan or on mobile | M | H | Spike S3; fallback to OAuth (ADR-006) | Medium until S3 |
| R4 | iOS 27 sharing choice limits history to 30 days, so backfill is truncated | M | M | Grant "All Recorded Data" in Health → Data Access; verify in S5 | Low |
| R5 | Supabase pauses the free project, or there are no backups | M | M | Regular syncs keep it active; keep-alive job; the database is rebuildable from HealthKit through the in-app backfill; optional periodic export | Low |
| R6 | Vercel function limits (request size, duration, cold start) reject batches or slow responses | M | M | Batches of at most 2,000 items and 7-day windows; transactions sized to fit; S2 and S7 | Low |
| R7 | Double counting of steps or energy across iPhone and Watch | M | H | Statistics queries, which merge sources as the Health app does; S5 compares totals for 5 days | Low after S5 |
| R8 | Background Delivery unavailable on a free team, so no background wake-ups | M | M | S1 first; fallback: sync on open, background refresh, optional Shortcuts open-app automation, or pay $99 | Medium until S1 |
| R9 | Conversation-borne prompt injection leads to health data disclosure through another tool | L | H | Read-only server, no free text; connector hygiene (separate chats, ask-before-use) | Medium (user behaviour) |
| R10 | Token leak (screenshot, repo, logs, lost phone) | M | H | Separate tokens, scanning, rotation slots, Keychain storage, 401 without detail; the ingest token cannot read | Low |
| R11 | Time-zone or day-boundary errors (travel, midnight sleep) | M | M | Offset stored per row; night belongs to the date of its last segment; tests with travel fixtures | Low |
| R12 | Free-tier terms change | L | M | Portable Postgres plus two small services; sizing leaves a large margin | Low |
| R13 | Deletions or edits in the Health app are not propagated | M | L | Anchored queries return deleted UUIDs (soft delete); hourly window-replace; backfill re-reads 90 days | Low |
| R14 | Claude's static-header connector is beta and may change | M | M | OAuth fallback documented; the MCP contract is unchanged | Medium |
| R15 | Name overlap with other "Kaya AI" projects causes confusion | M | L | Description and topics disambiguate; the name can be changed cheaply before the repo is widely linked | Low |
| R16 | Vercel Hobby is non-commercial only and enforces usage limits; a policy change or an overrun disables the services | L | M | Personal use only; tiny traffic; Cloud Run fallback; portable ASGI code | Low |
| R17 | Function and database regions are far apart, making each MCP call slow | M | L | Pick matching regions where Hobby allows; one or two queries per tool; S7 measures it | Low |
| R18 | An iOS or Xcode update breaks the app | M | M | No third-party dependencies; small code surface; pin the Xcode version; weekly rebuild exposes breakage early | Low |
| R19 | Your Mac cannot run an Xcode that supports iOS 27.2 | L | H | Check in S0 before anything else; otherwise upgrade macOS or Xcode | Low after S0 |

## Spikes

Each spike is time-boxed, uses a throwaway Supabase project and synthetic or redacted data, and ends in a written result added to this file.

| ID | Question | Method | Pass criterion | Fallback if it fails | Effort |
|---|---|---|---|---|---|
| S0 | Can you build and install at all? | On your Mac: note macOS and Xcode versions, sign into Xcode with your Apple account, build an empty app with the HealthKit capability, install it on your iPhone (Developer Mode on) | App launches on the iPhone and the HealthKit permission sheet appears | Upgrade macOS or Xcode | 0.5 hour |
| S1 | Can a free Personal Team enable HealthKit Background Delivery? | In the same project tick Background Delivery under HealthKit; build; call `enableBackgroundDelivery` for step count; check for the error and watch for an observer callback after walking and unlocking | The capability builds with automatic signing, the call succeeds, and at least one observer wake-up is logged | Foreground-only plan (ADR-011): sync on open, background refresh, optional Shortcuts automation; or pay USD 99 | 15 minutes plus 1 day of observing |
| S2 | Can the ingest service accept the app's batches? | Deploy an echo FastAPI project to Vercel; POST synthetic `kaya.v1` bodies of 50 KB, 500 KB, 1 MB, 4 MB; note the platform's limit and time | A 7-day hourly window is accepted in one request under the time limit | Lower the window or batch size | 0.5 day |
| S3 | Does the connector work with an API-key (bearer) sign-in on your Pro plan, including mobile? | Deploy a minimal FastMCP project on Vercel with one dummy tool and a bearer check; add it under Customize → Connectors with API-key sign-in sent as `Authorization: Bearer`; call it from web and mobile | Tool visible and callable on both, 401 without the key, call time under 10 s | OAuth (Supabase Auth as the authorisation server, or a small shim) | 0.5 day |
| S4 | How reliable is background delivery on this phone? | Run the app for 7 days with an observer on each type, logging every wake-up with time and result; phone locked overnight | At least 90 percent of waking hours have a sync within 2 h of unlock; after unlock the gap is repaired within 15 min | Shortcuts open-app automation, or the paid program | 7 days elapsed, 1 hour work |
| S5 | Are the numbers right, and does the 90-day backfill work? | Run the backfill; compare steps and active energy for 5 days, workout count and last sleep night with the Health app; check the earliest sample date | Totals within 1 percent; 90 days present; permission is All Recorded Data | Fix the query or grouping; re-grant permissions | 0.5 day |
| S6 | Will the free project pause, and how do we back up? | Run S4's traffic for a week and check the dashboard; try a scheduled dump | No pause warning; one working export procedure | Keep-alive job; dashboard restore | included in S4 |
| S7 | Is Vercel Hobby good enough for the read path? | With the S3 server: measure cold and warm latency, a Supabase pooler query from the function, and region options; deploy the same app to Cloud Run once for comparison | Cold call under 5 s, warm under 1 s, no connector timeout | Move the MCP service to Cloud Run (billing account, budget cap) | 0.5 day |
| S8 | (Optional) Can a Shortcuts personal automation keep the app fresh? | Create an automation that opens the app a few times a day; observe sync gaps | Sync gaps under 6 h on weekdays | Accept sync-on-open only, or pay for background delivery | 1 hour plus a week |

## Go / no-go

S0 and S1 come first because they take about 15 minutes and decide whether the app is background-capable. Proceed to Phase 1 when S0, S2, S3 and S7 pass; S1 only changes the freshness expectation and the upgrade decision, not the architecture. S4, S5 and S6 run in parallel with later phases because they do not change the schema.
