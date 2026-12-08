import Foundation

/// Window maths for the hourly stream. All of it is done in the calendar of the zone the phone is in, so
/// buckets start on local hour boundaries and daylight saving changes are handled by Foundation.
public enum HourlyWindow {
    /// Server-side ceiling for a window (docs/05, ADR-014); the app stays far below it.
    public static let maxDays = 31

    /// The trailing window sent on every sync: from local midnight `days` days ago up to the end of the
    /// current hour, so the hour in progress is included and re-sent next time with its final value.
    public static func trailing(days: Int, now: Date, in zone: TimeZone) -> Window {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let today = calendar.startOfDay(for: now)
        let from = calendar.date(byAdding: .day, value: -days, to: today)!
        let startOfThisHour = calendar.dateInterval(of: .hour, for: now)!.start
        let to = calendar.date(byAdding: .hour, value: 1, to: startOfThisHour)!
        return Window(from: Timestamp(from, in: zone), to: Timestamp(to, in: zone))
    }

    /// A backfill of `totalDays` ending now, as consecutive windows of `chunkDays` local days, oldest first.
    public static func backfill(totalDays: Int, chunkDays: Int = 7, now: Date, in zone: TimeZone) -> [Window] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let end = trailing(days: 0, now: now, in: zone).to.date
        var start = calendar.date(byAdding: .day, value: -totalDays, to: calendar.startOfDay(for: now))!
        var windows: [Window] = []
        while start < end {
            let next = min(calendar.date(byAdding: .day, value: chunkDays, to: start)!, end)
            windows.append(Window(from: Timestamp(start, in: zone), to: Timestamp(next, in: zone)))
            start = next
        }
        return windows
    }

    /// The local hour starts inside a window (HealthKit's 1-hour statistics buckets line up with these).
    public static func hourStarts(in window: Window, zone: TimeZone) -> [Date] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var hours: [Date] = []
        calendar.enumerateDates(
            startingAfter: window.from.date.addingTimeInterval(-1),
            matching: DateComponents(minute: 0, second: 0), matchingPolicy: .nextTime
        ) { date, _, stop in
            guard let date, date < window.to.date else { stop = true; return }
            hours.append(date)
        }
        return hours
    }
}
