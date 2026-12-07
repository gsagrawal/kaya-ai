# 08 · Feasibility and risks

Conclusion up front: **the design is feasible with free tiers plus a USD 7–25 app purchase.** Three facts must be proven by short spikes before building (the HAE payload shape, the claude.ai static-header connector on your plan and mobile, and HAE background reliability). None of them is a blocker today, and each has a fallback.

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
| F8 | Supabase Free: 500 MB database per project, 5 GB egress, 500k Edge Function invocations per month, 2 active projects, **pause after 1 week of inactivity**; Free projects have no point-in-time recovery | supabase.com/pricing, docs → billing and project pausing | ✅ |
| F9 | Supabase hosted MCP: OAuth (dynamic client registration) against your Supabase org; `project_ref` and `read_only` options; `project_ref` alone limits tools, not the token; docs advise against connecting production data; prompt injection is called the main risk even in read-only mode | supabase.com/docs/guides/ai-tools/mcp, MCP scoped-access doc, supabase.com/blog/mcp | ✅ |
| F10 | Claude custom connectors: remote MCP over HTTPS called from Anthropic's cloud; OAuth, or static bearer tokens / API keys via request headers (documented as beta); available on Free (one connector), Pro, Max, Team, Enterprise; same infrastructure serves web, desktop and mobile | claude.com/docs/connectors (building/authentication, custom), support.claude.com custom connectors | ✅ (beta flag noted) |
| F11 | Several open issues on the claude.ai MCP tracker report OAuth flows to third-party or self-hosted servers failing on claude.ai web while working elsewhere | github.com/anthropics/claude-ai-mcp issues | ✅ that the reports exist; unverified for any specific server |
| F12 | iOS 27: HealthKit lets a person share "Past 30 Days and Future Data" or "All Recorded Data and Future Data" | developer.apple.com → HealthKit research entitlement page | 🟡 stated in Apple documentation for a related entitlement; applicability to HAE to be confirmed (S5) |

## Not yet verified

| # | Unknown | Why it matters | Settled by |
|---|---|---|---|
| U1 | Exact HAE metric names, hourly grouping per metric, whether iPhone and Watch values are merged, whether workout `id` is stable | Schema keys and double counting | S1 |
| U2 | Edge Function maximum request size, CPU and wall-clock limits, and behaviour of HAE batching against them | Payload sizing | S2 |
| U3 | Static `Authorization` header available on your plan and working from the Claude mobile app; tool-call timeout | The auth decision | S3 |
| U4 | HAE background run reliability (gap distribution) with a locked phone overnight | Freshness requirement | S4 |
| U5 | Can HAE export a custom 90-day range, and does iOS 27 restrict history to 30 days | Backfill | S5 |
| U6 | Whether Supabase counts hourly Edge Function traffic as enough activity to prevent pausing; backup options on Free | Reliability | S6 |
| U7 | Free container hosts for FastMCP: cold start and terms | Only if Python is chosen | S7 |

## Risk register

Likelihood and impact are L/M/H. "Residual" is after the mitigation.

