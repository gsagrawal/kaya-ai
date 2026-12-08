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

    public init() {}
}

/// A small JSON file in the app container. A missing or unreadable file is a first run: the app re-reads
/// from the beginning, which is safe because the server is idempotent.
public final class StateStore: @unchecked Sendable {
    private let url: URL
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
