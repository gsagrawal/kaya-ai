# 04 · Data model

Status: proposed · The model is specified as tables, keys and rules rather than SQL, to be translated into migrations in Phase 1 ([09](09-implementation-plan.md)).

## 1. Principles

1. **Two schemas.** `health` holds tables and is never exposed through Supabase's Data API. `api` holds read-only views and is the only thing the MCP role can see.
2. **Natural keys for idempotency.** Every sample table has a primary key made of the metric and the time it describes. Re-ingesting the same data overwrites the same row.
3. **Canonical units, stored once.** Source units are converted at ingest; the database only holds metric units.
4. **Time is an instant plus an offset.** Each row stores a UTC timestamp and the UTC offset in minutes reported by the source, from which the "local day" is derived and stored.
5. **No free text from the source.** Names, sources, device labels, notes and metadata are not stored in analytics tables ([07](07-security-and-privacy.md#6-prompt-injection)). Workout types are mapped to an enum.
6. **Derived values are derived.** Total energy and daily rollups are views, never ingested.

## 2. Tables in schema `health`

### 2.1 `ingest_batch` (one row per received request)

| Column | Type | Notes |
|---|---|---|
| id | uuid, PK | generated |
| received_at | timestamptz | server time |
| automation_name, automation_id, session_id | text (length-limited) | from HAE headers; informational |
| payload_sha256 | text, unique | optional fast path: identical payload already processed |
| status | enum `ok`, `partial`, `failed` | |
| n_received, n_upserted, n_rejected | int | row-level counts |
| reject_summary | jsonb | counts by reason code, never raw values |
| duration_ms | int | |

### 2.2 `raw_payload` (short-lived)

| Column | Type | Notes |
|---|---|---|
| batch_id | uuid, PK and FK → ingest_batch | |
| body | jsonb | exact request body, for replay and debugging |
| expires_at | timestamptz | received_at + 14 days; purged by a scheduled job |

### 2.3 `metric_hourly` (steps, active energy, resting energy, heart rate)

| Column | Type | Notes |
|---|---|---|
| metric | enum | `steps`, `active_energy`, `basal_energy`, `heart_rate` |
| bucket_start | timestamptz | start of the hour, UTC |
| tz_offset_min | smallint | offset at that time |
| local_date | date | derived at ingest from bucket_start + offset |
| qty | numeric, null | for cumulative metrics (steps count, energy kcal) |
| min_val, avg_val, max_val | numeric, null | for `heart_rate` (bpm) |
| ingest_batch_id | uuid | last writer |
| updated_at | timestamptz | |
| **Primary key** | (metric, bucket_start) | |
| Checks | qty ≥ 0; min ≤ avg ≤ max; plausibility bounds in [05](05-ingestion-design.md#4-validation) | |

Assumption A4 (HAE's summarised export already merges iPhone and Watch so steps are not double-counted) is validated in spike S1. If sources arrive separately, a `source_class` column joins the key and the views pick a priority rule.

### 2.4 `metric_daily` (resting heart rate, VO2 max as daily values)

| Column | Type | Notes |
|---|---|---|
| metric | enum | `resting_heart_rate` (bpm), `vo2_max` (mL/kg/min) |
| local_date | date | |
| qty | numeric | |
| tz_offset_min | smallint | |
| ingest_batch_id, updated_at | | |
| **Primary key** | (metric, local_date) | |

VO2 max is sparse; if HAE delivers it per reading, it is reduced to one value per local day (last reading wins).

### 2.5 `body_measurement` (weight, body fat, waist)

| Column | Type | Notes |
|---|---|---|
| kind | enum | `weight` (kg), `body_fat` (percent 0–100), `waist` (cm) |
| measured_at | timestamptz | |
| tz_offset_min, local_date | | |
| qty | numeric | |
| ingest_batch_id, updated_at | | |
| **Primary key** | (kind, measured_at) | |

### 2.6 `blood_pressure_reading`

| Column | Type | Notes |
|---|---|---|
| measured_at | timestamptz | |
| tz_offset_min, local_date | | |
| systolic, diastolic | smallint | mmHg |
| ingest_batch_id, updated_at | | |
| **Primary key** | (measured_at) | |
| Checks | 50 ≤ systolic ≤ 260; 30 ≤ diastolic ≤ 160; diastolic < systolic | |

### 2.7 `sleep_night`

| Column | Type | Notes |
|---|---|---|
| night_date | date, PK | the **local date of waking** (sleep_end), so a night that spans midnight belongs to the morning it ends |
| sleep_start, sleep_end | timestamptz | |
| tz_offset_min | smallint | |
| total_h, core_h, deep_h, rem_h, asleep_unspecified_h, awake_h, in_bed_h | numeric | hours; total = core + deep + rem + unspecified asleep |
| ingest_batch_id, updated_at | | |

If HAE delivers sleep as individual stage segments (summarize off), the ingest adapter folds segments into nights before writing, so the table shape does not change.

### 2.8 `workout`

| Column | Type | Notes |
|---|---|---|
| workout_id | text, PK | HAE v2 `id`. If spike S1 shows it is not stable across exports, the key becomes a hash of (type, start, end) |
| type | enum | allowlist mapped from the source name (`running`, `walking`, `cycling`, `swimming`, `hiit`, `strength`, `yoga`, `hiking`, `other`, …); unknown names map to `other` |
| start_at, end_at | timestamptz | |
| tz_offset_min, local_date | | local_date from start_at |
| duration_s | int | |
| distance_km | numeric, null | converted from mi if needed |
| active_kcal, total_kcal | numeric, null | |
| avg_hr, max_hr, min_hr | smallint, null | bpm |
| intensity_met | numeric, null | |
| is_indoor | boolean, null | |
| ingest_batch_id, updated_at | | |

No route, no per-sample heart rate, no name, no source, no metadata blob.

### 2.9 `mcp_audit`

| Column | Type | Notes |
|---|---|---|
| id, called_at | | |
| tool | text | |
| arguments | jsonb | validated arguments only |
| rows_returned, duration_ms | int | |
| status | enum | `ok`, `rejected`, `error` |

Retained 90 days.

## 3. Metric catalog (the one place new metrics are added)

| Canonical metric | Target table | HAE name (to confirm) | Canonical unit | Source units accepted | Daily rollup |
|---|---|---|---|---|---|
| steps | metric_hourly | step_count | count | count | sum |
| active_energy | metric_hourly | active_energy | kcal | kcal, kJ | sum |
| basal_energy | metric_hourly | basal_energy_burned | kcal | kcal, kJ | sum |
| heart_rate | metric_hourly | heart_rate | bpm | count/min | min of mins, max of maxes, mean of hourly avgs |
| resting_heart_rate | metric_daily | resting_heart_rate | bpm | count/min | the value |
| vo2_max | metric_daily | vo2_max | mL/kg/min | ml/(kg·min) | the value |
| weight | body_measurement | weight_body_mass | kg | kg, lb, st | last of day |
| body_fat | body_measurement | body_fat_percentage | percent | %, fraction 0–1 | last of day |
| waist | body_measurement | waist_circumference | cm | cm, in, m | last of day |
| blood_pressure | blood_pressure_reading | blood_pressure | mmHg | mmHg | mean of day's readings |
| sleep | sleep_night | sleep_analysis | hours | hr, min | per night |
| workout | workout | workouts[] | see table | see conversions | per day: count, duration, distance, energy |

### Units and conversions

| From | To | Factor |
|---|---|---|
| mi | km | × 1.609344 |
| kJ | kcal | × 0.239006 |
| lb | kg | × 0.45359237 |
| st | kg | × 6.35029318 |
| in | cm | × 2.54 |
| m | cm | × 100 |
| fraction (body fat 0–1) | percent | × 100 |
| min | hours | ÷ 60 |

Units are read from the payload's `units` field, never assumed. An unknown unit rejects the row with reason `unit_unknown`.

## 4. Views in schema `api` (everything the MCP role can read)

| View | Contents | Derivation |
|---|---|---|
| `v_daily_summary` | one row per local date: steps, active_kcal, basal_kcal, **total_kcal**, hr_min, hr_avg, hr_max, resting_hr, sleep_total_h, workouts_count, workouts_minutes, weight_kg, body_fat_pct, waist_cm, vo2_max | joins of hourly and daily rollups; total_kcal = active + basal |
| `v_workouts` | workout rows without ingest columns | direct |
| `v_sleep` | sleep_night without ingest columns | direct |
| `v_body` | body_measurement | direct |
| `v_blood_pressure` | readings plus a classification column computed by fixed thresholds | derived; thresholds documented, not medical advice |
| `v_metric_series` | uniform (metric, date, value, min, max) series for trend queries | union of rollups |
| `v_sync_status` | per stream: first_sample_at, last_sample_at, last_ingested_at, hours_stale | max of timestamps, joined to `ingest_batch` |

### Daily derivations

- **Local date** of an hourly bucket = (bucket_start + tz_offset) as a date. A day can therefore have 23 or 25 hourly buckets across daylight-saving changes (not applicable to Asia/Kolkata, but correct when travelling).
- **Daily average heart rate** is the mean of the hourly averages, which is exact only when each hour has the same number of readings. It is labelled "approximate" in tool output. Resting heart rate comes from its own metric, not from this.
- **Total energy** is only computed for days where both active and resting have hourly coverage ≥ 20 hours; otherwise `total_kcal` is null and a `coverage_hours` field is returned, so Claude never reports a partial day as complete.
- **Today** is always partial; views return `is_partial = true` for the current local date.

## 5. Roles and privileges

| Role | Can | Cannot |
|---|---|---|
| `postgres` / migration owner | create objects, run migrations | – (used only from the CLI, never by the services) |
| `ingest_writer` | INSERT and UPDATE on `health.*` ingest and sample tables; SELECT on those it must read for upserts | DELETE, anything on `api`, anything outside `health`, DDL |
| `purge_job` | DELETE on `raw_payload` and `mcp_audit` expired rows | everything else |
| `mcp_reader` | SELECT on `api.*` views; INSERT on `mcp_audit` | any SELECT on `health.*`, any write elsewhere |
| `anon`, `authenticated` | nothing | everything; `health` and `api` are not in the exposed schemas |

## 6. Row-level security

RLS is **enabled and forced** on every table in `health`, including for the table owner, as defence in depth in addition to privileges. Policies:

| Table group | Policy |
|---|---|
| sample tables, `ingest_batch`, `raw_payload` | one policy for `ingest_writer` allowing INSERT and UPDATE; no policy for any other role, so all others see zero rows |
| `mcp_audit` | INSERT policy for `mcp_reader`; SELECT only for the owner |
| views | created with `security_invoker` so they run with the caller's privileges rather than the view owner's; the underlying read for `mcp_reader` is granted through a dedicated policy on the base tables limited to SELECT |

Because this is a single-user dataset there is no `user_id` column; RLS here enforces **which role** can do what, not which user. Adding a second user later would require a user key on every table, which is deliberately out of scope (Q15).

## 7. Sizing

| Item | Rows per year | Approx. size per year (data + indexes) |
|---|---|---|
| metric_hourly (4 metrics × 8,760 h) | ≈ 35,000 | ≈ 5 MB |
| metric_daily | ≈ 730 | < 0.2 MB |
| body_measurement, blood_pressure | ≈ 400 | < 0.1 MB |
| sleep_night | ≈ 365 | < 0.2 MB |
| workout (assume 300) | ≈ 300 | < 0.2 MB |
| ingest_batch | ≈ 3,000 | ≈ 1 MB |
| mcp_audit (90-day rolling) | steady state | < 1 MB |
| raw_payload (14-day rolling) | steady state | ≈ 5–10 MB constant, not cumulative |

Growth is under about 7 MB per year; ten years plus the constant raw buffer is well under 100 MB against the 500 MB free cap. Per-minute heart rate (about 500k rows a year, about 50 MB) is the only realistic way to exhaust it, which is why it is excluded (Q6).

## 8. Natural keys, summarised

| Table | Key | Re-ingest behaviour |
|---|---|---|
| metric_hourly | (metric, bucket_start) | overwrite values |
| metric_daily | (metric, local_date) | overwrite |
| body_measurement | (kind, measured_at) | overwrite |
| blood_pressure_reading | (measured_at) | overwrite |
| sleep_night | (night_date) | overwrite |
| workout | (workout_id) | overwrite |
| ingest_batch | id (payload_sha256 unique) | identical payload short-circuits |

Known limit: if a sample is **deleted** in the Health app, a window that now contains no data for that bucket sends nothing, so the old row stays. This is accepted for v1 and documented; a periodic reconciliation could be added later ([05](05-ingestion-design.md#known-limitations)).
