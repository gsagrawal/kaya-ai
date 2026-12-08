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

    struct Row: Identifiable { let id: String; let lastSuccess: Date?; let sentToday: Int; let error: String? }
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
            await syncPass(engine)
            // Cut short by cancellation: the pass did not finish, so keep the request alive for a waiting caller.
            if Task.isCancelled { rerunRequested = true }
        } while rerunRequested && !Task.isCancelled
    }

    /// One pass: trailing 3 days of hourly data plus every anchored stream.
    private func syncPass(_ engine: SyncEngine) async {
        let zone = TimeZone.current
        let window = HourlyWindow.trailing(days: 3, now: Date(), in: zone)
        var sources: [StreamSource] = [HourlySource(health: health, window: window, zone: zone)]
        sources += anchoredSources(zone)
        let results = await engine.run(sources)
        message = results.values.contains(.unauthorized) ? "Token rejected: enter a new token." : nil
    }

    /// Re-reads 90 days of hourly data, oldest window first, one request per window.
    func backfill() async {
        guard !busy else { return }
        guard let engine = makeEngine() else { return message = "Enter the server URL and token first." }
        busy = true; defer { busy = false; refresh() }
        let zone = TimeZone.current
        let windows = HourlyWindow.backfill(totalDays: 90, now: Date(), in: zone)
        var missed = 0
        var paused = false  // the server asked us to wait: do not send further windows now
        for window in windows {
            if paused { missed += 1; continue }
            let result = await engine.run(HourlySource(health: health, window: window, zone: zone))
            switch result {
            case .unauthorized: message = "Token rejected: enter a new token."; return
            case .retryLater: missed += 1; paused = true
            case .failed, .waitingForUnlock: missed += 1
            case .synced(_, let rejected) where rejected > 0: missed += 1  // the server skips the window replacement
            case .synced, .nothingNew: break
            }
        }
        let results = await engine.run(anchoredSources(zone))
        if results.values.contains(.unauthorized) {
            message = "Token rejected: enter a new token."
        } else if missed > 0 {
            message = "Backfill incomplete: \(missed) of \(windows.count) windows were not fully applied. Run it again."
        } else {
            message = nil
        }
        // A trigger that arrived during the backfill asked for one more pass; do it before releasing busy.
        if rerunRequested && !Task.isCancelled {
            rerunRequested = false
            let note = message
            await syncPass(engine)
            if Task.isCancelled { rerunRequested = true }  // unfinished: a waiting caller must run it
            if missed > 0 && message == nil { message = note }  // keep the "incomplete" notice the pass would clear
        }
    }

    func resetAnchors() {
        do {
            try store.update { $0.anchors = [:] }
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
        let keys = Set(state.lastSuccess.keys).union(state.lastError.keys).union(state.itemsSentToday.keys)
        summary = keys.sorted().map {
            Row(id: $0, lastSuccess: state.lastSuccess[$0], sentToday: state.itemsSentToday[$0] ?? 0, error: state.lastError[$0])
        }
    }
}
