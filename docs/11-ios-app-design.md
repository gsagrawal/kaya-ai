# 11 · iOS app design

Status: proposed · Replaces the third-party exporter in earlier drafts: the phone side is now an app written for this project (decision recorded in [ADR-001](10-decision-log.md#adr-001--ingest-path-custom-ios-app)). Nothing here is built yet.

## 1. Goals and constraints

| Item | Specification |
|---|---|
| Purpose | Read the data in [01 §3](01-requirements.md#3-data-inventory) from HealthKit and send it, safely repeatable, to the ingest service ([05](05-ingestion-design.md)) |
| Users | One person, one iPhone, one Apple Watch whose data reaches HealthKit on the iPhone. No Watch app is needed |
| Distribution | Installed from Xcode on your Mac onto your own iPhone with a **free Apple account (Personal Team)**; no App Store, no TestFlight |
| Dependencies | **None third-party.** Apple frameworks only (HealthKit, BackgroundTasks, Security, Foundation, SwiftUI). Fewer dependencies means a smaller supply-chain surface and less to break on iOS updates |
| Read-only | The app requests read access only. It never writes to HealthKit |
| Network | HTTPS only, to one configurable URL, with a bearer token held in the Keychain |
| Telemetry | None. No analytics, no crash-reporting SDK, no third-party network calls |

### Constraints that shape the design

1. **HealthKit is unreadable while the iPhone is locked.** An Apple engineer's guidance on the developer forums is that the HealthKit store is locked as soon as the device begins to sleep, reads fail while locked, and writes are queued. A sync therefore only succeeds in the minutes after you unlock.
2. **Background delivery is a hint, not a schedule.** Apple documents that step-count observers fire at most once an hour even with `.immediate`, and callbacks can be skipped or delayed.
3. **Background delivery needs an entitlement.** From iOS 15, `enableBackgroundDelivery` fails unless the `com.apple.developer.healthkit.background-delivery` entitlement is present (the "Background Delivery" checkbox under the HealthKit capability). Whether a **free** Personal Team can obtain it is unverified and is the first gate ([08 · S1](08-feasibility-and-risks.md#spikes)).
4. **A free Apple account signs for 7 days.** The app stops launching after that until you rebuild and reinstall from Xcode. HealthKit data is unaffected, so nothing is lost; the next run catches up.
5. **iOS 27 sharing choice.** The permission sheet can grant "Past 30 Days and Future Data" or "All Recorded Data and Future Data"; the 90-day backfill needs the latter.

## 2. Technology choices

| Choice | Decision | Reason |
|---|---|---|
| Language and UI | Swift, SwiftUI, Swift concurrency | Current Apple stack; one small screen |
| Deployment target | iOS 27.2 (your device) and later; lower only if there is a reason | Avoids compatibility code |
| Storage on device | A small file in the app container for query anchors and sync state; Keychain for the token | No database needed |
| Networking | `URLSession`, JSON, TLS with the system trust store (App Transport Security on) | No dependencies |
| Project layout | Xcode project under `ios/`, signing identifiers kept in an ignored `.xcconfig` | Public repo hygiene ([07](07-security-and-privacy.md#5-public-repository-hygiene)) |

## 3. Permissions

The app asks to **read** exactly these types, with a usage description that states why. It requests no write access and no clinical records.

| Data | HealthKit type |
|---|---|
| Steps | `stepCount` |
| Active energy | `activeEnergyBurned` |
| Resting energy | `basalEnergyBurned` |
| Heart rate | `heartRate` |
| Resting heart rate | `restingHeartRate` |
| VO2 max | `vo2Max` |
| Body mass | `bodyMass` |
| Body fat | `bodyFatPercentage` |
| Waist | `waistCircumference` |
| Blood pressure | `bloodPressureSystolic`, `bloodPressureDiastolic` (read through the blood-pressure correlation) |
| Sleep | `sleepAnalysis` |
| Workouts | the workout type; routes are **not** requested |

HealthKit deliberately hides whether read access was denied (a denied type simply returns no data). The status screen therefore shows per-type sample counts and the date of the earliest sample the app can see, so you can tell "no data" from "not allowed", and can check that the "All Recorded Data" choice took effect.

## 4. Sync streams

Each stream reads from HealthKit and posts batches in the `kaya.v1` format defined in [05 §2](05-ingestion-design.md#2-payload-format-kayav1). Streams are independent; a failure in one does not block the others.

| Stream | HealthKit mechanism | What it reads | Window | Server table |
|---|---|---|---|---|
| `hourly` | `HKStatisticsCollectionQuery`, 1-hour buckets aligned to local midnight | steps, active energy, resting energy: cumulative sum. Heart rate: discrete min, average, max | trailing 3 days on every sync; 90 days on backfill | `metric_hourly` |
| `workouts` | `HKAnchoredObjectQuery` on workouts | per workout: UUID, activity type, start, end, duration, distance, active and total energy; heart-rate min, average and max from a statistics query scoped to that workout | since stored anchor | `workout` |
| `sleep` | `HKAnchoredObjectQuery` on sleep analysis | each stage segment with its UUID | since stored anchor | `sleep_segment` |
| `quantity` | one `HKAnchoredObjectQuery` per type | resting heart rate, VO2 max, body mass, body fat, waist, each sample with its UUID | since stored anchor | `quantity_sample` |
| `blood_pressure` | `HKAnchoredObjectQuery` on the blood-pressure correlation | systolic and diastolic with the correlation UUID | since stored anchor | `blood_pressure_reading` |

Notes:

- **History limit.** Anchored streams read only samples that start within the last 90 days, on the first read and on later ones (a rolling cutoff), so the "All Recorded Data" grant does not upload older history. A sample added later with a start date older than 90 days is not sent. The cutoff is applied to each sample's start date after the query, not as a query predicate (HealthKit would apply a predicate to deletions too). Deletions are never filtered, and a page that contains only skipped samples still advances the anchor.
- **No double counting.** Statistics queries ask HealthKit to merge iPhone and Watch contributions the way the Health app does. The result is checked against the Health app for several days in spike S5.
- **Deletions.** Anchored queries also return deleted objects. The app sends them as `deleted` items so the server marks those rows deleted. Hourly buckets use window-replace semantics ([05 §5](05-ingestion-design.md#5-idempotency)).
- **Units** are converted on the device with `HKUnit` to the units fixed in the contract (kcal, count, bpm, kg, percent, cm, mmHg, mL/kg·min, metres, seconds).
- **No free text.** Workout names, source names, device names and metadata are never read into the payload. Workout and sleep categories are sent as numbers or fixed enums.
- **Time.** Every timestamp is ISO 8601 with the UTC offset in effect at that time, so the server can compute the local day the way the Watch does.

## 5. Sync engine

### 5.1 Triggers

| Trigger | When it fires | Notes |
|---|---|---|
| App launch or foreground | You open the app, or Xcode relaunches it after a weekly rebuild | Always reliable. Runs every stream |
| Observer callback | `HKObserverQuery` for each type, if Background Delivery is available | Wakes the app after new data, subject to Apple's limits |
| Background app refresh | `BGAppRefreshTask`, requested for about 1 hour ahead | Opportunistic: the system decides when and whether |
| Protected data available | `UIApplication.protectedDataDidBecomeAvailableNotification` | Runs a pending sync as soon as the phone is unlocked |
| Manual | "Sync now" and "Backfill 90 days" buttons | For testing and recovery |

### 5.2 Algorithm for one stream

1. Load the stored anchor for the stream (none on first run).
2. Run the query for changes since the anchor, up to 2,000 items. For `hourly`, compute the window instead.
3. Encode a batch with a fresh `client_batch_id` and POST it with the bearer token.
4. **Only after the server returns 2xx**, store the new anchor.
5. Repeat until the query returns nothing new.

Because the anchor advances only after acknowledgement, a crash or a lost response leads to a resend, never a gap. The server is idempotent ([05 §5](05-ingestion-design.md#5-idempotency)), so the resend is harmless. There is no separate on-device queue to maintain.

### 5.3 Failure handling

| Condition | Behaviour |
|---|---|
| Device locked (`errorDatabaseInaccessible` or an empty protected read) | Not an error. Mark "waiting for unlock" and retry on the protected-data notification |
| No network or server 5xx | Keep the anchor, record the error on the status screen, retry on the next trigger with a growing delay |
| 401 | Stop and show "token rejected"; no retry loop |
| 413 or a validation 400 | Halve the batch size once and retry; if it persists, record the stream as failed and continue with the others |
| Anchor file missing or corrupt | Treat as a first run: re-read from the beginning in 7-day chunks. Safe because of idempotency |
| App missed several days (signing lapse, phone off) | The next run sends everything since the anchor; `hourly` re-reads the trailing 3 days, and the backfill button can re-read 90 days |

### 5.4 Background strategy under free signing

| Outcome of spike S1 | App behaviour | Expected freshness |
|---|---|---|
| **Background Delivery works on the Personal Team** | Observers with hourly frequency on every type, plus background refresh as a backstop, plus sync on unlock | Usually within an hour or two of unlocking the phone |
| **Not available** | No observer wake-ups. Sync on launch and foreground, `BGAppRefreshTask` when the system grants it, and on unlock if the app is running. Optionally an iOS Shortcuts personal automation that opens the app on a schedule (spike S8) | Whenever the app runs; may be many hours. Completeness is unaffected because anchors and trailing windows catch up |
| **Owner pays for the Developer Program** | As the first row, plus a one-year signing lifetime | As the first row |

## 6. On-device state and secrets

| Item | Where | Protection |
|---|---|---|
| Bearer token | Keychain, accessible after first unlock (so background runs can read it) | Device passcode; never logged; entered by you at runtime, never in the repo |
| Server URL | App settings | Not secret |
| Anchors, last-sync times, counters | A file in the app container | No health values stored; only anchors and counts |
| Logs | `os.Logger` with health values never interpolated | Counts and codes only |

## 7. Screens

One screen, no onboarding flow.

- **Status:** last successful sync per stream, items sent today, last error, earliest and latest sample seen per type, whether Background Delivery is enabled, and days until the signing profile expires (the app records its install date and shows a warning from day 5).
- **Settings:** server URL, token entry, "Sync now", "Backfill 90 days", "Reset anchors".

## 8. Build, signing and the weekly rebuild

| Topic | Plan |
|---|---|
| Account | Free Apple account as a Personal Team; automatic signing in Xcode. At most 3 apps and 10 App IDs per week on that team ([08](08-feasibility-and-risks.md#verified-facts)) |
| Install | Run from Xcode on your Mac onto the connected (or wirelessly paired) iPhone with the same bundle identifier every time, so the app's data and Keychain item are preserved |
| Cadence | **Every 6 days**, not 7, with a recurring calendar reminder. The in-app warning from day 5 is the backstop |
| If the profile expires | The app will not open. Rebuild and reinstall from Xcode, open it once, and it catches up. HealthKit data is never lost, because it lives in the Health app |
| Xcode and macOS | Xcode must support the iOS 27.2 SDK, which sets a minimum macOS version (see [Q17](00-open-questions.md)) |
| Developer Mode | Must be on for the iPhone (Settings → Privacy & Security) |
| Upgrade trigger | If S1 shows Background Delivery is unavailable and freshness matters more than USD 99, or if you miss two rebuilds, move to the paid program ([ADR-011](10-decision-log.md#adr-011--signing-free-account-with-weekly-rebuild)) |

## 9. Testing

| Layer | What | How |
|---|---|---|
| Unit | Payload encoding to `kaya.v1`, unit conversion, window maths across offset changes, anchor persistence, retry and halving logic | XCTest with fixtures in `fixtures/` |
| Contract | The same JSON fixtures are validated by the app's encoder tests and by the server's tests, so the two cannot drift | Shared fixtures |
| Simulator | UI and sync flow with synthetic samples written into the simulator's HealthKit store | Manual plus UI tests. The simulator has no Apple Watch data and no true background delivery |
| Device | Background delivery, locked-phone behaviour, 7-day soak, comparison against the Health app for 5 days | Manual checklist ([09](09-implementation-plan.md)) |

## 10. Privacy and security of the app

- Read-only permissions, minimal types, no routes, no clinical records.
- Token in the Keychain; TLS only; no third-party code; no telemetry.
- The public source contains no token, team ID, bundle-specific secrets or real data; the ignored `.xcconfig` carries identifiers.
- Losing the phone: Keychain and the app container are protected by the device passcode; rotate the ingest token ([07](07-security-and-privacy.md#secret-rotation)).

## 11. Known technical risks

| Risk | Mitigation |
|---|---|
| Background Delivery not available on a free team (R8) | Gate S1 first; fallback table in §5.4 |
| Missed weekly rebuild (R2) | 6-day cadence, reminder, in-app expiry warning; no data loss |
| Locked-phone reads fail (R1) | Sync on unlock; catch-up windows |
| iOS or Xcode changes break the app (R18) | Zero third-party dependencies; small code surface; pin the Xcode version used |
| Anchors or token lost on reinstall (R14b) | Keep the same bundle ID; resync is safe; re-enter the token |
