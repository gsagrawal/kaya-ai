# Kaya iOS app

A small SwiftUI app that reads Apple Health (read-only) and posts `kaya.v1` batches to your ingest service.
It is for your own iPhone, installed from Xcode ([docs/11](../docs/11-ios-app-design.md)). No third-party code.

| Part | What | Verified |
|---|---|---|
| `KayaCore/` | Swift package: payload encoder, window maths, retry rules, state file, HTTP transport, sync engine | **Yes**: 61 XCTest tests pass (Xcode 26 toolchain, macOS), and the encoder is checked against `fixtures/kaya.v1/`, the same files the server tests use |
| `Kaya/` | HealthKit sources, Keychain, SwiftUI screen, background tasks | **Compiles**, and runs in the iOS simulator against a local backend (weight, blood pressure, steps, backoff and owed backfill observed; see [docs/13 §8c](../docs/13-personal-setup.md)). **Not yet run on a device**: background delivery and cancellation timing are unverified |

Run the core tests: `cd ios/KayaCore && swift test`. XCTest needs the full Xcode toolchain. If `xcode-select -p`
prints the Command Line Tools path, put the variable on the `swift test` command itself, after the `cd`:

```bash
cd ios/KayaCore && DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

## What you need

**To build and run**
- A Mac with the **full Xcode app** (Xcode 26 or later; the Command Line Tools alone cannot run XCTest or build the app).
  If `xcode-select -p` shows the Command Line Tools, prefix commands with
  `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.
- An **Apple ID** (a free Personal Team is enough to build and install; unverified for HealthKit on your team until
  you run it, and Background Delivery may be refused). Free builds expire after 7 days.
- For a real iPhone: **iOS 17 or later** (check the deployment target in the project), a cable, and **Developer
  Mode** switched on (Settings, Privacy & Security). Without a phone, the iOS Simulator works for most paths.
- `ios/Config.xcconfig` with your `DEVELOPMENT_TEAM` and a bundle ID you own (see below). Not needed for the
  ad-hoc simulator build.

**To have somewhere to send data**
- A running **ingest service** and Postgres: deployed ([docs/13](../docs/13-personal-setup.md)) or on your laptop with
  `scripts/dev-up.sh`. That needs **Docker** (or any Postgres 15+), **`psql`**, **`uv`** and **`curl`**.
- The **ingest token** (`INGEST_TOKEN`; for the local backend it is in `.env.local-dev`).
- A URL the phone can reach. From a real phone, `http://127.0.0.1` points at the phone itself and the app allows plain
  `http` only for localhost, so use an **HTTPS URL**: your deployment, or a tunnel to the laptop such as
  `cloudflared tunnel --url http://127.0.0.1:8101` (stop it afterwards). The simulator can use `http://127.0.0.1:8101`.

**To use it from Claude:** the MCP service and its token, added as a custom connector ([docs/13 §6](../docs/13-personal-setup.md)).

## Build the app

`ios/Kaya.xcodeproj` is committed. It holds no team ID or bundle ID: those come from `ios/Config.xcconfig` (git-ignored).

1. `cp ios/Config.example.xcconfig ios/Config.xcconfig` and set `DEVELOPMENT_TEAM` (your free Personal Team ID) and
   a `PRODUCT_BUNDLE_IDENTIFIER` you own. Always reuse the same one, so the Keychain token and sync state survive rebuilds.
2. Open `ios/Kaya.xcodeproj`. Target **Kaya → Signing & Capabilities**: confirm the team, and that **HealthKit** is
   present (the entitlements file is `Kaya/Kaya.entitlements`; leave clinical records off). Then tick **Background
   Delivery** under HealthKit: the committed entitlements file does not include it, because a free team may refuse it
   and then the build would not sign. Without it the app syncs on launch and when opened (spike S1) and the status
   screen shows "Background delivery: not available". If Xcode refuses the option, untick it and carry on.
3. Plug in the phone (Developer Mode on), pick it as the destination, **Run**.

Command line, simulator (no signing, so HealthKit itself is unavailable, but it proves the build):

```bash
xcodebuild -project ios/Kaya.xcodeproj -scheme Kaya -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

The Info.plist keys (`NSHealthShareUsageDescription`, the `.refresh` background task identifier, background fetch)
are in the project and `ios/Kaya-Info.plist`.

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
