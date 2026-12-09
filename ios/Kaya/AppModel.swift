import Foundation
import HealthKit
import KayaCore
import SwiftUI

/// Wires the core engine to HealthKit and the UI. All state shown on screen is counts, dates and fixed codes.
@MainActor
final class AppModel: ObservableObject {
    @Published var serverURL: String { didSet { UserDefaults.standard.set(serverURL, forKey: "serverURL") } }
    @Published var tokenDraft = ""
    @Published private(set) var tokenSaved = Keychain.token() != nil
    @Published private(set) var busy = false
    private var rerunRequested = false
    @Published private(set) var summary: [Row] = []
    @Published private(set) var visibility: [Visible] = []
    @Published private(set) var backgroundDelivery: Bool?
    @Published private(set) var message: String?
    /// Backfill windows still owed from an earlier attempt (persisted).
    @Published private(set) var backfillOwed = 0

    struct Row: Identifiable { let id: String; let lastSuccess: Date?; let sentToday: Int; let error: String?; let rejected: Int; let retryAt: Date? }
    struct Visible: Identifiable { let id: String; let count: Int; let earliest: Date? }

    /// One model, so one StateStore and one busy flag for every trigger (foreground, observer, background).
    static let shared = AppModel()

    private let health = HealthStore()
    let store: StateStore
    private let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        store = StateStore(url: support.appendingPathComponent("sync-state.json"))
        serverURL = UserDefaults.standard.string(forKey: "serverURL") ?? ""
        refresh()
    }

    // MARK: Signing expiry (free Personal Team profiles last 7 days)

    var daysUntilExpiry: Int {
        let age = Calendar.current.dateComponents([.day], from: store.read { $0.installDate }, to: Date()).day ?? 0
        return 7 - age
    }
    var expiryWarning: Bool { daysUntilExpiry <= 2 }

    // MARK: Actions

    func saveToken() {
        let trimmed = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        // There is no "clear token" action: a blank entry must never delete the working token.
        guard !trimmed.isEmpty else { message = "Enter a token first."; return }
        guard Keychain.setToken(trimmed) else {
            message = "Could not save the token (Keychain error). The previous token, if any, is unchanged."
            return  // keep what was typed so it does not have to be entered again
        }
        tokenSaved = true
        tokenDraft = ""
    }

    func start() async {
        try? await health.requestAuthorization()
        backgroundDelivery = await health.enableBackgroundDelivery { [weak self] done in
            Task { @MainActor in
                await self?.sync(trigger: "observer")
                done()  // only now may iOS suspend the app
            }
        }
        await sync(trigger: "launch")
        await loadVisibility()
    }

    /// Trailing 3 days of hourly data plus every anchored stream.
    func sync(trigger: String = "manual") async {
        if busy {
            // Another sync is running. Ask it to go round once more, so this trigger's change is not lost, and
            // wait for it: background tasks and observer callbacks must not report "done" while work is running.
            rerunRequested = true
            while busy && !Task.isCancelled { try? await Task.sleep(nanoseconds: 500_000_000) }
            // If the running sync ended (cancelled, or a backfill) without taking the request, run the pass here.
            if rerunRequested && !Task.isCancelled { await sync(trigger: trigger) }
            return
        }
        guard let engine = makeEngine() else { return message = "Enter the server URL and token first." }
        busy = true; defer { busy = false; refresh() }
        repeat {
            rerunRequested = false
            await syncPass(engine, manual: trigger == "manual")
            // Cut short by cancellation: the pass did not finish, so keep the request alive for a waiting caller.
            if Task.isCancelled { rerunRequested = true }
        } while rerunRequested && !Task.isCancelled
    }

    /// One pass: trailing 3 days of hourly data plus every anchored stream.
    private func syncPass(_ engine: SyncEngine, manual: Bool) async {
        let zone = TimeZone.current
        let window = HourlyWindow.trailing(days: 3, now: Date(), in: zone)
        var sources: [StreamSource] = [HourlySource(health: health, window: window, zone: zone)]
        sources += anchoredSources(zone)
        let results = await engine.run(sources, manual: manual)
        message = results.values.contains(.unauthorized) ? "Token rejected: enter a new token." : nil
    }

    /// Re-reads 90 days of hourly data, oldest window first, one request per window. Windows that fail are kept
    /// (persisted) as owed: while any are owed, this button retries exactly those, and the status screen says so.
    func backfill() async {
        guard !busy else { return }
        guard let engine = makeEngine() else { return message = "Enter the server URL and token first." }
        busy = true; defer { busy = false; refresh() }
        let zone = TimeZone.current
        let windows = await engine.backfillWindows(now: Date())
        let outcome = await engine.backfill(windows: windows) { [health] in HourlySource(health: health, window: $0, zone: zone) }
        let anchored = await engine.run(anchoredSources(zone), manual: true)
        if outcome.unauthorized || anchored.values.contains(.unauthorized) {
            message = "Token rejected: enter a new token."
        } else if outcome.remaining > 0 {
            message = "Backfill incomplete: \(outcome.remaining) of \(outcome.total) windows were not fully applied. Run it again to retry them."
        } else {
            message = nil
        }
        // A trigger that arrived during the backfill asked for one more pass; do it before releasing busy.
        if rerunRequested && !Task.isCancelled {
            rerunRequested = false
            let note = message
            await syncPass(engine, manual: false)
            if Task.isCancelled { rerunRequested = true }  // unfinished: a waiting caller must run it
            if outcome.remaining > 0 && message == nil { message = note }  // keep the "incomplete" notice the pass would clear
        }
    }

    func resetAnchors() {
        do {
            try store.update { $0.anchors = [:]; $0.rejectedRows = [:] }  // a re-read counts the rejects again
            message = "Anchors cleared: the next sync re-reads everything (safe, the server deduplicates)."
        } catch {
            message = "Could not clear the anchors (storage error): the next sync will not re-read everything."
        }
        refresh()
    }

    func loadVisibility() async {
        let types: [(String, HKSampleType)] = [
            ("steps", HKQuantityType(.stepCount)), ("heart rate", HKQuantityType(.heartRate)),
            ("workouts", HKObjectType.workoutType()), ("sleep", HKCategoryType(.sleepAnalysis)),
            ("weight", HKQuantityType(.bodyMass)), ("blood pressure", HKCorrelationType(.bloodPressure)),
        ]
        var rows: [Visible] = []
        for (name, type) in types {
            let v = await health.visibility(of: type)
            rows.append(Visible(id: name, count: v.count, earliest: v.earliest))
        }
        visibility = rows
    }

    // MARK: Plumbing

    private func anchoredSources(_ zone: TimeZone) -> [StreamSource] {
        [WorkoutSource(health: health, zone: zone), SleepSource(health: health, zone: zone),
         BloodPressureSource(health: health, zone: zone)] + QuantitySource.all(health: health, zone: zone)
    }

    private func makeEngine() -> SyncEngine? {
        guard let url = URL(string: serverURL.trimmingCharacters(in: .whitespaces)), url.host != nil,
            Keychain.token() != nil
        else { return nil }
        let transport = HTTPTransport(baseURL: url, token: { Keychain.token() })
        return SyncEngine(store: store, transport: transport, appVersion: appVersion)
    }

    private func refresh() {
        let state = store.read { $0 }
        backfillOwed = state.pendingBackfill.count
        let keys = Set(state.lastSuccess.keys).union(state.lastError.keys).union(state.itemsSentToday.keys)
            .union(state.rejectedRows.keys)
        summary = keys.sorted().map {
            Row(id: $0, lastSuccess: state.lastSuccess[$0], sentToday: state.itemsSentToday[$0] ?? 0,
                error: state.lastError[$0], rejected: state.rejectedRows[$0] ?? 0,
                retryAt: state.nextEligible[$0].flatMap { $0 > Date() ? $0 : nil })
        }
    }
}
