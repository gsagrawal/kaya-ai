# Build the Shortcut (on the iPhone, Shortcuts app)

Written without a device to check against: action names below may differ slightly on your iOS version.
You need the ingest URL and a bearer token (`scripts/new-token.sh`).

First time only: run the Shortcut once and tap **Allow** for every Health type it asks about.

## A. Weight / body fat / waist / resting HR / VO2 max  → stream `quantity`

Make one Shortcut per metric, or put a metric name at the top and reuse it. Example: **Kaya Weight**.

1. **Text** → `weight` → set variable `metric`. (Valid: `weight`, `body_fat`, `waist`, `resting_heart_rate`, `vo2_max`.)
2. **Find Health Samples**: Type = Weight, Start Date is in the last **7 days**, Sort by Start Date, Limit 50.
3. **Repeat with Each** item in Health Samples:
   1. **Format Date** (Start Date, Format = *ISO 8601*) → `start`. It must include the offset, e.g. `2026-12-14T07:30:00+05:30`.
   2. **Text**: `<metric>|<start>` → **Hash** (MD5) → `h`.
   3. **Replace Text** in `h`: find `^(.{8})(.{4})(.{4})(.{4})(.{12})$`, replace `$1-$2-$3-$4-$5`, *Regular Expression* on → **Change Case** to *lowercase* → `id`.
   4. **Dictionary**: `uuid` = `id`, `metric` = `metric`, `start` = `start`, `value` = the sample's **Value** (a *Number*; kilograms — if Health shows pounds, convert to kg; body fat as 0–100 not 0–1).
   5. **Add to Variable** `items`.
4. **Dictionary** `body`:
   - `schema` = `kaya.v1`
   - `client_batch_id` = a new UUID each run (build it the same way: Hash of the current date/time, formatted as above)
   - `installation_id` = any fixed UUID you choose (same every run)
   - `app_version` = `shortcut-1`
   - `sent_at` = Current Date, ISO 8601
   - `stream` = `quantity`
   - `items` = `items` (set the field type to **List**)
5. **Get Contents of URL**: `https://<ingest-host>/v1/batches`, Method **POST**, Headers `Authorization: Bearer <token>` and `Content-Type: application/json`, Request Body **JSON** = `body`.
6. **Show Result** (optional). A `200` can still report per-row rejects in the body; read it the first time.

## B. Blood pressure → stream `blood_pressure`

Same shape. Find Health Samples for *Blood Pressure* (Systolic and Diastolic are fields of the one sample).
Item = `uuid` (hash of `blood_pressure|<start>`), `start`, `systolic`, `diastolic` (mmHg numbers).
Set `stream` = `blood_pressure`.

## Running it

- Run manually from the Shortcuts app or a Home Screen icon. Each run re-sends the last 7 days; that is safe.
- An *Automation* (Time of Day) can start it, but iOS may ask for confirmation or skip Health access when locked.
  Expect to run it by hand sometimes.
- Compare against `payloads/*.json` and run `simulate.py` if the server rejects anything.
