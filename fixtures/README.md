# Fixtures

Synthetic `kaya.v1` payloads, one per stream (docs/05-ingestion-design.md section 2). **Every value,
UUID and timestamp here is invented**; none of it is, or was derived from, anyone's real health data.

They are shared by the ingest tests (`tests/ingest`) and, later, the iOS app's encoder tests, so a
change to the contract has to change these files first.

| File | Stream | Notes |
|---|---|---|
| `kaya.v1/hourly.json` | `hourly` | three hours, all four metrics, with the `window` the app must send |
| `kaya.v1/workouts.json` | `workouts` | a run, an indoor strength session, and an unknown activity type (stored as `other`) |
| `kaya.v1/sleep.json` | `sleep` | four stage segments of one night |
| `kaya.v1/quantity.json` | `quantity` | one sample of each metric |
| `kaya.v1/blood_pressure.json` | `blood_pressure` | two readings |

All use the offset `+05:30` and dates in March 2025, matching `supabase/seed/seed.sql`.
