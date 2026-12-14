# 05 · Ingestion design

Status: proposed · The sender is the project's own iOS app ([11](11-ios-app-design.md)), so the payload format below is defined by this project and versioned (`kaya.v1`). The server is a FastAPI service on Vercel ([ADR-005](10-decision-log.md#adr-005--mcp-and-ingest-hosting)).

## 1. Endpoint contract

| Item | Specification |
|---|---|
| URL | `POST https://<ingest-host>/v1/batches`. Served by the `kaya-ingest` Vercel project |
| Auth | `Authorization: Bearer <INGEST_TOKEN>`, enforced by the service itself on every request (a FastAPI dependency); there is no platform-level auth in front of it |
| Content type | `application/json`; anything else → 415 |
| Body limit | Reject above 1 MB → 413 (also below the platform's own request-size limit; tuned after spike S2). The app sends at most 2,000 items per request |
| Methods | POST only; `GET /health` returns `{"ok":true}` with no data and no auth (reveals nothing) |
| Schema version | The body carries `"schema":"kaya.v1"`; unknown versions → 400 so an old server never misreads a new app |

### Responses

| Code | Meaning | Body |
|---|---|---|
| 200 | Committed. Includes partial acceptance | `{"client_batch_id","received":N,"upserted":N,"deleted":N,"rejected":N,"reject_reasons":{"code":count}}` |
| 400 | Not parseable as the expected structure, or unknown schema | `{"error":"bad_request"}` |
| 401 | Missing or wrong token (constant-time compare; no hint which) | `{"error":"unauthorized"}` |
| 413 / 415 | Too large / wrong type | |
| 429 | Rate limit exceeded | `Retry-After` header |
| 5xx | Database or internal failure; the batch was rolled back, except that the connection can drop just after the commit, so treat the outcome as unknown and resend (writes are keyed, so a resend is harmless; the same `client_batch_id` returns the saved result) | `{"error":"retry"}` |

Rule: **a 2xx is sent only after the transaction commits.** The app advances its anchor only on a 2xx ([11 §5.2](11-ios-app-design.md#52-algorithm-for-one-stream)), so a lost response means a harmless resend. Row-level rejects are reported inside a 200, because retrying a row that can never be valid would loop.

## 2. Payload format `kaya.v1`

### Envelope

| Field | Type | Notes |
|---|---|---|
| schema | string | `"kaya.v1"` |
| client_batch_id | UUID | generated per request by the app; recorded for traceability and exact-replay short-circuit |
| installation_id | UUID | random, created at first launch; informational |
| app_version | string | informational, length-limited |
| sent_at | ISO 8601 with offset | informational |
| stream | enum | `hourly`, `workouts`, `sleep`, `quantity`, `blood_pressure` |
| window | object `{from, to}` | **required for `hourly`**, absent otherwise; ISO 8601 with offset |
| items | array | at most 2,000 |

### Items by stream

Units are fixed by the contract; the app converts on the device.

| Stream | Item fields | Units and rules |
|---|---|---|
| `hourly` | `metric` (`steps`, `active_energy`, `basal_energy`, `heart_rate`), `start` (bucket start, offset included), then `qty` for the first three, or `min`, `avg`, `max` for heart rate | count, kcal, bpm. `start` must lie on an hour boundary in its own offset and inside `window` |
| `workouts` | `uuid`, `activity_type` (integer), `start`, `end`, `duration_s`, optional `distance_m`, `active_kcal`, `total_kcal`, `avg_hr`, `min_hr`, `max_hr`, `met`, `is_indoor` | seconds, metres, kcal, bpm. `activity_type` is mapped to an allowlisted enum on the server; unknown numbers map to `other` |
| `sleep` | `uuid`, `start`, `end`, `stage` (`in_bed`, `asleep_unspecified`, `awake`, `core`, `deep`, `rem`) | stage is a fixed enum chosen by the app from HealthKit's category value |
| `quantity` | `uuid`, `metric` (`resting_heart_rate`, `vo2_max`, `weight`, `body_fat`, `waist`), `start`, `value` | bpm, mL/kg·min, kg, percent 0–100, cm |
| `blood_pressure` | `uuid`, `start`, `systolic`, `diastolic` | mmHg |
| any stream except `hourly` | `{"uuid":…, "deleted":true}` | marks the row with that UUID deleted |

Nothing in the payload is free text. Names, source or device labels, and metadata are never sent. Items are rejected if they contain unexpected string fields.

## 3. Processing pipeline

1. **Authenticate** against `INGEST_TOKEN` or `INGEST_TOKEN_NEXT` (constant-time).
2. **Rate-limit** (§6) and **size-check**.
3. **Parse** and validate the envelope and schema version.
4. **Short-circuit** if `client_batch_id` was already committed: return the stored result without reprocessing (optimisation only).
5. **Validate** every item ([§4](#4-validation)); drop and count invalid items.
6. **Transaction:** insert `ingest_batch`, store `raw_payload`, upsert rows by key (or mark deleted), apply window-replace for `hourly`, update batch counts.
7. **Respond.**

## 4. Validation

| Check | Rule | Reject code |
|---|---|---|
| Timestamp parse | ISO 8601 with an offset | `bad_date` |
| Timestamp plausibility | after 2015-01-01 and not more than 1 day in the future | `date_out_of_range` |
| Numeric | finite, not NaN | `bad_number` |
| Bounds (contract units) | see below | `out_of_range` |
| Unexpected fields | any field not in the contract | `unexpected_field` |
| UUID | well-formed | `bad_uuid` |
| Row shape | required fields present, `start` ≤ `end` | `missing_field` |
| Enum | value outside the fixed set (metric, stage) | `bad_enum` |

Plausibility bounds, deliberately wide so real data is never rejected:

| Metric | Bound |
|---|---|
| steps per hour | 0 – 20,000 |
| active or basal energy per hour | 0 – 2,000 kcal |
| heart rate | 20 – 260 bpm; min ≤ avg ≤ max |
| resting heart rate | 25 – 150 bpm |
| VO2 max | 10 – 90 mL/kg·min |
| weight | 20 – 400 kg |
| body fat | 2 – 70 percent |
| waist | 30 – 250 cm |
| blood pressure | systolic 50 – 260, diastolic 30 – 160, diastolic < systolic mmHg |
| sleep segment | 1 s – 16 h |
| workout | duration 1 s – 24 h; distance 0 – 500 km; energy 0 – 10,000 kcal; HR 20 – 260 bpm; MET 0 – 100 |

## 5. Idempotency

**Guarantee:** processing the same logical data any number of times, in any order, in overlapping windows, yields the same table contents as processing the latest version once.

| Mechanism | How it provides the guarantee |
|---|---|
| Sample UUIDs as keys | Workouts, sleep segments, quantity samples and blood-pressure readings are keyed by their HealthKit UUID, which is stable and unique, so identity never depends on time or order |
| Hourly keys | Statistics buckets are keyed by (metric, bucket start) |
| Upsert, last write wins | `INSERT … ON CONFLICT (key) DO UPDATE` overwrites values and `updated_at` |
| Deletion by UUID | A `deleted` item sets `is_deleted` on that row (a soft delete: the writer role has no `DELETE`); a later upsert of the same UUID clears it |
| Window replace for `hourly` | Within the declared `window`, any existing hourly row that is **not** in the payload is marked deleted. This propagates deletions and corrections inside the window. A window is committed atomically in one transaction |
| Whole-request transaction | All rows of a request commit together or not at all |
| Acknowledged anchors | The app advances its anchor only after a 2xx, so the worst case is a resend |
| Rolling windows | The app re-reads the trailing 3 days of hourly data on every sync, repairing late-arriving Watch data |

Test plan (automated, synthetic fixtures): send the same fixture 3 times; send overlapping windows in both orders; send a corrected value for an existing hour; remove an hour from a re-sent window (it becomes deleted); send a `deleted` item then re-add it; send a batch with one invalid item (valid items committed, invalid counted); kill the service mid-transaction (nothing committed).

### Known limitations

1. **Hourly deletions outside the re-read window** are not noticed until a window covering them is re-sent (the 90-day backfill button does that).
2. **Averages of averages**: daily heart-rate average is the mean of hourly averages and is labelled approximate.
3. **Window-replace needs complete windows.** The app must send the whole window in one request for `hourly`. A trailing 3-day window is about 72 buckets per metric, far below the 2,000-item cap; a 90-day backfill is sent as 7-day windows. The server refuses windows over 31 days and skips window-replace for a batch that has rejected items ([ADR-014](10-decision-log.md#adr-014--ingest-implementation-choices-that-refine-doc-05)).

## 6. Abuse and failure controls

| Control | Value |
|---|---|
| Rate limit | 120 requests per hour per token; 429 above that (a 90-day backfill is about 13 windows, each carrying all four metrics, plus other streams) |
| Max items per request | 2,000 (reject larger with 413) |
| Token strength | 256-bit random, rejected if shorter at startup |
| Logging | Counts and reason codes only; payload bodies are not logged except in the 14-day `raw_payload` |
| Keep-alive | Regular sync traffic keeps the free Supabase project active; a scheduled no-op query covers quiet periods |

## 7. Backfill (last 90 days)

The app performs it; there is no export file and no separate tool.

**Prerequisite:** during the permission prompt choose **All Recorded Data and Future Data**. If the app's status screen shows its earliest visible sample is only about 30 days old, re-grant in Settings → Health → Data Access & Devices.

**Procedure:**

1. Settings → "Backfill 90 days".
2. For `hourly`, the app reads 90 days in 7-day windows, oldest first, one request per window carrying all four hourly metrics.
3. For anchored streams (workouts, sleep, quantity, blood pressure), the first run uses a predicate limited to the last 90 days (no anchor yet), reads in chunks of 2,000 items, and stores the resulting anchor; later runs continue from that anchor.
4. Each request is independent and idempotent; a failed one is retried alone.
5. **Verification:** compare totals (steps, active energy) for 5 random days with the Health app, compare workout counts, and confirm `v_sync_status` shows `first_sample_at` about 90 days back.
6. Re-running backfill changes nothing.
