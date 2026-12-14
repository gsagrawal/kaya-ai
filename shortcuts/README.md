# Kaya via iOS Shortcuts — an ad-hoc solution

> **This is an ad-hoc, secondary path.** The real client is the native app in [`../ios/`](../ios/),
> which reads HealthKit with anchored queries and background delivery. This folder is a stop-gap for
> when you **cannot (or don't want to) install that app**: no paid Apple developer account, no
> Developer Mode, no Xcode. A Shortcut you build by hand on the phone reads Health samples and POSTs
> them to the same ingest endpoint (`POST /v1/batches`, payload `kaya.v1`, see
> [`docs/05-ingestion-design.md`](../docs/05-ingestion-design.md) §2).

## What it can and cannot do

| | Shortcuts (this folder) | Native app (`ios/`) |
|---|---|---|
| Apple developer account / Developer Mode | not needed | free account + Developer Mode (or $99 program) |
| Streams | `quantity` (weight, body fat, waist, resting HR, VO2 max) and `blood_pressure` | all five |
| Hourly steps/energy/HR, sleep, workouts | **not supported** (no practical hour-bucketing or sample UUIDs in Shortcuts) | yes |
| Runs unattended in the background | **no** — you run it by hand, or an automation that may prompt (see docs/08 R8) | yes (background delivery) |
| Deletions | not sent | sent |
| Re-running | safe: items are idempotent (see below) | safe |

If you want steps/sleep/workouts, use the native app.

## How duplicates are avoided

Shortcuts does not expose the HealthKit sample UUID, but ingest needs one per item. The Shortcut
derives it: `MD5("<metric>|<start as ISO 8601>")` → 32 hex chars → formatted `8-4-4-4-12`, lowercase.
The same sample always gets the same UUID, so running the Shortcut every day over a trailing window
upserts instead of duplicating. Ingest accepts any canonical lowercase UUID, so no server change is
needed. [`simulate.py`](simulate.py) implements the identical derivation so you can check it.

## Files

- [`BUILD.md`](BUILD.md) — step-by-step: build the Shortcut on the phone.
- [`payloads/`](payloads/) — the exact JSON bodies the Shortcut must produce (for reference).
- [`simulate.py`](simulate.py) — posts a payload built the way the Shortcut builds it, to a running
  stack, so you can verify the server side **before** touching the phone.

## Verify the server side first

```bash
scripts/dev-up.sh                      # local stack (see docs/13-personal-setup.md); prints the ingest URL and token
INGEST_URL=http://localhost:8001 INGEST_TOKEN=... python3 shortcuts/simulate.py
```

Expected: `200` and `{"accepted":…}` for both streams; running it twice changes nothing.

## Caveats

- The phone must reach the ingest URL (HTTPS tunnel or hosted deploy; see `docs/13-personal-setup.md`).
- The bearer token lives inside the Shortcut. Anyone who can open the Shortcut can read it; use a
  dedicated ingest token and rotate it with `scripts/new-token.sh` if you share the Shortcut.
- Shortcuts action names and Health options change between iOS versions. BUILD.md was written without
  access to a device, so treat its action names as a guide and adjust to what your iOS shows.
