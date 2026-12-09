import Foundation

/// Everything the app remembers between runs. No health values: only anchors, times and counts.
public struct SyncState: Codable, Equatable, Sendable {
    public var installationID = UUID()
    public var installDate = Date()
    /// Opaque HealthKit anchors by stream (and by quantity type), written only after a 2xx.
    public var anchors: [String: Data] = [:]
    public var lastSuccess: [String: Date] = [:]
    public var itemsSentToday: [String: Int] = [:]
    public var itemsDay: String = ""
    public var lastError: [String: String] = [:]  // short fixed codes, never server text
    /// Consecutive failed attempts per source that the server asked us to retry (429/5xx/offline), and the
    /// earliest time an automatic trigger may try again. Cleared by the next accepted batch.
    public var failures: [String: Int] = [:]
    public var nextEligible: [String: Date] = [:]
    /// Rows the server rejected (invalid) per source since the anchors were last reset. The anchor moves past
    /// them by design; resetting the anchors re-reads everything.
    public var rejectedRows: [String: Int] = [:]
    /// Backfill windows not yet applied (a failed or never-attempted window). Empty means no backfill is owed.
    public var pendingBackfill: [Window] = []

    public init() {}

    // Every field is optional on disk, so a state file written by an older build still loads (a decode
    // failure would look like a first run and drop the anchors and the installation ID).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        installationID = try c.decodeIfPresent(UUID.self, forKey: .installationID) ?? UUID()
        installDate = try c.decodeIfPresent(Date.self, forKey: .installDate) ?? Date()
        anchors = try c.decodeIfPresent([String: Data].self, forKey: .anchors) ?? [:]
        lastSuccess = try c.decodeIfPresent([String: Date].self, forKey: .lastSuccess) ?? [:]
        itemsSentToday = try c.decodeIfPresent([String: Int].self, forKey: .itemsSentToday) ?? [:]
        itemsDay = try c.decodeIfPresent(String.self, forKey: .itemsDay) ?? ""
        lastError = try c.decodeIfPresent([String: String].self, forKey: .lastError) ?? [:]
        failures = try c.decodeIfPresent([String: Int].self, forKey: .failures) ?? [:]
        nextEligible = try c.decodeIfPresent([String: Date].self, forKey: .nextEligible) ?? [:]
        rejectedRows = try c.decodeIfPresent([String: Int].self, forKey: .rejectedRows) ?? [:]
        pendingBackfill = try c.decodeIfPresent([Window].self, forKey: .pendingBackfill) ?? []
    }

    private enum Keys: String, CodingKey {
        case installationID, installDate, anchors, lastSuccess, itemsSentToday, itemsDay, lastError
        case failures, nextEligible, rejectedRows, pendingBackfill
    }
}

/// A small JSON file in the app container. A missing or unreadable file is a first run: the app re-reads
/// from the beginning, which is safe because the server is idempotent.
public final class StateStore: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()
    private var state: SyncState

    public init(url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url),
            let decoded = try? JSONDecoder().decode(SyncState.self, from: data)
        {
            state = decoded
        } else {
            state = SyncState()
        }
    }

    public func read<T>(_ body: (SyncState) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(state)
    }

    /// Change the state and persist it atomically before returning.
    public func update(_ change: (inout SyncState) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        var next = state
        change(&next)
        let data = try JSONEncoder().encode(next)
        try data.write(to: url, options: .atomic)
        state = next
    }

    public func anchor(_ key: String) -> Data? { read { $0.anchors[key] } }
}
