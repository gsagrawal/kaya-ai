# 08 · Feasibility and risks

Conclusion up front: **the design is feasible with free tiers plus a USD 7–25 app purchase.** Three facts must be proven by short spikes before building (the HAE payload shape, the API-key connector on your Pro plan and on mobile, and HAE background reliability); the Python-on-Vercel hosting adds one more check (S7). None of them is a blocker today, and each has a fallback.

## Verified facts

Checked on 2026-12-07 against the sources listed. "Partial" means the source says part of it.

| # | Claim | Source | Status |
|---|---|---|---|
| F1 | HAE exports to any REST API via HTTP POST with custom headers (for example `Authorization: Bearer …`); also sends `automation-name`, `automation-id`, `automation-aggregation`, `automation-period`, `session-id`; supports Batch Requests | help.healthyapps.dev → Automations → REST API | ✅ |
| F2 | HAE cadence is minutes, hours, days or weeks and is "a desired background cadence, not a guaranteed schedule"; the device must be unlocked when data is read; Background App Refresh must be on; iOS may delay or skip runs | same | ✅ |
| F3 | HAE date ranges: Default (previous day and today), Since Last Sync, Today, Yesterday, Previous 7 Days. Retry behaviour, default timeout and payload size limits are not documented | same | ✅ / ❓ for the undocumented parts |
| F4 | HAE JSON: metrics have `name`, `units`, `data[]` with `qty`, `date` (`yyyy-MM-dd HH:mm:ss Z`), `source`; heart rate uses `Min`/`Avg`/`Max`; blood pressure uses `systolic`/`diastolic`; sleep summarised per night with stage hours, or as segments; workouts v2 have `id`, `name`, `start`, `end`, `duration`, `distance`, `activeEnergyBurned`, `heartRate{min,avg,max}`, `intensity`; metric samples have no ids | help.healthyapps.dev → Export format (health metrics, workouts) | ✅ for shape; ❓ for the exact names of weight, body fat, waist, VO2 max, basal energy, which the page does not list |
| F5 | HAE Premium (needed for REST API) US prices: monthly 1.99, annual 6.99, lifetime 24.99; Basic 2.99; 7-day trial | App Store listing | ✅ |
| F6 | Free Apple Account: profiles, App IDs (max 10) and devices (max 3) expire after 7 days. Apple Developer Program is USD 99/year | developer.apple.com → Choosing a membership | ✅ |
| F7 | HealthKit capability can run on a free Personal Team; paid builds last about a year | expo.dev and flaviocopes.com guides | 🟡 secondary sources |
| F8 | Supabase Free: 500 MB database per project, 5 GB egress, 2 active projects, **pause after 1 week of inactivity**; Free projects have no point-in-time recovery | supabase.com/pricing, docs → billing and project pausing | ✅ |
| F9 | Supabase hosted MCP: OAuth (dynamic client registration) against your Supabase org; `project_ref` and `read_only` options; `project_ref` alone limits tools, not the token; docs advise against connecting production data; prompt injection is called the main risk even in read-only mode | supabase.com/docs/guides/ai-tools/mcp, MCP scoped-access doc, supabase.com/blog/mcp | ✅ |
| F10 | Claude custom connectors: remote MCP over HTTPS called from Anthropic's cloud; OAuth, or static bearer tokens / API keys via request headers (documented as beta); available on Free (one connector), Pro, Max, Team, Enterprise; same infrastructure serves web, desktop and mobile | claude.com/docs/connectors (building/authentication, custom), support.claude.com custom connectors | ✅ (beta flag noted) |
| F11 | Several open issues on the claude.ai MCP tracker report OAuth flows to third-party or self-hosted servers failing on claude.ai web while working elsewhere | github.com/anthropics/claude-ai-mcp issues | ✅ that the reports exist; unverified for any specific server |
| F12 | iOS 27: HealthKit lets a person share "Past 30 Days and Future Data" or "All Recorded Data and Future Data" | developer.apple.com → HealthKit research entitlement page | 🟡 stated in Apple documentation for a related entitlement; applicability to HAE to be confirmed (S5) |
| F13 | Vercel Hobby is free and restricted to personal, non-commercial use; if a Hobby limit is exceeded the feature stays unavailable until about 30 days have passed. Published Hobby allowances differ between doc versions (invocations 100,000 vs 1,000,000 a month; maximum duration 10 s default up to 60 s vs 300 s), all far above this workload | vercel.com/docs/plans/hobby, vercel.com/docs/accounts/plans/hobby-plan | ✅ for the rules; 🟡 for exact numbers |
| F14 | Vercel's Python runtime runs ASGI apps (FastAPI preset) as Vercel Functions on Python 3.12, 3.13 or 3.14, supports streaming, and has a 500 MB bundle limit | vercel.com/docs/functions/runtimes/python | ✅ |
| F15 | A stateless FastMCP server (`stateless_http`, JSON responses) on Vercel is shown in community examples; Vercel's own MCP guidance targets TypeScript (`mcp-handler`) | community repositories and posts; vercel.com MCP guide | 🟡 |
| F16 | Google Cloud Run: free tier of 180,000 vCPU-seconds and 2 million requests a month, scales to zero, needs a billing account; budget-based spend caps became generally available on 2026-10-12; Google publishes a FastMCP streamable-HTTP tutorial that deploys with IAM-only access | Google Cloud docs; third-party 2026 free-tier comparisons | ✅ tutorial; 🟡 free-tier numbers |
| F17 | Render free web services spin down after 15 minutes and take about a minute to wake; Fly.io has no free tier for new accounts; Koyeb requires a paid plan for new users since February 2026 | render.com articles; third-party 2026 comparisons | ✅ / 🟡 |
| F18 | Claude Pro and Max users add their own custom connectors under Customize → Connectors; sign-in can be an API key sent as `Authorization: Bearer`; Free is limited to one custom connector. The page does not say which plans get API-key sign-in | support.claude.com → custom connectors | ✅ / ❓ for plan availability |

