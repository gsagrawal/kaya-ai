import Foundation
import XCTest

@testable import KayaCore

/// Parse "2025-03-01T08:00:00+05:30" into a Timestamp (test helper; the app only ever formats).
func ts(_ iso: String) -> Timestamp {
    let sign = iso.contains("+") ? "+" : "-"
    let parts = iso.split(separator: Character(sign), omittingEmptySubsequences: false)
    let offset = String(parts.last!)  // "05:30"
    let hours = Int(offset.prefix(2))!, minutes = Int(offset.suffix(2))!
    let seconds = (sign == "-" ? -1 : 1) * (hours * 3600 + minutes * 60)
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return Timestamp(date: formatter.date(from: iso)!, offsetSeconds: seconds)
}

func uuid(_ suffix: String) -> UUID { UUID(uuidString: "00000000-0000-4000-8000-\(suffix)")! }

/// The shared fixtures of the repository (fixtures/kaya.v1), also used by the server's tests.
func fixture(_ name: String, file: StaticString = #filePath) throws -> NSDictionary {
    var url = URL(fileURLWithPath: "\(file)")
    for _ in 0..<5 { url.deleteLastPathComponent() }  // Tests/KayaCoreTests/X.swift -> repository root
    let data = try Data(contentsOf: url.appendingPathComponent("fixtures/kaya.v1/\(name).json"))
    return try JSONSerialization.jsonObject(with: data) as! NSDictionary
}

func tz(_ id: String) -> TimeZone { TimeZone(identifier: id)! }

// MARK: - Fakes

final class FakeSource: StreamSource, @unchecked Sendable {
    let stream: StreamKind
    let key: String
    var pages: [Data?: SourcePage] = [:]  // keyed by the anchor passed in
    var requested: [(anchor: Data?, limit: Int)] = []
    var error: Error?

    init(stream: StreamKind = .workouts, key: String? = nil) {
        self.stream = stream
        self.key = key ?? stream.rawValue
    }

    func page(after anchor: Data?, limit: Int) async throws -> SourcePage {
        requested.append((anchor, limit))
        if let error { throw error }
        return pages[anchor] ?? SourcePage(items: [])
    }
}

final class FakeTransport: Transport, @unchecked Sendable {
    /// A queued response. A 2xx without an explicit body echoes the posted batch's ID, like the real server.
    struct Queued { var status: Int; var retryAfter: TimeInterval?; var body: String?; var rejected: Int }
    var responses: [Result<Queued, Error>] = []
    var bodies: [Data] = []

    func post(_ body: Data) async throws -> TransportResponse {
        bodies.append(body)
        let next = try (responses.isEmpty ? .success(Queued(status: 200, retryAfter: nil, body: nil, rejected: 0)) : responses.removeFirst()).get()
        if let text = next.body { return TransportResponse(status: next.status, retryAfter: next.retryAfter, body: Data(text.utf8)) }
        let id = (try JSONSerialization.jsonObject(with: body) as! [String: Any])["client_batch_id"] as! String
        let echo = #"{"client_batch_id": "\#(id)", "rejected": \#(next.rejected)}"#
        return TransportResponse(status: next.status, retryAfter: next.retryAfter, body: Data(echo.utf8))
    }

    func queue(_ status: Int, retryAfter: TimeInterval? = nil, body: String? = nil, rejected: Int = 0) {
        responses.append(.success(Queued(status: status, retryAfter: retryAfter, body: body, rejected: rejected)))
    }
}

/// A clock the tests move by hand.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_750_000_000)
    var date: Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current.addTimeInterval(seconds); lock.unlock() }
}

func temporaryStateURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("kaya-state-\(UUID().uuidString).json")
}

func someItems(_ n: Int) -> [Item] {
    (0..<n).map { .deleted(uuid: uuid(String(format: "%012d", $0))) }
}
