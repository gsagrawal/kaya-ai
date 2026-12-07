# 00 · Open questions

Each question lists the **default I will assume** if you do not answer, and **what it changes**. Questions that can invalidate a design decision are marked ⚠.

| ID | Question | Default assumed | What it changes |
|---|---|---|---|
| Q1 ⚠ | Which iPhone, iOS version and Apple Watch model? Is the Watch the main source of heart rate, sleep and workouts? | iOS 27 or later, a recent Apple Watch | iOS 27 changed HealthKit sharing: people may now grant "Past 30 Days and Future Data" instead of all history. The 90-day backfill needs **All Recorded Data**. See [08 · R4](08-feasibility-and-risks.md#risk-register). |
| Q2 | Do you own a Mac? | Not needed | Only matters if option A is ever revisited. |
| Q3 | HAE Premium: yearly subscription or lifetime purchase? | Lifetime (one-off, no renewal to forget) | Cost only. Confirm the price in your App Store region. |
| Q4 | Preferred units? | Metric: kg, km, kcal, cm, bpm, mmHg, mL/kg/min | Unit conversion table in [04](04-data-model.md#units-and-conversions). Source data is converted once, at ingest. |
| Q5 ⚠ | Time zone behaviour: always Asia/Kolkata, or do you travel and want "local day" to follow you? | Store the UTC instant plus the offset recorded in each sample; "day" = the day in the sample's own offset | Affects every daily rollup and the definition of a "night" of sleep. |
| Q6 | Need per-minute heart rate or intraday curves? | No. Hourly min/avg/max is enough | Per-minute HR would be roughly 500k rows/year and threatens the 500 MB free tier. Workout heart-rate summaries are still kept. |
| Q7 | Retention? | Keep everything indefinitely; purge raw payloads after 14 days | Storage sizing in [04](04-data-model.md#7-sizing). |
| Q8 | Supabase region? | Mumbai (ap-south-1), if offered on the free tier | Latency and data residency. Confirm availability when creating the project. |
| Q9 ⚠ | MCP server language and host: TypeScript Edge Function on the same Supabase project, or Python FastMCP on a separate free host? | TypeScript Edge Function (one vendor, no cold-start spin-down) | See [ADR-005](10-decision-log.md#adr-005--mcp-server-hosting-proposed). Choose Python only if you want to maintain it in Python and accept a second host. |
| Q10 ⚠ | Which Claude plan will own the connector (Free, Pro, Max, Team, Enterprise)? | Pro or Max, personal workspace | Static-header connectors are documented as a beta feature configured in the connector dialog. Spike S3 confirms it on your plan and on mobile. |
| Q11 | Extra metrics later (HRV, SpO2, respiratory rate, walking metrics, nutrition)? | Not in v1; schema leaves room | Adds metric catalog rows only. |
| Q12 | Workout routes (GPS)? | Excluded | Large and highly sensitive (home and work locations). |
| Q13 | Repository license? | None for now (all rights reserved by default) | A docs-only repo is fine without one. Choose MIT or Apache-2.0 before adding code if you want others to reuse it. |
| Q14 | Should Claude ever write (for example, annotate a day with "sick")? | No. Read-only | A write path would need its own auth scope and an injection review. |
| Q15 | Is anyone else (spouse, coach) ever going to use this? | No, single user | Multi-user would need per-user keys and RLS by user, which this design deliberately avoids. |
