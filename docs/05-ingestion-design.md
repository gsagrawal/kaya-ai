# 05 · Ingestion design

Status: proposed · Payload field names below come from Health Auto Export's published format; items marked ❓ are confirmed in spike S1/S2.

## 1. Endpoint contract

| Item | Specification |
|---|---|
| URL | `POST https://<ingest-host>/v1/hae` (versioned path so a future exporter can use `/v1/<other>`). Served by the `kaya-ingest` Vercel project |
| Auth | `Authorization: Bearer <INGEST_TOKEN>`, enforced by the service itself on every request (a FastAPI dependency); there is no platform-level auth in front of it |
| Content type | `application/json`; anything else → 415 |
| Body limit | Reject above 1 MB → 413 (also below the platform's own request-size limit; tuned after spike S2; HAE batching keeps bodies small) |
| Methods | POST only; `GET /ingest/health` returns `{"ok":true}` with no data and no auth (used by an uptime check, reveals nothing) |
| Request headers consumed | `automation-name`, `automation-id`, `automation-aggregation`, `automation-period`, `session-id` (length-limited, informational) |

### Responses

| Code | Meaning | Body |
|---|---|---|
| 200 | Committed. Includes partial acceptance | `{"batch_id","received":N,"upserted":N,"rejected":N,"reject_reasons":{"code":count}}` |
| 400 | Not parseable as the expected top-level structure | `{"error":"bad_request"}` |
| 401 | Missing or wrong token (constant-time compare; no hint which) | `{"error":"unauthorized"}` |
| 413 / 415 | Too large / wrong type | |
| 429 | Rate limit exceeded | `Retry-After` header |
| 5xx | Database or internal failure; nothing was committed | `{"error":"retry"}` |

Rule: **a 2xx is sent only after the transaction commits**; row-level rejects are reported in the 200 body rather than as an error, so a client with unknown retry behaviour does not loop on a payload that can never fully succeed.

## 2. Processing pipeline

1. **Authenticate** against `INGEST_TOKEN` or `INGEST_TOKEN_NEXT` (constant-time).
2. **Rate-limit** (see §6) and **size-check**.
3. **Parse** JSON; require `data` with at least one of `metrics` or `workouts`; ignore other arrays (`ecg`, `stateOfMind`, `symptoms`, …) and count them as `ignored_type`.
4. **Short-circuit** if the SHA-256 of the body already exists in `ingest_batch` (exact replay).
5. **Adapt** HAE v2 JSON to canonical rows ([§3](#3-adapter-hae-v2--canonical)).
6. **Validate** every row ([§4](#4-validation)); drop and count invalid rows.
7. **Transaction:** insert `ingest_batch`, store `raw_payload`, upsert rows table by table, update batch counts.
8. **Respond.**

## 3. Adapter: HAE v2 → canonical

| Source | Mapping |
|---|---|
| `data.metrics[].name` | looked up in the metric catalog ([04 §3](04-data-model.md#3-metric-catalog-the-one-place-new-metrics-are-added)); unknown names are ignored and counted as `metric_unknown` |
| `data.metrics[].units` | unit conversion table; unknown unit → reject rows with `unit_unknown` |
| data point `date` (`yyyy-MM-dd HH:mm:ss Z`) | parsed with its offset → UTC instant + `tz_offset_min` + `local_date` |
| data point `qty` | value for cumulative or single-value metrics |
| data point `Min`, `Avg`, `Max` (heart rate) | `min_val`, `avg_val`, `max_val` |
| `blood_pressure` `systolic`, `diastolic`, `date` | one reading per `date`; if `start` and `end` differ, `start` is used as `measured_at` |
| `sleep_analysis` (summarised) | one night per object: `sleepStart`, `sleepEnd`, `core`, `deep`, `rem`, `asleep`, `awake`, `inBed`, `totalSleep`; `night_date` = local date of `sleepEnd` |
| `sleep_analysis` (segments) | fold segments by local night using the same rule, then write |
| `data.workouts[]` v2 | `id` → `workout_id`; `name` → enum via allowlist (free text discarded); `start`, `end`, `duration`, `distance`, `activeEnergyBurned`, `totalEnergy`, `heartRate.{min,avg,max}`, `intensity`, `isIndoor` or `location` |
| `source`, `metadata`, `route`, `heartRateData`, `elevation*`, `temperature`, `humidity` | **dropped** (kept only inside the 14-day `raw_payload`) |
| Workouts v1 (legacy) | rejected with `workout_v1_unsupported`; the automation must be set to v2 |

Metric name mapping and the exact hourly grouping option are confirmed against a real capture in spike S1 before this table is frozen.

## 4. Validation

| Check | Rule | Reject code |
|---|---|---|
| Timestamp parse | valid with an offset | `bad_date` |
| Timestamp plausibility | after 2015-01-01 and not more than 1 day in the future | `date_out_of_range` |
| Numeric | finite, not NaN | `bad_number` |
| Bounds (canonical units) | see below | `out_of_range` |
| String fields kept | none are kept from the source except enumerated values | – |
| Unit | known and convertible | `unit_unknown` |
| Row shape | required fields present | `missing_field` |

Plausibility bounds (canonical units; deliberately wide so real data is never rejected):

| Metric | Bound |
|---|---|
| steps per hour | 0 – 20,000 |
| active or basal energy per hour | 0 – 2,000 kcal |
| heart rate | 20 – 260 bpm; min ≤ avg ≤ max |
| resting heart rate | 25 – 150 bpm |
| VO2 max | 10 – 90 mL/kg/min |
| weight | 20 – 400 kg |
| body fat | 2 – 70 percent |
| waist | 30 – 250 cm |
| blood pressure | systolic 50 – 260, diastolic 30 – 160, diastolic < systolic mmHg |
| sleep per night | each stage 0 – 16 h, total ≤ 20 h |
| workout duration | 1 s – 24 h; distance 0 – 500 km; energy 0 – 10,000 kcal; HR 20 – 260 |

## 5. Idempotency

**Guarantee:** processing the same logical data any number of times, in any order, in overlapping windows, yields the same table contents as processing the latest version once.

| Mechanism | How it provides the guarantee |
|---|---|
| Natural primary keys | Each row's identity is the thing it measures, for example (metric, hour), never an insert order or a request id |
| Upsert, last write wins | `INSERT … ON CONFLICT (key) DO UPDATE` overwrites values and `updated_at`; later data for the same hour (a Watch sync arriving late) replaces earlier data |
| Whole-request transaction | All rows of a request commit together or not at all, so a retry cannot leave half a batch |
| Batch hash short-circuit | An identical request body is recognised and answered from the stored result without reprocessing (optimisation only; correctness does not depend on it) |
| Rolling overlapping windows | Each automation re-sends the previous 1–7 days, so a skipped run is repaired by the next one |
| Idempotent backfill | The backfill tool replays the same payload format through the same endpoint |

Test plan (automated, synthetic fixtures): send the same fixture 3 times; send two overlapping windows in both orders; send a corrected value for an existing hour; send a batch with one invalid row (valid rows committed, invalid counted); kill the function mid-transaction (nothing committed).

### Known limitations

1. **Deletions are not propagated.** If you delete a sample in Health, an hour that becomes empty is never re-sent, so the old row remains. Impact: negligible for a personal dataset; optional later fix is a periodic full-window reconciliation that deletes rows in a re-sent range that are absent from the payload.
2. **No sample-level identity for quantity metrics** because HAE does not provide one; the hourly bucket is the identity.
3. **Workout id stability** across exports is undocumented (spike S1); the fallback key is a hash of (type, start, end).
4. **Averages of averages** for daily heart rate are approximate and labelled so.

## 6. Abuse and failure controls

| Control | Value |
|---|---|
| Rate limit | 120 requests per hour per token; return 429 above that (HAE batches may send several requests per run) |
| Max rows per request | 20,000 (reject larger with 413) |
| Token strength | 256-bit random, rejected if shorter at startup |
| Logging | Counts and reason codes only; payload bodies are never logged except in the 14-day `raw_payload` |
| Keep-alive | Hourly ingest keeps the free project active; a scheduled no-op query covers quiet periods |

## 7. Backfill (last 90 days)

**Goal:** populate D1–D13 for the previous 90 days once, safely re-runnable.

**Prerequisite:** HAE must have been granted "All Recorded Data" (iOS 27 offers a 30-day option). If only 30 days are granted, extend access in Settings → Health before exporting.

**Approach (to be confirmed in spike S5):**

1. In HAE, use **Manual Export** for each stream, JSON, **Summarize on** with the same grouping as the matching automation, date range = last 90 days, saved as files to the phone, then copied to a laptop folder that is git-ignored (`backfill-input/`).
2. A one-shot backfill tool reads each file, splits it into **7-day chunks** (so each request is small), and POSTs the chunks oldest to newest to the same ingest endpoint using the same token.
3. Chunks are independent; if one fails it is retried alone.
4. **Verification:** per metric, compare row counts and totals (steps, active energy) with HAE's own export summary; spot-check 5 random days against the Health app; confirm `v_sync_status` shows `first_sample_at` about 90 days ago.
5. Re-running the whole backfill changes nothing (idempotent).

If Manual Export cannot post to a REST endpoint directly for a custom range, the file route above is the primary path; if it cannot export 90 days of hourly data in one go, the tool accepts several files per stream.

## 8. Health Auto Export settings checklist

| Setting | Value | Why |
|---|---|---|
| Export format | JSON | structured |
| Workout format | Version 2 | has `id`, `duration`, heart-rate summary |
| Summarize Data | on for activity, daily and sleep; off for body and blood pressure | matches the table in [03 §5](03-architecture.md#5-health-auto-export-automation-set) |
| Time grouping | hours (activity), days (daily) | bounds row counts |
| Include route, heart-rate series | off | size and privacy |
| Batch requests | on | small bodies |
| Headers | `Authorization: Bearer <token>` | auth |
| Background App Refresh | on for HAE | required for scheduled runs |
| Low Power Mode | off during the day | iOS skips runs otherwise |
| Request timeout | 30 s | above the function's expected time, below HAE's wait |
