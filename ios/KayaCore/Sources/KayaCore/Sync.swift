import Foundation

public struct SourcePage: Sendable {
    public var items: [Item]
    public var window: Window?  // set by the hourly source
    public var anchor: Data?  // where the next read starts; stored only after the server accepts
    public var hasMore: Bool

    public init(items: [Item], window: Window? = nil, anchor: Data? = nil, hasMore: Bool = false) {
        self.items = items; self.window = window; self.anchor = anchor; self.hasMore = hasMore
    }
}

public enum SourceError: Error, Equatable {
    case deviceLocked  // HealthKit is unreadable while the phone is locked
}

/// One readable slice of HealthKit (a stream, or one quantity type of the quantity stream).
public protocol StreamSource: Sendable {
    var stream: StreamKind { get }
    /// Key of this source's anchor and status, e.g. "workouts" or "quantity.weight".
    var key: String { get }
    func page(after anchor: Data?, limit: Int) async throws -> SourcePage
}

public enum StreamResult: Equatable, Sendable {
    case synced(sent: Int, rejected: Int)
    case nothingNew
    case waitingForUnlock
    case unauthorized
    case retryLater(seconds: TimeInterval)
    case failed(code: String)
}

/// Runs the algorithm of docs/11-ios-app-design.md section 5.2 for each source. The anchor moves only after
/// the server answers 2xx, so a crash or a lost response means a resend, never a gap. An actor, so
/// overlapping triggers (launch, observer, unlock) queue up instead of sending the same data twice at once.
public actor SyncEngine {
    public static let maxItemsPerBatch = 2_000

    private let store: StateStore
    private let transport: Transport
    private let appVersion: String
    private let zone: TimeZone
    private let now: @Sendable () -> Date

    public init(
        store: StateStore, transport: Transport, appVersion: String, zone: TimeZone = .current,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store; self.transport = transport; self.appVersion = appVersion
        self.zone = zone; self.now = now
    }

    /// Every source independently: a failure in one never blocks the others, except a rejected token,
    /// which would fail all of them the same way.
    /// `manual` is true for a button press: it ignores the wait left by an earlier failure.
    public func run(_ sources: [StreamSource], manual: Bool = false) async -> [String: StreamResult] {
        var results: [String: StreamResult] = [:]
        for source in sources {
            let result = await run(source, manual: manual)
            results[source.key] = result
            if result == .unauthorized || Task.isCancelled { break }
        }
        return results
    }

    public func run(_ source: StreamSource, manual: Bool = false) async -> StreamResult {
        // An earlier 429/5xx/offline set a wait: automatic triggers (launch, observer, unlock, background) do
        // not hammer a struggling server. Nothing is read or recorded; the user's own "Sync now" skips this.
        if !manual, let wait = store.read({ $0.nextEligible[source.key] }), wait > now() {
            return .retryLater(seconds: wait.timeIntervalSince(now()))
        }
        var limit = Self.maxItemsPerBatch
        var halved = false
        var sent = 0, rejected = 0
        var anchor = store.anchor(source.key)

        while true {
            // iOS asked us to stop (background time ran out): keep every checkpoint already stored and
            // leave the rest for the next run. Not an error, so nothing is recorded.
            if Task.isCancelled { return .failed(code: "cancelled") }
            let page: SourcePage
            do {
                page = try await source.page(after: anchor, limit: limit)
            } catch SourceError.deviceLocked {
                return record(source, .waitingForUnlock, error: nil)  // waiting is not a failure
            } catch {
                // A read cut short by cancellation is not a read failure.
                if Task.isCancelled || error is CancellationError { return .failed(code: "cancelled") }
                return record(source, .failed(code: "read"), error: "read")
            }
            if page.items.isEmpty {
                // Nothing to send, but the source may have skipped past items it filters out (older than the
                // history limit). Keep that progress so the next read does not start over, and carry on if
                // there is more. Nothing is recorded as sent or synced.
                if let next = page.anchor, next != anchor {
                    do { try store.update { $0.anchors[source.key] = next } } catch { return record(source, .failed(code: "checkpoint"), error: "checkpoint") }
                    anchor = next
                    if page.hasMore { continue }
                }
                break
            }

            let outcome = await send(page, from: source)
            switch outcome.kind {
            case .accepted:
                sent += page.items.count
                rejected += outcome.rejected
                // A 2xx that does not name this batch is not proof the server stored it (a proxy, a captive
                // portal, a wrong URL): keep the anchor so the next run re-sends.
                guard outcome.echoed else { return record(source, .failed(code: "response"), error: "response") }
                do {
                    try markSynced(source, anchor: page.anchor, items: page.items.count, rejected: outcome.rejected)
                } catch {
                    // The server has the data but the checkpoint is not stored: stop here, so the next run
                    // re-sends from the old anchor (safe, the server deduplicates).
                    return record(source, .failed(code: "checkpoint"), error: "checkpoint")
                }
                anchor = page.anchor ?? anchor
                if !page.hasMore { return finish(source, sent: sent, rejected: rejected) }
            case .tooLarge where !halved && limit > 1:
                halved = true  // halve once, then give up on this stream for this run
                limit = max(1, limit / 2)
            case .tooLarge:
                return record(source, .failed(code: "rejected"), error: "rejected")
            case .unauthorized:
                return record(source, .unauthorized, error: "unauthorized")
            case .retryLater(let after):
                return backOff(source, retryAfter: after)
            case .failed:
                return record(source, .failed(code: "failed"), error: "failed")
            }
        }
        return finish(source, sent: sent, rejected: rejected)
    }

    // MARK: - Sending

    private func send(_ page: SourcePage, from source: StreamSource) async -> (kind: Outcome, rejected: Int, echoed: Bool) {
        let batch = Batch(
            installationID: store.read { $0.installationID }, appVersion: appVersion,
            sentAt: Timestamp(now(), in: zone), stream: source.stream, window: page.window, items: page.items)
        let body: Data
        do { body = try PayloadEncoder.encode(batch) } catch { return (.failed, 0, false) }

        do {
            let response = try await transport.post(body)
            let kind = Retry.classify(status: response.status, retryAfter: response.retryAfter)
            guard kind == .accepted else { return (kind, 0, false) }
            let json = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any]
            let echoed = (json?["client_batch_id"] as? String).flatMap(UUID.init(uuidString:)) == batch.clientBatchID
            return (kind, json?["rejected"] as? Int ?? 0, echoed)
        } catch {
            return (.retryLater(after: nil), 0, false)  // no response: offline or timed out
        }
    }

    // MARK: - Bookkeeping

    private func markSynced(_ source: StreamSource, anchor: Data?, items: Int, rejected: Int) throws {
        let today = dayString(now())
        try store.update { state in
            if let anchor { state.anchors[source.key] = anchor }
            state.lastSuccess[source.key] = now()
            if state.itemsDay != today { state.itemsSentToday = [:]; state.itemsDay = today }
            state.itemsSentToday[source.key, default: 0] += items
            state.lastError[source.key] = nil
            state.failures[source.key] = nil
            state.nextEligible[source.key] = nil
            if rejected > 0 { state.rejectedRows[source.key, default: 0] += rejected }
        }
    }

    /// Counts the failure, grows the wait (30 s, 2 min, 10 min, 30 min, 1 h; a longer Retry-After wins) and
    /// stores it, so the next automatic trigger, possibly after a relaunch, honours it.
    private func backOff(_ source: StreamSource, retryAfter: TimeInterval?) -> StreamResult {
        let count = store.read { $0.failures[source.key] ?? 0 } + 1
        let seconds = Retry.delay(afterFailures: count, retryAfter: retryAfter)
        let until = now().addingTimeInterval(seconds)
        try? store.update {
            $0.failures[source.key] = count
            $0.nextEligible[source.key] = until
            $0.lastError[source.key] = "server"
        }
        return .retryLater(seconds: seconds)
    }

    private func finish(_ source: StreamSource, sent: Int, rejected: Int) -> StreamResult {
        if sent == 0 {
            try? store.update { $0.lastError[source.key] = nil }
            return .nothingNew
        }
        return .synced(sent: sent, rejected: rejected)
    }

    private func record(_ source: StreamSource, _ result: StreamResult, error: String?) -> StreamResult {
        try? store.update { $0.lastError[source.key] = error }  // nil clears an earlier error
        return result
    }

    private func dayString(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    // MARK: - Backfill

    public struct BackfillOutcome: Equatable, Sendable {
        public var total: Int
        public var remaining: Int  // windows still owed (failed, skipped, or not reached)
        public var unauthorized: Bool
    }

    /// The windows a backfill should cover: the ones still owed from an earlier attempt (if any are still
    /// inside the history limit), otherwise the whole history.
    public func backfillWindows(now: Date, totalDays: Int = 90) -> [Window] {
        let fresh = HourlyWindow.backfill(totalDays: totalDays, now: now, in: zone)
        let cutoff = fresh.first?.from.date ?? now
        let owed = store.read { $0.pendingBackfill }.filter { $0.to.date > cutoff }
        return owed.isEmpty ? fresh : owed
    }

    /// One request per window, oldest first. The list is stored as owed before the first request and each window
    /// is removed only when applied, so a failure, a cancellation or a kill never loses the remaining ones.
    public func backfill(windows: [Window], source: @Sendable (Window) -> StreamSource) async -> BackfillOutcome {
        do {
            try store.update { $0.pendingBackfill = windows }
        } catch {
            // Without a stored list a failure could not be retried later: do not send, report everything as owed.
            return BackfillOutcome(total: windows.count, remaining: windows.count, unauthorized: false)
        }
        var paused = false  // the server asked us to wait: send no further windows now
        var unauthorized = false
        for window in windows {
            if Task.isCancelled || unauthorized { break }
            if paused { continue }
            let result = await run(source(window), manual: true)
            switch result {
            case .unauthorized: unauthorized = true
            case .retryLater: paused = true
            case .failed, .waitingForUnlock: break
            case .synced(_, let rejected) where rejected > 0: break  // the server skips the window replacement
            case .synced, .nothingNew:
                try? store.update { state in state.pendingBackfill.removeAll { $0 == window } }
            }
        }
        return BackfillOutcome(
            total: windows.count, remaining: store.read { $0.pendingBackfill.count }, unauthorized: unauthorized)
    }
}
