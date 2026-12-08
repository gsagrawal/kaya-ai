import XCTest

@testable import KayaCore

/// The encoder must produce exactly the shared fixtures, so the app and the server cannot drift.
final class EncoderTests: XCTestCase {
    func roundTrip(_ batch: Batch) throws -> NSDictionary {
        try JSONSerialization.jsonObject(with: PayloadEncoder.encode(batch)) as! NSDictionary
    }

    func envelope(_ stream: StreamKind, _ n: Int, window: Window? = nil, items: [Item]) -> Batch {
        Batch(
            clientBatchID: uuid("0000000001\(String(format: "%02d", n))"),
            installationID: uuid("0000000000aa"), appVersion: "0.1.0",
            sentAt: ts("2025-03-01T12:00:00+05:30"), stream: stream, window: window, items: items)
    }

    func testHourlyMatchesTheFixture() throws {
        let hours = ["08", "09", "10"].map { ts("2025-03-01T\($0):00:00+05:30") }
        let steps = [420.0, 1310, 880], active = [22.5, 61.0, 40.2], basal = [70.1, 70.3, 70.2]
        let hr: [(Double, Double, Double)] = [(58, 66, 92), (62, 78, 121), (60, 72, 104)]
        var items: [Item] = []
        for i in 0..<3 {
            items += [
                .hourlySum(metric: .steps, start: hours[i], quantity: steps[i]),
                .hourlySum(metric: .activeEnergy, start: hours[i], quantity: active[i]),
                .hourlySum(metric: .basalEnergy, start: hours[i], quantity: basal[i]),
                .hourlyHeartRate(start: hours[i], min: hr[i].0, avg: hr[i].1, max: hr[i].2),
            ]
        }
        let window = Window(from: hours[0], to: ts("2025-03-01T11:00:00+05:30"))
        XCTAssertEqual(try roundTrip(envelope(.hourly, 1, window: window, items: items)), try fixture("hourly"))
    }

    func testWorkoutsMatchTheFixture() throws {
        let items: [Item] = [
            .workout(Workout(
                uuid: uuid("000000000201"), activityType: 37, start: ts("2025-03-01T06:30:00+05:30"),
                end: ts("2025-03-01T07:10:00+05:30"), durationSeconds: 2400, distanceMeters: 6200,
                activeKcal: 410.5, totalKcal: 455, avgHeartRate: 148, minHeartRate: 101, maxHeartRate: 171,
                met: 9.8, isIndoor: false)),
            .workout(Workout(
                uuid: uuid("000000000202"), activityType: 50, start: ts("2025-03-02T18:00:00+05:30"),
                end: ts("2025-03-02T18:45:00+05:30"), durationSeconds: 2700, activeKcal: 230, isIndoor: true)),
            .workout(Workout(
                uuid: uuid("000000000203"), activityType: 9999, start: ts("2025-03-03T07:00:00+05:30"),
                end: ts("2025-03-03T07:20:00+05:30"), durationSeconds: 1200)),
        ]
        XCTAssertEqual(try roundTrip(envelope(.workouts, 2, items: items)), try fixture("workouts"))
    }

    func testSleepMatchesTheFixture() throws {
        let segments: [(String, String, String, SleepStage)] = [
            ("301", "2025-02-28T23:10:00+05:30", "2025-03-01T00:40:00+05:30", .core),
            ("302", "2025-03-01T00:40:00+05:30", "2025-03-01T01:30:00+05:30", .deep),
            ("303", "2025-03-01T01:30:00+05:30", "2025-03-01T02:15:00+05:30", .rem),
            ("304", "2025-03-01T02:15:00+05:30", "2025-03-01T02:25:00+05:30", .awake),
        ]
        let items = segments.map { Item.sleep(uuid: uuid("000000000\($0.0)"), start: ts($0.1), end: ts($0.2), stage: $0.3) }
        XCTAssertEqual(try roundTrip(envelope(.sleep, 3, items: items)), try fixture("sleep"))
    }

    func testQuantitiesMatchTheFixture() throws {
        let rows: [(String, QuantityMetric, String, Double)] = [
            ("401", .weight, "2025-03-01T07:30:00+05:30", 72.4),
            ("402", .bodyFat, "2025-03-01T07:30:00+05:30", 21.8),
            ("403", .restingHeartRate, "2025-03-01T08:00:00+05:30", 56),
            ("404", .vo2Max, "2025-03-01T09:00:00+05:30", 44.2),
            ("405", .waist, "2025-03-01T07:35:00+05:30", 84),
        ]
        let items = rows.map { Item.quantity(uuid: uuid("000000000\($0.0)"), metric: $0.1, start: ts($0.2), value: $0.3) }
        XCTAssertEqual(try roundTrip(envelope(.quantity, 4, items: items)), try fixture("quantity"))
    }

    func testBloodPressureMatchesTheFixture() throws {
        let items: [Item] = [
            .bloodPressure(uuid: uuid("000000000501"), start: ts("2025-03-01T08:15:00+05:30"), systolic: 118, diastolic: 76),
            .bloodPressure(uuid: uuid("000000000502"), start: ts("2025-03-02T20:40:00+05:30"), systolic: 124, diastolic: 80),
        ]
        XCTAssertEqual(try roundTrip(envelope(.bloodPressure, 5, items: items)), try fixture("blood_pressure"))
    }

    func testDeletedItemCarriesOnlyTheUUID() {
        let item = PayloadEncoder.object(.deleted(uuid: uuid("000000000201")))
        XCTAssertEqual(item as NSDictionary, ["uuid": "00000000-0000-4000-8000-000000000201", "deleted": true] as NSDictionary)
    }

    func testOnlyTheHourlyStreamCarriesAWindow() throws {
        let body = try roundTrip(envelope(.workouts, 2, items: []))
        XCTAssertNil(body["window"])
    }

    func testNoItemEverEncodesAStringBeyondTheContractVocabulary() throws {
        // Free text cannot reach the payload because no model type holds any; spot-check the encoding.
        let body = try roundTrip(envelope(.sleep, 3, items: [.sleep(uuid: uuid("000000000301"), start: ts("2025-03-01T01:00:00+05:30"), end: ts("2025-03-01T02:00:00+05:30"), stage: .rem)]))
        let item = (body["items"] as! [NSDictionary])[0]
        XCTAssertEqual(Set(item.allKeys as! [String]), ["uuid", "start", "end", "stage"])
    }
}

final class TimestampTests: XCTestCase {
    func testFormatsPositiveHalfHourOffsets() {
        XCTAssertEqual(ts("2025-03-01T08:00:00+05:30").iso8601, "2025-03-01T08:00:00+05:30")
    }

    func testFormatsNegativeOffsetsAndKeepsTheInstant() {
        let t = ts("2025-03-01T08:00:00-08:00")
        XCTAssertEqual(t.iso8601, "2025-03-01T08:00:00-08:00")
        XCTAssertEqual(t.date.timeIntervalSince1970, ts("2025-03-01T16:00:00+00:00").date.timeIntervalSince1970)
    }

    func testTakesTheOffsetInEffectAtThatInstant() {
        let newYork = zone("America/New_York")
        XCTAssertEqual(Timestamp(ts("2025-01-15T12:00:00+00:00").date, in: newYork).iso8601, "2025-01-15T07:00:00-05:00")
        XCTAssertEqual(Timestamp(ts("2025-07-15T12:00:00+00:00").date, in: newYork).iso8601, "2025-07-15T08:00:00-04:00")
    }
}
