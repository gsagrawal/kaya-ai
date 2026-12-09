import Foundation

/// An instant together with the UTC offset in effect where it was recorded. The server needs the offset to
/// work out the local calendar day the way the Watch does, so it travels with every timestamp
/// (docs/05-ingestion-design.md section 2).
public struct Timestamp: Equatable, Sendable, Codable {
    public let date: Date
    public let offsetSeconds: Int

    public init(date: Date, offsetSeconds: Int) {
        self.date = date
        self.offsetSeconds = offsetSeconds
    }

    /// The instant with the offset `zone` had at that instant (so DST is honoured).
    public init(_ date: Date, in zone: TimeZone) {
        self.init(date: date, offsetSeconds: zone.secondsFromGMT(for: date))
    }

    /// ISO 8601 with the offset, e.g. `2025-03-01T08:00:00+05:30`. Whole seconds.
    public var iso8601: String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: offsetSeconds)!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let sign = offsetSeconds < 0 ? "-" : "+"
        let magnitude = abs(offsetSeconds)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d%@%02d:%02d",
            c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!,
            sign, magnitude / 3600, (magnitude % 3600) / 60)
    }
}