## Not yet verified

| # | Unknown | Why it matters | Settled by |
|---|---|---|---|
| U1 | Exact HAE metric names, hourly grouping per metric, whether iPhone and Watch values are merged, whether workout `id` is stable | Schema keys and double counting | S1 |
| U2 | Vercel function request-body limit, duration and cold-start time for the Python runtime, and the behaviour of HAE batching against them; whether Hobby lets you choose the function region | Payload sizing and MCP latency | S2, S7 |
| U3 | Static `Authorization` header available on your plan and working from the Claude mobile app; tool-call timeout | The auth decision | S3 |
| U4 | HAE background run reliability (gap distribution) with a locked phone overnight | Freshness requirement | S4 |
| U5 | Can HAE export a custom 90-day range, and does iOS 27 restrict history to 30 days | Backfill | S5 |
| U6 | Whether Supabase counts hourly ingest traffic as enough activity to prevent pausing; backup options on Free | Reliability | S6 |
| U7 | FastMCP (stateless) on Vercel: cold start, import time, connection handling through the Supabase pooler; Cloud Run as the fallback | Latency and reliability of the read path | S7 |

## Risk register

Likelihood and impact are L/M/H. "Residual" is after the mitigation.

| ID | Risk | L | I | Mitigation | Residual |
|---|---|---|---|---|---|
| R1 | HAE background runs are skipped or delayed (phone locked, Low Power Mode, iOS heuristics) | H | M | Rolling windows repair gaps; `get_sync_status` exposes staleness; optional alert; manual open of HAE flushes | Low |
| R2 | HAE payload differs from documentation (names, grouping, units) | M | M | Spike S1 before coding; adapter isolates the format; row rejections are visible | Low |
| R3 | Static header connector unavailable on your plan or on mobile | M | H | Spike S3; fallback to OAuth (ADR-006); fallback hosting changes if needed | Medium until S3 |
| R4 | iOS 27 sharing choice limits history to 30 days, so backfill is truncated | M | M | Grant "All Recorded Data" in Health → Data Access; verify in S5 | Low |
| R5 | Supabase pauses the free project, or there are no backups | M | M | Hourly ingest keeps it active; keep-alive job; database is rebuildable from HealthKit; optional periodic export | Low |
| R6 | Vercel function limits (request size, duration, cold start) reject large payloads or slow responses | M | M | HAE batching and 7-day windows; transactions sized to fit; S2 and S7 | Low |
| R7 | Double counting of steps or energy across sources | M | H | Use HAE's summarised statistics; S1 compares totals to the Health app | Low after S1 |
| R8 | HAE changes pricing, format or is abandoned | L | M | Adapter boundary; option A documented as the fallback | Low |
| R9 | Conversation-borne prompt injection leads to health data disclosure through another tool | L | H | Read-only server, no free text; connector hygiene (separate chats, ask-before-use) | Medium (user behaviour) |
| R10 | Token leak (screenshot, repo, logs) | M | H | Separate tokens, scanning, rotation slots, 401 without detail; ingest token cannot read | Low |
| R11 | Time-zone or day-boundary errors (travel, midnight sleep) | M | M | Store offset per row; define `night_date` as wake date; tests with travel fixtures | Low |
| R12 | Free-tier terms change | L | M | Design is portable Postgres plus two small functions; sizing leaves large margin | Low |
| R13 | Workout `id` unstable, creating duplicate workouts | L | M | Fallback key hash of (type, start, end); S1 checks | Low |
| R14 | Claude's static-header connector is beta and may change | M | M | OAuth fallback documented; the MCP contract is unchanged | Medium |
| R15 | Name overlap with other "Kaya AI" projects causes confusion | M | L | Description and topics disambiguate; the name can still be changed cheaply before the repo is widely linked | Low |
| R16 | Vercel Hobby is non-commercial only and enforces usage limits; a policy change or an overrun disables the services | L | M | Personal use only; tiny traffic; fallback host (Cloud Run) documented; repo is portable ASGI | Low |
| R17 | Function and database regions are far apart, making each MCP call slow | M | L | Pick matching regions where Hobby allows; one or two queries per tool; S7 measures it | Low |

