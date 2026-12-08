# Kaya iOS app

A small SwiftUI app that reads Apple Health (read-only) and posts `kaya.v1` batches to your ingest service.
It is for your own iPhone, installed from Xcode ([docs/11](../docs/11-ios-app-design.md)). No third-party code.

| Part | What | Verified |
|---|---|---|
| `KayaCore/` | Swift package: payload encoder, window maths, retry rules, state file, HTTP transport, sync engine | **Yes**: 36 XCTest tests pass with Swift 6.1 on Linux, and the encoder is checked against `fixtures/kaya.v1/`, the same files the server tests use |
| `Kaya/` | HealthKit sources, Keychain, SwiftUI screen, background tasks | **No**: HealthKit exists only on Apple platforms, so this layer was written without a compiler. Expect to fix a few API details on the first build |

Run the core tests anywhere Swift is installed: `cd ios/KayaCore && swift test`.

## Create the Xcode project (once)

The project file is not committed (it holds your team ID). Create it:

1. Xcode → **File → New → Project → iOS → App**. Interface SwiftUI, language Swift, name `Kaya`, save it **inside `ios/`**
   as a new folder, e.g. `ios/KayaApp/`. Delete the template's `ContentView.swift` and `KayaApp.swift`.
2. Drag the files of `ios/Kaya/` (all `.swift` files and `Kaya.entitlements`) into the target.
3. **File → Add Package Dependencies → Add Local…** and pick `ios/KayaCore`. Add `KayaCore` to the Kaya target.
4. Target → **Signing & Capabilities**: choose your Personal Team, set a bundle identifier you own, add **HealthKit**
   (leave clinical records off), and set the entitlements file to `Kaya/Kaya.entitlements`. Add **Background Modes →
   Background fetch**. If Xcode refuses the **Background Delivery** option on a free team, the app still works and
   syncs on launch (spike S1; the status screen shows "not available").
5. Target → **Info** tab, add:
   - `NSHealthShareUsageDescription` = "Kaya reads your health data to send it to your own server."
   - `BGTaskSchedulerPermittedIdentifiers` (array) = `$(PRODUCT_BUNDLE_IDENTIFIER).refresh`
6. Deployment target iOS 17. Plug in the phone (Developer Mode on), pick it as the destination, **Run**.
7. Optional: copy `Config.example.xcconfig` to `Config.xcconfig` (git-ignored) to keep your team ID and bundle ID out of the repo.

Always reuse the same bundle identifier, so the Keychain token and the sync state survive each rebuild.

## First run

1. Allow all Health categories when asked (and choose **All Recorded Data** if offered).
2. Enter the server URL, for example `https://<your-ingest>.vercel.app` (no path) and the ingest token, **Save token**.
3. **Sync now**. The "Sync status" section should show each stream with a recent success.
4. **Backfill 90 days** once, to load history.
5. In Claude, ask for your steps for last week to confirm the connector end to end ([docs/13](../docs/13-personal-setup.md)).

Free signing expires after 7 days: rebuild every 6 days. The app warns from day 5.

## Things only a device can tell you

- HealthKit identifiers, units and `HKWorkoutActivityType` numbers (spikes S1, S4, S5 in [docs/08](../docs/08-feasibility-and-risks.md)).
- Whether background delivery wakes the app on a Personal Team. Whether the 3-day hourly totals match the Health app.
- Unknown workout activity numbers are stored as `other` by the server, so a mismatch loses detail, not data.

## Privacy

Only numbers, UUIDs and fixed enums leave the phone: no workout names, source or device names, metadata or routes.
The token lives in the Keychain; state on disk holds anchors and counts, never health values.
