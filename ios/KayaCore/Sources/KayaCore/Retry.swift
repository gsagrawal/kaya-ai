import Foundation

/// What the server's answer means for the sync (docs/11-ios-app-design.md section 5.3).
public enum Outcome: Equatable, Sendable {
    case accepted
    case unauthorized  // 401: stop and tell the user; retrying cannot help
    case tooLarge  // 413 or a validation 400: send fewer items
    case retryLater(after: TimeInterval?)  // 429, 5xx, network trouble: keep the anchor and try again later
    case failed  // anything else: do not loop
}

public enum Retry {
    public static func classify(status: Int, retryAfter: TimeInterval? = nil) -> Outcome {
        switch status {
        case 200..<300: return .accepted
        case 401: return .unauthorized
        case 400, 413: return .tooLarge
        case 429: return .retryLater(after: retryAfter)
        case 500..<600: return .retryLater(after: nil)
        default: return .failed
        }
    }

    /// Delay before the next automatic attempt after `failures` consecutive failures: 30 s, 2 min, 10 min,
    /// 30 min, then one hour. A server-provided Retry-After wins when it is longer.
    public static func delay(afterFailures failures: Int, retryAfter: TimeInterval? = nil) -> TimeInterval {
        let schedule: [TimeInterval] = [30, 120, 600, 1800, 3600]
        let own = schedule[min(max(failures, 1), schedule.count) - 1]
        return max(own, retryAfter ?? 0)
    }
}