## Spikes

Each spike is time-boxed, uses a throwaway Supabase project and synthetic or redacted data, and ends in a written result added to this file.

| ID | Question | Method | Pass criterion | Fallback if it fails | Effort |
|---|---|---|---|---|---|
| S1 | What does HAE really send? | Install HAE Premium; run Manual Export (JSON, summarise on) for each of the four automation configurations; save, **redact**, and keep only a synthetic reduction in `fixtures/` | Metric names, grouping, units, sleep shape and workout `id` recorded; steps and active-energy totals for 3 days match the Health app within 1 percent | Adjust the catalog; if sources are not merged, add `source_class` to keys | 0.5 day |
| S2 | Can the ingest service accept HAE's batches? | Deploy an echo FastAPI project to Vercel; POST synthetic bodies of 50 KB, 500 KB, 1 MB, 4 MB; note the platform's limit and time; point a real HAE batch at it | A realistic 7-day hourly payload is accepted in one or few requests under the time limit | Lower the window or batch size in HAE; split by metric group | 0.5 day |
| S3 | Does the connector work with an API-key (bearer) sign-in on your Pro plan, including mobile? | Deploy a minimal FastMCP project on Vercel with one dummy tool and a bearer check; add it under Customize → Connectors with API-key sign-in sent as `Authorization: Bearer`; call it from web and mobile | Tool visible and callable on both, 401 without the key, call time under 10 s | OAuth (Supabase Auth as the authorisation server, or a small shim) | 0.5 day |
| S4 | How reliable are HAE background runs? | Run the hourly activity automation for 7 days writing batches to a log table; phone locked overnight | At least 90 percent of waking hours have a batch within 2 h; after unlock the gap is repaired within 15 min | Raise cadence, add a Shortcuts automation to open HAE on a schedule, or reconsider option A | 7 days elapsed, 1 hour work |
| S5 | Can the 90-day backfill be loaded? | Export 90 days in HAE; check history permission; replay through the echo endpoint | 90 days of hourly activity and all workouts present; permission set to All Recorded Data | Export in several smaller ranges; adjust Health permissions | 0.5 day |
| S6 | Will the free project pause, and how do we back up? | Run S4's hourly traffic for a week and check the dashboard; try a scheduled dump | No pause warning; one working export procedure | Add a keep-alive job; document dashboard restore | included in S4 |
| S7 | Is Vercel Hobby good enough for the read path? | With the S3 server: measure cold and warm latency, a Supabase pooler query from the function, and region options; deploy the same app to Cloud Run once for comparison | Cold call under 5 s, warm under 1 s, no connector timeout | Move the MCP service to Cloud Run (billing account, budget cap) | 0.5 day |

## Go / no-go

Proceed to Phase 1 when S1, S2, S3 and S7 pass. S4 and S5 can run in parallel with Phase 1 because they do not change the schema unless S1 reveals separate sources.
