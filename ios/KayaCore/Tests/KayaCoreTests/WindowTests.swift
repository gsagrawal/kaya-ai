import XCTest

@testable import KayaCore

final class WindowTests: XCTestCase {
    func testTrailingWindowStartsAtLocalMidnightAndEndsAfterTheCurrentHour() {
        let window = HourlyWindow.trailing(days: 3, now: ts("2025-03-10T14:25:00+05:30").date, in: zone("Asia/Kolkata"))
        XCTAssertEqual(window.from.iso8601, "2025-03-07T00:00:00+05:30")
        XCTAssertEqual(window.to.iso8601, "2025-03-10T15:00:00+05:30")
    }

    func testAnOrdinaryDayHasTwentyFourBuckets() {
        let india = zone("Asia/Kolkata")
        let window = Window(from: ts("2025-03-01T00:00:00+05:30"), to: ts("2025-03-02T00:00:00+05:30"))
        XCTAssertEqual(HourlyWindow.hourStarts(in: window, zone: india).count, 24)
    }

    func testTheSpringForwardDayHasTwentyThreeBucketsAndTheOffsetChanges() {
        let ny = zone("America/New_York")
        let window = HourlyWindow.trailing(days: 0, now: ts("2025-03-09T20:00:00-04:00").date, in: ny)
        XCTAssertEqual(window.from.iso8601, "2025-03-09T00:00:00-05:00")
        XCTAssertEqual(window.to.iso8601, "2025-03-09T21:00:00-04:00")
        let hours = HourlyWindow.hourStarts(in: window, zone: ny)
        XCTAssertEqual(hours.count, 20)  // 00:00 to 20:00 local, minus the skipped 02:00 hour
        XCTAssertEqual(Set(hours.map { Timestamp($0, in: ny).offsetSeconds }), [-18000, -14400])
    }

    func testTheFallBackDayHasTwentyFiveBucketsEachOnALocalHour() {
        let ny = zone("America/New_York")
        let window = Window(from: ts("2025-11-02T00:00:00-04:00"), to: ts("2025-11-03T00:00:00-05:00"))
        let hours = HourlyWindow.hourStarts(in: window, zone: ny)
        XCTAssertEqual(hours.count, 25)
        // The repeated 01:00 appears twice, once per offset, and both are valid bucket starts.
        let ones = hours.map { Timestamp($0, in: ny).iso8601 }.filter { $0.contains("T01:00:00") }
        XCTAssertEqual(ones, ["2025-11-02T01:00:00-04:00", "2025-11-02T01:00:00-05:00"])
    }

    func testBackfillCoversNinetyDaysInContiguousWindowsOfAtMostSevenDays() {
        let india = zone("Asia/Kolkata")
        let now = ts("2025-03-10T14:25:00+05:30").date
        let windows = HourlyWindow.backfill(totalDays: 90, now: now, in: india)
        XCTAssertEqual(windows.first?.from.iso8601, "2024-12-10T00:00:00+05:30")
        XCTAssertEqual(windows.last?.to.iso8601, "2025-03-10T15:00:00+05:30")
        for (a, b) in zip(windows, windows.dropFirst()) { XCTAssertEqual(a.to, b.from) }  // no gaps, no overlap
        for w in windows { XCTAssertLessThanOrEqual(w.to.date.timeIntervalSince(w.from.date), 7 * 86400 + 3600) }
        XCTAssertEqual(windows.count, 13)  // matches the "about 13 windows" in docs/05
    }

    func testEveryWindowStaysWithinTheServersLimit() {
        let windows = HourlyWindow.backfill(totalDays: 90, now: Date(), in: zone("Europe/London"))
        for w in windows {
            XCTAssertLessThanOrEqual(w.to.date.timeIntervalSince(w.from.date), Double(HourlyWindow.maxDays) * 86400)
        }
    }
}

final class RetryTests: XCTestCase {
    func testClassification() {
        XCTAssertEqual(Retry.classify(status: 200), .accepted)
        XCTAssertEqual(Retry.classify(status: 401), .unauthorized)
        XCTAssertEqual(Retry.classify(status: 413), .tooLarge)
        XCTAssertEqual(Retry.classify(status: 400), .tooLarge)
        XCTAssertEqual(Retry.classify(status: 429, retryAfter: 90), .retryLater(after: 90))
        XCTAssertEqual(Retry.classify(status: 503), .retryLater(after: nil))
        XCTAssertEqual(Retry.classify(status: 415), .failed)
    }

    func testBackoffGrowsThenCapsAndHonoursRetryAfter() {
        XCTAssertEqual((1...7).map { Retry.delay(afterFailures: $0) }, [30, 120, 600, 1800, 3600, 3600, 3600])
        XCTAssertEqual(Retry.delay(afterFailures: 1, retryAfter: 900), 900)
        XCTAssertEqual(Retry.delay(afterFailures: 5, retryAfter: 60), 3600)
    }
}
