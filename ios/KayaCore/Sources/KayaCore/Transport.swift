import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct TransportResponse: Sendable {
    public var status: Int
    public var retryAfter: TimeInterval?
    public var body: Data

    public init(status: Int, retryAfter: TimeInterval? = nil, body: Data = Data()) {
        self.status = status; self.retryAfter = retryAfter; self.body = body
    }
}

public protocol Transport: Sendable {
    /// POST one encoded batch. Throws when no response arrived (offline, timeout).
    func post(_ body: Data) async throws -> TransportResponse
}

/// POST /v1/batches over HTTPS with the bearer token. The token comes from a closure so it is read from the
/// Keychain at send time and never held longer than needed.
public struct HTTPTransport: Transport {
    let endpoint: URL
    let token: @Sendable () -> String?
    let session: URLSession

    public init(baseURL: URL, token: @escaping @Sendable () -> String?, session: URLSession = .shared) {
        self.endpoint = baseURL.appendingPathComponent("v1/batches")
        self.token = token
        self.session = session
    }

    public func post(_ body: Data) async throws -> TransportResponse {
        guard endpoint.scheme == "https" || endpoint.host == "localhost" || endpoint.host == "127.0.0.1" else {
            throw URLError(.appTransportSecurityRequiresSecureConnection)  // HTTPS only, except local testing
        }
        var request = URLRequest(url: endpoint, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = token() { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        let http = response as! HTTPURLResponse
        return TransportResponse(
            status: http.statusCode,
            retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init),
            body: data)
    }
}
