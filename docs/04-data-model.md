# 04 · Data model

Status: proposed · Specified as tables, keys and rules rather than SQL, to be translated into migrations in Phase 1 ([09](09-implementation-plan.md)). Row identity comes from HealthKit sample UUIDs where they exist, because the sender is the project's own app ([11](11-ios-app-design.md)).

## 1. Principles

1. **Two schemas.** `health` holds tables and is never exposed through Supabase's Data API. `api` holds read-only views and is the only thing the MCP role can see.
2. **Stable keys for idempotency.** Sample tables are keyed by the HealthKit UUID; hourly statistics are keyed by (metric, bucket start). Re-ingesting the same data overwrites the same row.
3. **Canonical units, fixed by the contract** ([05 §2](05-ingestion-design.md#2-payload-format-kayav1)); the app converts on the device, so the database never converts.
4. **Time is an instant plus an offset.** Each row stores a UTC timestamp and the UTC offset in minutes in effect when it was recorded; the local day is derived and stored. The day therefore follows the Watch and iPhone time zone, including when travelling.
5. **No free text from the source.** Names, sources, device labels and metadata are never received, so they cannot be stored ([07](07-security-and-privacy.md#6-prompt-injection)). Workout types are mapped to an enum.
6. **Soft deletes.** Rows are marked `is_deleted` rather than removed, so the writer role needs no `DELETE` privilege. Views exclude deleted rows.
7. **Derived values are derived.** Total energy, nights of sleep and daily rollups are views, never ingested.

## 2. Tables in schema `health`

### 2.1 `ingest_batch` (one row per received request)

| Column | Type | Notes |
|---|---|---|
| id | uuid, PK | generated |
| client_batch_id | uuid, unique | from the app; an exact replay short-circuits |
| received_at | timestamptz | server time |
| stream | enum | `hourly`, `workouts`, `sleep`, `quantity`, `blood_pressure` |
| installation_id | uuid | informational |
| app_version | text (length-limited) | informational |
| status | enum `ok`, `partial`, `failed` | |
| n_received, n_upserted, n_deleted, n_rejected | int | |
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
| tz_offset_min | smallint | offset in effect at that time |
| local_date | date | generated column: bucket_start plus offset (never written; [ADR-013](10-decision-log.md#adr-013--database-implementation-choices-that-refine-doc-04)) |
| qty | numeric, null | cumulative metrics: steps (count), energy (kcal) |
| min_val, avg_val, max_val | numeric, null | `heart_rate` (bpm) |
| is_deleted | boolean | set by window-replace or deletion |
| ingest_batch_id, updated_at | | last writer |
| **Primary key** | (metric, bucket_start) | |
| Checks | qty ≥ 0; min ≤ avg ≤ max; bounds in [05](05-ingestion-design.md#4-validation) | |

HealthKit statistics queries already merge iPhone and Watch contributions the way the Health app does; spike S5 confirms the totals match.

### 2.4 `quantity_sample` (resting heart rate, VO2 max, weight, body fat, waist)

| Column | Type | Notes |
|---|---|---|
| uuid | uuid, PK | HealthKit sample UUID |
| metric | enum | `resting_heart_rate` (bpm), `vo2_max` (mL/kg·min), `weight` (kg), `body_fat` (percent 0–100), `waist` (cm) |
| measured_at | timestamptz | |
| tz_offset_min, local_date | | |
| value | numeric | |
| is_deleted | boolean | |
| ingest_batch_id, updated_at | | |
| Index | (metric, measured_at) | |

### 2.5 `blood_pressure_reading`

| Column | Type | Notes |
|---|---|---|
| uuid | uuid, PK | UUID of the HealthKit blood-pressure correlation |
| measured_at | timestamptz | |
| tz_offset_min, local_date | | |
| systolic, diastolic | smallint | mmHg |
| is_deleted | boolean | |
| ingest_batch_id, updated_at | | |
| Checks | 50 ≤ systolic ≤ 260; 30 ≤ diastolic ≤ 160; diastolic < systolic | |

### 2.6 `sleep_segment`

| Column | Type | Notes |
|---|---|---|
| uuid | uuid, PK | HealthKit sample UUID |
| start_at, end_at | timestamptz | |
| tz_offset_min | smallint | offset at `end_at` |
| stage | enum | `in_bed`, `asleep_unspecified`, `awake`, `core`, `deep`, `rem` |
| is_deleted | boolean | |
| ingest_batch_id, updated_at | | |
| Index | (end_at) | |

A "night" is a view over segments (§4): segments are grouped into **sessions**, a session breaks where the gap between consecutive segments is at least 3 hours, and a session belongs to the **local date of its last `end_at`** (the morning it ends).

### 2.7 `workout`

| Column | Type | Notes |
|---|---|---|
| uuid | uuid, PK | HKWorkout UUID, stable across reads |
| type | enum | allowlist mapped from the activity-type number (`running`, `walking`, `cycling`, `swimming`, `hiit`, `strength`, `yoga`, `hiking`, `other`, …); unknown numbers map to `other` |
| start_at, end_at | timestamptz | |
| tz_offset_min, local_date | | local_date from start_at |
| duration_s | int | |
| distance_km | numeric, null | from metres |
| active_kcal, total_kcal | numeric, null | |
| avg_hr, max_hr, min_hr | smallint, null | bpm |
| intensity_met | numeric, null | |
| is_indoor | boolean, null | |
| is_deleted | boolean | |
| ingest_batch_id, updated_at | | |

No route, no per-sample heart rate, no name, no source, no metadata.

### 2.8 `mcp_audit`

| Column | Type | Notes |
|---|---|---|
| id, called_at | | |
| tool | text | |
| arguments | jsonb | validated arguments only |
| rows_returned, duration_ms | int | |
| status | enum | `ok`, `rejected`, `error` |

Retained 90 days.

## 3. Metric catalog (the one place new metrics are added)

| Canonical metric | Table | HealthKit type | Unit | Daily rollup |
|---|---|---|---|---|
| steps | metric_hourly | stepCount | count | sum |
| active_energy | metric_hourly | activeEnergyBurned | kcal | sum |
| basal_energy | metric_hourly | basalEnergyBurned | kcal | sum |
| heart_rate | metric_hourly | heartRate | bpm | min of mins, max of maxes, mean of hourly averages |
| resting_heart_rate | quantity_sample | restingHeartRate | bpm | the day's value |
| vo2_max | quantity_sample | vo2Max | mL/kg·min | last of day |
| weight | quantity_sample | bodyMass | kg | last of day |
| body_fat | quantity_sample | bodyFatPercentage | percent | last of day |
| waist | quantity_sample | waistCircumference | cm | last of day |
| blood_pressure | blood_pressure_reading | blood-pressure correlation | mmHg | mean of the day's readings |
| sleep | sleep_segment | sleepAnalysis | stage durations | per night (view) |
| workout | workout | workout type | see table | per day: count, duration, distance, energy |

## 4. Views in schema `api` (everything the MCP role can read)

All views exclude rows with `is_deleted = true`.

| View | Contents | Derivation |
|---|---|---|
| `v_daily_summary` | one row per local date: steps, active_kcal, basal_kcal, **total_kcal**, hr_min, hr_avg, hr_max, resting_hr, sleep_total_h, workouts_count, workouts_minutes, weight_kg, body_fat_pct, waist_cm, vo2_max | rollups of hourly and sample tables; total_kcal = active + basal |
| `v_workouts` | workout rows without ingest columns | direct |
| `v_sleep` | one row per night: sleep_start, sleep_end, total_h (core + deep + rem + asleep_unspecified), core_h, deep_h, rem_h, awake_h, in_bed_h | sessions over `sleep_segment` as defined in §2.6 |
| `v_body` | weight, body fat, waist, VO2 max, resting heart rate samples | from `quantity_sample` |
| `v_blood_pressure` | readings plus a classification column computed by fixed thresholds | derived; thresholds documented, not medical advice |
| `v_metric_series` | uniform (metric, date, value, min, max) series for trend queries | union of rollups |
| `v_sync_status` | per stream: first_sample_at, last_sample_at, last_ingested_at, hours_stale | max of timestamps, joined to `ingest_batch` |

### Daily derivations

- **Local date** of an hourly bucket = bucket start plus its recorded offset, as a date. A day can have 23 or 25 buckets across daylight-saving changes (not applicable to Asia/Kolkata, but correct when travelling).
- **Daily average heart rate** is the mean of hourly averages: exact only if every hour had equal reading counts, so it is labelled approximate. Resting heart rate comes from its own metric.
- **Total energy** is only computed for days where both active and resting energy have hourly coverage of at least 20 hours; otherwise `total_kcal` is null and `coverage_hours` is returned.
- **Today** is always partial; views return `is_partial = true` for the current local date.
- **Sleep night** follows §2.6. A daytime nap is its own session and is included in the total of the date on which it ends.

## 5. Roles and privileges

| Role | Can | Cannot |
|---|---|---|
| `postgres` / migration owner | create objects, run migrations | – (used only from the CLI, never by the services) |
| `ingest_writer` | INSERT and UPDATE on `health` tables; SELECT where needed for upserts | DELETE, anything on `api`, DDL |
| `purge_job` | DELETE expired rows from `raw_payload` and `mcp_audit` | everything else |
| `mcp_reader` | SELECT on `api` views; append audit rows by calling `api.log_call(...)` | naming any `health` object (no schema USAGE), any other write ([ADR-013](10-decision-log.md#adr-013--database-implementation-choices-that-refine-doc-04)) |
| `anon`, `authenticated` | nothing | everything; `health` and `api` are not in the exposed schemas |

## 6. Row-level security

RLS is **enabled and forced** on every table in `health`, including for the table owner, as defence in depth in addition to privileges.

| Table group | Policy |
|---|---|
| sample tables, `ingest_batch`, `raw_payload` | SELECT, INSERT and UPDATE policies for `ingest_writer` (INSERT only on `raw_payload`); no policy for any other role, so all others see zero rows |
| `mcp_audit` | written by `api.log_call` (runs as the owner); SELECT only for the owner; `purge_job` may delete rows past retention |
| views | created with `security_invoker`; the read for `mcp_reader` is granted through a dedicated SELECT policy on the base tables, which `mcp_reader` can reach only through the views |

This is a single-user dataset, so there is no `user_id` column; RLS enforces **which role** can do what, not which user. A second user would need a user key on every table and is out of scope (Q15).

## 7. Sizing

| Item | Rows per year | Approx. size per year (data + indexes) |
|---|---|---|
| metric_hourly (4 metrics × 8,760 h) | ≈ 35,000 | ≈ 5 MB |
| quantity_sample (resting HR daily, plus sparse others) | ≈ 800 | < 0.3 MB |
| blood_pressure_reading | ≈ 100 | < 0.1 MB |
| sleep_segment (about 20 segments a night) | ≈ 7,300 | ≈ 1.5 MB |
| workout (assume 300) | ≈ 300 | < 0.2 MB |
| ingest_batch (hourly syncs, several streams) | ≈ 10,000 | ≈ 3 MB |
| mcp_audit (90-day rolling) | steady state | < 1 MB |
| raw_payload (14-day rolling) | steady state | ≈ 5–10 MB constant, not cumulative |

Growth is roughly 10 MB a year; ten years plus the raw buffer is well under 150 MB against the 500 MB free cap. Per-minute heart rate (about 50 MB a year) is the only realistic way to exhaust it, which is why it is excluded (Q6). If `ingest_batch` growth matters, rows older than a year can be summarised.

## 8. Keys, summarised

| Table | Key | Re-ingest behaviour |
|---|---|---|
| metric_hourly | (metric, bucket_start) | overwrite values; missing buckets inside a re-sent window become deleted |
| quantity_sample | uuid | overwrite |
| blood_pressure_reading | uuid | overwrite |
| sleep_segment | uuid | overwrite |
| workout | uuid | overwrite |
| ingest_batch | id (client_batch_id unique) | exact replay short-circuits |
