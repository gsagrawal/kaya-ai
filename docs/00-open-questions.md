# 00 · Open questions

Each open question lists the **default I will assume** if you do not answer, and **what it changes**. Questions that can invalidate a design decision are marked ⚠.

## Answered

| ID | Question | Your answer | Consequence in the design |
|---|---|---|---|
| Q1 | iPhone, iOS version, Watch | iOS 27.2 with Apple Watch | Grant Health Auto Export **All Recorded Data** access; the 30-day option would truncate the backfill ([08 · R4](08-feasibility-and-risks.md#risk-register)) |
| Q5 | Time-zone behaviour | The day follows the Apple Watch / iPhone time zone | Each sample keeps the UTC offset Apple recorded; "day" is local midnight to midnight in that offset, so it follows you when you travel. `USER_TZ` (Asia/Kolkata) is only a fallback for samples with no offset |
| Q9 | MCP language and host | Python | FastMCP and FastAPI on **Vercel Hobby**, two projects from one repo ([ADR-005](10-decision-log.md#adr-005--mcp-and-ingest-hosting), [ADR-010](10-decision-log.md#adr-010--two-python-services-one-repository)) |
| Q10 | Claude plan | Pro | You add the connector yourself under Customize → Connectors; API-key sign-in sends `Authorization: Bearer`. Spike S3 still confirms it end to end on your account and on mobile |

## Still open

| ID | Question | Default assumed | What it changes |
|---|---|---|---|
| Q2 | Do you own a Mac? | Not needed | Only matters if option A is ever revisited. |
| Q3 | HAE Premium: yearly subscription or lifetime purchase? | Lifetime (one-off, no renewal to forget) | Cost only. Confirm the price in your App Store region. |
| Q4 | Preferred units? | Metric: kg, km, kcal, cm, bpm, mmHg, mL/kg/min | Unit conversion table in [04](04-data-model.md#units-and-conversions). Source data is converted once, at ingest. |
| Q6 | Need per-minute heart rate or intraday curves? | No. Hourly min/avg/max is enough | Per-minute HR would be roughly 500k rows/year and threatens the 500 MB free tier. Workout heart-rate summaries are still kept. |
| Q7 | Retention? | Keep everything indefinitely; purge raw payloads after 14 days | Storage sizing in [04](04-data-model.md#7-sizing). |
| Q8 | Supabase and Vercel region? | Both in Mumbai if offered; otherwise the closest pair | Every query crosses the network between the Vercel function and Postgres, so a cross-continent pair adds latency to each MCP call. Whether Hobby lets you pick the function region is checked in spike S2/S7. |
| Q11 | Extra metrics later (HRV, SpO2, respiratory rate, walking metrics, nutrition)? | Not in v1; schema leaves room | Adds metric catalog rows only. |
| Q12 | Workout routes (GPS)? | Excluded | Large and highly sensitive (home and work locations). |
| Q13 | Repository license? | None for now (all rights reserved by default) | A docs-only repo is fine without one. Choose MIT or Apache-2.0 before adding code if you want others to reuse it. |
| Q14 | Should Claude ever write (for example, annotate a day with "sick")? | No. Read-only | A write path would need its own auth scope and an injection review. |
| Q15 | Is anyone else (spouse, coach) ever going to use this? | No, single user | Multi-user would need per-user keys and RLS by user, which this design deliberately avoids. |
