# 06 · MCP server design

Status: proposed · Python (FastMCP) on Vercel Hobby per [ADR-005](10-decision-log.md#adr-005--mcp-and-ingest-hosting). The tool contract is independent of the host.

## 1. Transport and auth

| Item | Specification |
|---|---|
| Transport | MCP over Streamable HTTP, **stateless** (FastMCP `stateless_http` with JSON responses, so no session affinity is needed on a serverless host), single endpoint `POST /mcp` |
| Protocol capabilities | tools only. No resources, prompts, sampling or elicitation in v1, to keep the client surface small and mobile-friendly |
| Auth | `Authorization: Bearer <MCP_TOKEN>` supplied through the connector's API-key sign-in. Different secret from the ingest token. Constant-time comparison; two accepted slots (`MCP_TOKEN`, `MCP_TOKEN_NEXT`) for rotation |
| OAuth | Not in v1. If spike S3 shows static headers are unavailable on your plan, add OAuth 2.1 per [ADR-006](10-decision-log.md#adr-006--mcp-authentication) |
| Unauthenticated behaviour | 401 for every request, including `tools/list`; no tool names are revealed |
| Database access | role `mcp_reader`, `SELECT` on `api` views only |
| Rate limit | 60 tool calls per minute |
| Execution limits | 10 s per call (connect, rate check, queries and audit together); one snapshot per call; every query has a statement timeout of 5 s |

## 2. Tool catalogue

All tools are read-only and idempotent. Every tool is annotated `readOnlyHint: true` and `openWorldHint: false`. Dates are **local calendar dates** (`YYYY-MM-DD`) in the configured user time zone unless stated. Maximum range per call is 92 days; larger ranges are rejected with an instruction to page or use `granularity`.

| # | Tool | Purpose | Arguments | Returns |
|---|---|---|---|---|
| 1 | `get_sync_status` | Is the data fresh? Where are the gaps? | none | per stream (`hourly`, `quantity`, `sleep`, `blood_pressure`, `workouts`): `first_sample_at`, `last_sample_at`, `last_ingested_at`, `hours_stale`; overall `status` (`fresh`, `stale`, `no_data`) |
| 2 | `get_daily_summary` | Core day-by-day picture | `start_date`, `end_date` (default: last 7 days incl. today) | per date: steps, active_kcal, basal_kcal, total_kcal, hr_min/avg/max, resting_hr, sleep_total_h, workouts_count, workouts_minutes, weight_kg, body_fat_pct, waist_cm, vo2_max, `coverage_hours`, `is_partial` |
| 3 | `get_workouts` | Workout list with filters | `start_date`, `end_date`, optional `workout_type` (enum), `limit` ≤ 50, `order` (`asc`, `desc`) | per workout: `workout_id`, type, local date, start/end time, duration_min, distance_km, active_kcal, total_kcal, avg/max/min hr, intensity_met, is_indoor |
| 4 | `get_workout` | One workout in full | `workout_id` | the same fields for a single workout |
| 5 | `get_sleep` | Nightly sleep | `start_date`, `end_date` | per night: sleep_start, sleep_end, total/core/deep/rem/awake/in_bed hours |
| 6 | `get_body_measurements` | Weight, body fat, waist, VO2 max | `start_date`, `end_date`, optional `kinds[]` (enum) | time-ordered measurements with units |
| 7 | `get_blood_pressure` | Readings and averages | `start_date`, `end_date` | readings (systolic, diastolic, time), range average, count; reference-category label per reading. `start_date` and `end_date` select readings by each reading's own local date, which is the date at the UTC offset the phone recorded with it (not the configured `USER_TZ`, which formats timestamps and sets today's date, so the default `end_date`). `count` and the averages always cover the whole requested period, named by `summary_range` (`[start, end]`). When the readings are trimmed (200-row cap or the size cap, oldest dropped first), `_meta.range` shrinks to the dates of the readings returned while `summary_range` stays the requested period |
| 8 | `get_metric_trend` | Aggregated series and comparison | `metric` (enum), `start_date`, `end_date`, `granularity` (`day`, `week`, `month`), optional `compare_to_previous` (bool) | per bucket: min, avg, max, count; if requested, the same for the preceding equal-length period and the percent change |

`metric` enum for tool 8: `steps`, `active_kcal`, `basal_kcal`, `total_kcal`, `heart_rate_avg`, `resting_hr`, `sleep_total_h`, `weight_kg`, `body_fat_pct`, `waist_cm`, `vo2_max`, `workout_minutes`.

Eight tools is deliberate: few enough that the model chooses correctly, each answering a natural question. There is no SQL tool, no free-text search, and no tool that accepts anything but dates, numbers, booleans and enums.

## 3. Response conventions

1. **Compact JSON** with units in field names (`distance_km`, `weight_kg`), never ambiguous bare numbers.
2. Every response includes a `_meta` object: `timezone`, `generated_at`, `range`, `rows`, `truncated` (bool), `data_through` (latest sample time), and `notes` (fixed strings from a short allowlist such as `today_is_partial`, `daily_hr_avg_is_approximate`, `energy_total_null_low_coverage`).
3. **Row and size caps:** at most 92 daily rows, 50 workouts, 200 body or BP rows; responses stay under about 8 KB by default. If a cap is hit, `truncated: true` and a fixed message tells the model how to narrow the query.
4. **Nulls, not zeros,** for missing data; `coverage_hours` tells the model how complete a day is.
5. **Empty results** return `rows: 0` and the data window (`data_through`), so Claude can say "nothing recorded" versus "not synced yet".
6. **Errors** are typed and short (`invalid_argument`, `range_too_large`, `not_found`, `rate_limited`, `internal`), never include SQL or stack traces.
7. **Descriptions** in tool schemas explain the date semantics and units in plain language, so the model does not have to guess.

Illustrative response shape (synthetic values, not real data):

```json
{
  "_meta": {"timezone":"Asia/Kolkata","range":["2026-12-01","2026-12-02"],"rows":2,"truncated":false,"data_through":"2026-12-02T21:00:00+05:30","notes":["today_is_partial"]},
  "days": [
    {"date":"2026-12-01","steps":9120,"active_kcal":540,"basal_kcal":1680,"total_kcal":2220,"hr_min":48,"hr_avg":71,"hr_max":152,"resting_hr":55,"sleep_total_h":7.1,"coverage_hours":24,"is_partial":false},
    {"date":"2026-12-02","steps":4100,"active_kcal":210,"basal_kcal":790,"total_kcal":null,"hr_min":50,"hr_avg":69,"hr_max":118,"resting_hr":null,"sleep_total_h":null,"coverage_hours":10,"is_partial":true}
  ]
}
```

## 4. Prompt-injection and safety design

Health data is mostly numbers, but a connector is still a channel into the model's context. Controls, from strongest to weakest:

| # | Control | Effect |
|---|---|---|
| 1 | **No free text stored or returned** from HealthKit or other apps (workout names, source and device names, metadata, notes) | The only strings in a response are fixed keys, ISO dates and enums chosen by this system, so data cannot carry instructions |
| 2 | Ingest rejects strings where numbers or enums are expected | A poisoned payload cannot smuggle text into any column |
| 3 | Tools accept only typed arguments (dates, numbers, enums, booleans) | Nothing the model says can become SQL or a path |
| 4 | Parameterised, fixed queries over views; statement timeout and row caps | No arbitrary reads, no resource exhaustion |
| 5 | `mcp_reader` can only read `api` views | Even a bug cannot reach raw payloads or write |
| 6 | Read-only: no tool writes anything except the audit log | Nothing to hijack into a destructive action |
| 7 | Tool results are plain structured data with no instructions or links | Reduces what the model might treat as a command |
| 8 | Audit log of every call | After-the-fact review |

**Residual risk that this server cannot remove:** if the *same Claude conversation* also reads untrusted content (a web page, an email, a shared document) and has a tool that can send data out, injected text there could ask the model to repeat your health data to an external destination. This is the standard "private data + untrusted content + exfiltration channel" combination. Mitigations: use this connector in conversations that do not also browse or read untrusted documents, keep the connector's per-tool permission on "ask" for sensitive chats, and keep the connector disabled in conversations that use web or email tools.

## 5. Connector setup (once the server exists)

1. Deploy the `kaya-mcp` Vercel project and note its HTTPS URL (`https://<mcp-host>/mcp`).
2. In Claude (web, Pro plan), open Customize → Connectors → Add custom connector, paste the URL, and choose **API key** sign-in sent as `Authorization: Bearer`; enter `<MCP_TOKEN>` as the key. (Anthropic's page does not state which plans get API-key sign-in, so spike S3 confirms it on your account.)
3. Open a new chat, enable the connector, and run the acceptance questions in [01 §8](01-requirements.md#8-acceptance-criteria-system-level).
4. Confirm the connector also shows and works in the Claude mobile app (spike S3).

If the API-key option is not available, see the OAuth fallback in ADR-006.

## 6. Out of scope for the server

Writing data, running arbitrary SQL, exposing the schema, returning raw or per-sample data beyond the capped tools above, workout routes, medical advice or diagnosis text.
