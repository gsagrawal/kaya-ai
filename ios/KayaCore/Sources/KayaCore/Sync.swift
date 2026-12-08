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
    public func run(_ sources: [StreamSource]) async -> [String: StreamResult] {
        var results: [String: StreamResult] = [:]
        for source in sources {
            let result = await run(source)
            results[source.key] = result
            if result == .unauthorized || Task.isCancelled { break }
        }
        return results
    }

    public func run(_ source: StreamSource) async -> StreamResult {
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
            if page.items.isEmpty { break }

            let outcome = await send(page, from: source)
            switch outcome.kind {
            case .accepted:
                sent += page.items.count
                rejected += outcome.rejected
                do {
                    try markSynced(source, anchor: page.anchor, items: page.items.count)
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
                let seconds = Retry.delay(afterFailures: 1, retryAfter: after)
                return record(source, .retryLater(seconds: seconds), error: "server")
            case .failed:
                return record(source, .failed(code: "failed"), error: "failed")
            }
        }
        return finish(source, sent: sent, rejected: rejected)
    }

    // MARK: - Sending

    private func send(_ page: SourcePage, from source: StreamSource) async -> (kind: Outcome, rejected: Int) {
        let batch = Batch(
            installationID: store.read { $0.installationID }, appVersion: appVersion,
            sentAt: Timestamp(now(), in: zone), stream: source.stream, window: page.window, items: page.items)
        let body: Data
        do { body = try PayloadEncoder.encode(batch) } catch { return (.failed, 0) }

        do {
            let response = try await transport.post(body)
            let kind = Retry.classify(status: response.status, retryAfter: response.retryAfter)
            return (kind, kind == .accepted ? Self.rejectedCount(in: response.body) : 0)
        } catch {
            return (.retryLater(after: nil), 0)  // no response: offline or timed out
        }
    }

    private static func rejectedCount(in body: Data) -> Int {
        ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["rejected"] as? Int ?? 0
    }

    // MARK: - Bookkeeping

    private func markSynced(_ source: StreamSource, anchor: Data?, items: Int) throws {
        let today = dayString(now())
        try store.update { state in
            if let anchor { state.anchors[source.key] = anchor }
            state.lastSuccess[source.key] = now()
            if state.itemsDay != today { state.itemsSentToday = [:]; state.itemsDay = today }
            state.itemsSentToday[source.key, default: 0] += items
            state.lastError[source.key] = nil
        }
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
}
