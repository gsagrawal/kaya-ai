# 01 · Requirements

Status: draft for review · Owner: repository owner (single user) · Last updated: 2026-12-07

## 1. Purpose

Give one person's Claude conversations (claude.ai web and the Claude mobile app) accurate, current access to that person's Apple Health and Apple Watch data, stored in a database the person controls, at close to zero running cost, without exposing the data to anyone else.

## 2. Scope

**In scope:** ingest of the data in §3, storage, a 90-day historical backfill, a read-only remote MCP server, authentication, row-level security, observability of sync health, and documentation.

**Out of scope (v1):** multi-user support, a UI or dashboard, write access from Claude, clinical interpretation, GPS routes, ECG, menstrual-cycle data, mental-health data (State of Mind), medications, nutrition, and any paid infrastructure.

## 3. Data inventory

"Stored grain" is the granularity kept in the database. The "How the app reads it" column names the HealthKit query used by the iOS app ([11 §4](11-ios-app-design.md#4-sync-streams)); the first real run is checked against the Health app in spike S5 ([08](08-feasibility-and-risks.md#spikes)).

| ID | Requested item | HealthKit type | How the app reads it | Stored grain | Notes |
|---|---|---|---|---|---|
| D1 | Active energy | `HKQuantityTypeIdentifierActiveEnergyBurned` | statistics query, hourly sum | hourly sum | Daily value = sum of hours |
| D2 | Resting energy | `HKQuantityTypeIdentifierBasalEnergyBurned` | statistics query, hourly sum | hourly sum | "Resting energy" in the request means basal (resting) *calories*, not resting heart rate |
| D3 | Total energy | derived | computed in the database | derived | Active + resting. Never ingested, always computed |
| D4 | Steps | `HKQuantityTypeIdentifierStepCount` | statistics query, hourly sum | hourly sum | |
| D5 | Heart rate (avg, peak) | `HKQuantityTypeIdentifierHeartRate` | statistics query, hourly min/avg/max | hourly min / avg / max | Daily peak = max of hourly max; daily average is an approximation (see [04](04-data-model.md#daily-derivations)) |
| D6 | Resting heart rate | `HKQuantityTypeIdentifierRestingHeartRate` | anchored query, samples | daily | Apple's own daily estimate |
| D7 | Workouts | `HKWorkout` | anchored query, workouts | one row per workout | Type, start, end, duration, distance, active and total energy, avg / max / min heart rate. No routes, no per-second HR |
| D8 | Sleep | `HKCategoryTypeIdentifierSleepAnalysis` | anchored query, stage segments | stage segments; one night per view row | Stage durations, sleep start/end, in-bed time. Nights are built from segments in the database |
| D9 | Body mass | `HKQuantityTypeIdentifierBodyMass` | anchored query, samples | per measurement | |
| D10 | Body fat | `HKQuantityTypeIdentifierBodyFatPercentage` | anchored query, samples | per measurement | Stored as percent (0–100) |
| D11 | Waist circumference | `HKQuantityTypeIdentifierWaistCircumference` | anchored query, samples | per measurement | Usually manual entry |
| D12 | Blood pressure | `HKCorrelationTypeIdentifierBloodPressure` | anchored query, correlation | per reading | Systolic and diastolic together |
| D13 | VO2 max | `HKQuantityTypeIdentifierVO2Max` | anchored query, samples | per measurement | Apple Watch estimate |

## 4. Functional requirements

| ID | Requirement | Priority |
|---|---|---|
| FR-1 | The system ingests D1–D13 automatically from the iPhone without manual action after setup | Must |
| FR-2 | Ingestion is **idempotent**: re-sending any payload, overlapping windows, and out-of-order delivery never create duplicate rows | Must |
| FR-3 | Later corrections to a bucket (late-arriving Watch data) overwrite the earlier value | Must |
| FR-4 | A **90-day backfill** can be run once and re-run safely | Must |
| FR-5 | Claude can retrieve daily summaries, workouts, sleep, body measurements, blood pressure, and a metric trend over a date range | Must |
| FR-6 | Claude can ask how fresh the data is (last sample and last sync per stream) | Must |
| FR-7 | The MCP server is **read-only**: no tool can modify data, and the database role it uses cannot | Must |
| FR-8 | Every MCP tool call and every ingest batch is logged | Should |
| FR-9 | Invalid or implausible values are rejected and counted, not silently stored | Should |
| FR-10 | Totals (total energy, daily rollups) are computed server-side so Claude does not do arithmetic on raw rows | Should |
| FR-11 | Raw payloads are kept briefly (14 days) for replay and debugging, then purged | Should |
| FR-12 | Metrics can be added later by extending a catalog, without changing the ingest endpoint | Could |

## 5. Non-functional requirements

| ID | Category | Requirement | Measure |
|---|---|---|---|
| NFR-1 | Cost | USD 0 recurring: free Apple account, free-tier hosting and database | USD 0 infra |
| NFR-2 | Security | No unauthenticated endpoint. Separate secrets for ingest and for reading | Pentest checklist in [07](07-security-and-privacy.md) |
| NFR-3 | Security | RLS enabled on every table; no table readable by `anon` or `authenticated` | Automated RLS test |
| NFR-4 | Privacy | No health data, secrets or real samples in the public repository | Secret scan in CI; synthetic fixtures only |
| NFR-5 | Injection safety | MCP responses contain no free-text fields that originate from HealthKit or other apps | Contract test: response schemas contain only numbers, dates and enums |
| NFR-6 | Freshness | While the iPhone is unlocked and online, data is at most about 2 hours behind | Observed in spike S4; background delivery is best-effort and depends on free signing (S1) |
| NFR-7 | Reliability | Ingest survives retries, duplicates and partial failures without data loss | Replay tests |
| NFR-8 | Performance | Any MCP tool answers in < 2 s typical, hard cap 10 s; responses ≤ about 8 KB by default | Load check on seeded data |
| NFR-9 | Capacity | ≥ 10 years of data fit in the 500 MB free database | Sizing in [04](04-data-model.md#7-sizing) |
| NFR-10 | Maintainability | One repository, one deploy command per component, migrations versioned | See [09](09-implementation-plan.md) |
| NFR-11 | Recoverability | The database is a derived cache; full history can be rebuilt from HealthKit via backfill | Documented runbook |
| NFR-12 | Mobile | The connector works from the Claude mobile app, not only desktop | Verified in spike S3 |

## 6. Constraints

1. The MCP server must be **remote HTTPS** (claude.ai connectors call servers from Anthropic's cloud, not from the device), so no stdio, no localhost.
2. Auth must be a bearer token or OAuth. Claude's connector dialog supports static request headers (documented as beta) and OAuth.
3. Claude gets read-only access.
4. Free tiers only. Supabase Free has a 500 MB database, 5 GB egress, and **pauses a project after a week of low activity**.
5. HealthKit data is only readable while the iPhone is unlocked, so delivery is bursty and delayed.
6. The repository is public.
7. Python services are hosted on **Vercel Hobby**, which is for personal, non-commercial use only and enforces monthly usage limits; the design must stay far below them and must not be repurposed commercially.

## 7. Assumptions

| ID | Assumption | If wrong |
|---|---|---|
| A1 | One iPhone is the sole writer to HealthKit that matters, with Apple Watch paired | Source de-duplication needs revisiting |
| A2 | Metric units are acceptable (Q4) | Change the conversion table |
| A3 | Hourly grain is sufficient (Q6) | Raise grain for HR only, or sample workouts more finely |
| A4 | HealthKit statistics queries merge overlapping sources (iPhone and Watch steps) as the Health app does | Double counting. Spike S5 checks this before relying on totals |
| A5 | claude.ai accepts a static `Authorization` header on your plan | Fall back to OAuth ([ADR-006](10-decision-log.md#adr-006--mcp-authentication)) |
| A6 | The person grants the app "All Recorded Data" access (needed for backfill beyond 30 days) | Backfill limited to the granted window |
| A7 | Vercel Hobby limits (invocations, function duration, request body size) comfortably exceed about 100 small requests a day | Move to Google Cloud Run's free tier (needs a billing account) |

## 8. Acceptance criteria (system level)

1. Seven consecutive days of unattended operation with no manual step, and every day has complete data for D1–D6.
2. Replaying the last 7 days of payloads three times changes no row counts and no values.
3. After backfill, 90 days of D1–D13 are present and spot-checked against the Health app for 5 random days.
4. From the Claude mobile app, "summarise my last 7 days" and "when did my data last sync?" return correct answers using only the connector.
5. With a wrong or missing token, ingest and MCP both return 401 and no data. With the `anon` key, no table is readable.
6. No MCP tool response contains a free-text field from the source data (contract test passes).
7. A secret scan over the full git history finds nothing.
| A8 | A free Apple account is enough, with a rebuild every 6 days ([ADR-011](10-decision-log.md#adr-011--signing-free-account-with-weekly-rebuild)) | Pay USD 99 per year |
| A9 | The Mac can build for iOS 27.2 (spike S0) | Upgrade macOS or Xcode |