| ID | Risk | L | I | Mitigation | Residual |
|---|---|---|---|---|---|
| R1 | HAE background runs are skipped or delayed (phone locked, Low Power Mode, iOS heuristics) | H | M | Rolling windows repair gaps; `get_sync_status` exposes staleness; optional alert; manual open of HAE flushes | Low |
| R2 | HAE payload differs from documentation (names, grouping, units) | M | M | Spike S1 before coding; adapter isolates the format; row rejections are visible | Low |
| R3 | Static header connector unavailable on your plan or on mobile | M | H | Spike S3; fallback to OAuth (ADR-006); fallback hosting changes if needed | Medium until S3 |
| R4 | iOS 27 sharing choice limits history to 30 days, so backfill is truncated | M | M | Grant "All Recorded Data" in Health → Data Access; verify in S5 | Low |
| R5 | Supabase pauses the free project, or there are no backups | M | M | Hourly ingest keeps it active; keep-alive job; database is rebuildable from HealthKit; optional periodic export | Low |
| R6 | Edge Function limits reject large payloads or time out | M | M | HAE batching and 7-day windows; transactions sized to fit; S2 | Low |
| R7 | Double counting of steps or energy across sources | M | H | Use HAE's summarised statistics; S1 compares totals to the Health app | Low after S1 |
| R8 | HAE changes pricing, format or is abandoned | L | M | Adapter boundary; option A documented as the fallback | Low |
| R9 | Conversation-borne prompt injection leads to health data disclosure through another tool | L | H | Read-only server, no free text; connector hygiene (separate chats, ask-before-use) | Medium (user behaviour) |
| R10 | Token leak (screenshot, repo, logs) | M | H | Separate tokens, scanning, rotation slots, 401 without detail; ingest token cannot read | Low |
| R11 | Time-zone or day-boundary errors (travel, midnight sleep) | M | M | Store offset per row; define `night_date` as wake date; tests with travel fixtures | Low |
| R12 | Free-tier terms change | L | M | Design is portable Postgres plus two small functions; sizing leaves large margin | Low |
| R13 | Workout `id` unstable, creating duplicate workouts | L | M | Fallback key hash of (type, start, end); S1 checks | Low |
| R14 | Claude's static-header connector is beta and may change | M | M | OAuth fallback documented; the MCP contract is unchanged | Medium |
| R15 | Name overlap with other "Kaya AI" projects causes confusion | M | L | Description and topics disambiguate; the name can still be changed cheaply before the repo is widely linked | Low |

## Spikes

Each spike is time-boxed, uses a throwaway Supabase project and synthetic or redacted data, and ends in a written result added to this file.

| ID | Question | Method | Pass criterion | Fallback if it fails | Effort |
|---|---|---|---|---|---|
| S1 | What does HAE really send? | Install HAE Premium; run Manual Export (JSON, summarise on) for each of the four automation configurations; save, **redact**, and keep only a synthetic reduction in `fixtures/` | Metric names, grouping, units, sleep shape and workout `id` recorded; steps and active-energy totals for 3 days match the Health app within 1 percent | Adjust the catalog; if sources are not merged, add `source_class` to keys | 0.5 day |
| S2 | Can the function accept HAE's batches? | Deploy an echo function; POST synthetic bodies of 50 KB, 500 KB, 1 MB, 5 MB; measure limits and time; point a real HAE batch at it | A realistic 7-day hourly payload is accepted in one or few requests under the time limit | Lower window or batch size in HAE; split ingestion across two functions | 0.5 day |
| S3 | Does the connector work with a static bearer on your plan, including mobile? | Deploy a minimal MCP server with one dummy tool and a bearer check; add it as a custom connector using Request headers; call it from web and mobile | Tool visible and callable on both, 401 without header, call time under 10 s | OAuth (Supabase Auth as the authorisation server, or a small OAuth shim) | 0.5 day |
| S4 | How reliable are HAE background runs? | Run the hourly activity automation for 7 days writing batches to a log table; phone locked overnight | At least 90 percent of waking hours have a batch within 2 h; after unlock the gap is repaired within 15 min | Raise cadence, add a Shortcuts automation to open HAE on a schedule, or reconsider option A | 7 days elapsed, 1 hour work |
| S5 | Can the 90-day backfill be loaded? | Export 90 days in HAE; check history permission; replay through the echo endpoint | 90 days of hourly activity and all workouts present; permission set to All Recorded Data | Export in several smaller ranges; adjust Health permissions | 0.5 day |
| S6 | Will the free project pause, and how do we back up? | Run S4's hourly traffic for a week and check the dashboard; try a scheduled dump | No pause warning; one working export procedure | Add a keep-alive job; document dashboard restore | included in S4 |
| S7 | Only if Python: which free host works for FastMCP? | Deploy the same dummy server to two candidate hosts; measure cold start and connector behaviour | Cold start under 5 s and no connector timeout | Stay on the Edge Function host | 0.5 day |

## Go / no-go

Proceed to Phase 1 when S1, S2 and S3 pass. S4 and S5 can run in parallel with Phase 1 because they do not change the schema unless S1 reveals separate sources.
