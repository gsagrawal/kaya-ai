import XCTest

@testable import KayaCore

final class StateStoreTests: XCTestCase {
    func testStateSurvivesARestart() throws {
        let url = temporaryStateURL()
        let first = StateStore(url: url)
        try first.update { $0.anchors["workouts"] = Data([1, 2, 3]) }
        let installation = first.read { $0.installationID }

        let second = StateStore(url: url)
        XCTAssertEqual(second.anchor("workouts"), Data([1, 2, 3]))
        XCTAssertEqual(second.read { $0.installationID }, installation)
    }

    func testACorruptFileIsAFirstRunNotACrash() throws {
        let url = temporaryStateURL()
        try Data("not json".utf8).write(to: url)
        let store = StateStore(url: url)
        XCTAssertNil(store.anchor("workouts"))
        try store.update { $0.anchors["workouts"] = Data([9]) }  // and it recovers by overwriting
        XCTAssertEqual(StateStore(url: url).anchor("workouts"), Data([9]))
    }
}

final class SyncEngineTests: XCTestCase {
    var store: StateStore!
    var transport: FakeTransport!
    var engine: SyncEngine!

    override func setUp() {
        store = StateStore(url: temporaryStateURL())
        transport = FakeTransport()
        engine = SyncEngine(store: store, transport: transport, appVersion: "0.1.0", zone: zone("Asia/Kolkata"))
    }

    func source(items: Int, anchor: UInt8 = 1, hasMore: Bool = false, from: Data? = nil) -> FakeSource {
        let s = FakeSource()
        s.pages[from] = SourcePage(items: someItems(items), anchor: Data([anchor]), hasMore: hasMore)
        return s
    }

    func testTheAnchorAdvancesOnlyAfterA2xx() async {
        let s = source(items: 3)
        let result = await engine.run(s)
        XCTAssertEqual(result, .synced(sent: 3, rejected: 0))
        XCTAssertEqual(store.anchor("workouts"), Data([1]))
        XCTAssertEqual(transport.bodies.count, 1)
    }

    func testAServerErrorKeepsTheAnchorAndTheNextRunResendsTheSameData() async {
        let s = source(items: 3)
        transport.queue(503)
        let first = await engine.run(s)
        XCTAssertEqual(first, .retryLater(seconds: 30))
        XCTAssertNil(store.anchor("workouts"))

        let second = await engine.run(s)  // the server is back
        XCTAssertEqual(second, .synced(sent: 3, rejected: 0))
        XCTAssertEqual(s.requested.map { $0.anchor }, [nil, nil])  // read again from the old anchor
        XCTAssertEqual(store.anchor("workouts"), Data([1]))
    }

    func testBeingOfflineIsTreatedLikeAServerError() async {
        transport.responses = [.failure(URLError(.notConnectedToInternet))]
        let result = await engine.run(source(items: 1))
        XCTAssertEqual(result, .retryLater(seconds: 30))
        XCTAssertNil(store.anchor("workouts"))
    }

    func testRetryAfterFromTheServerIsHonoured() async {
        transport.queue(429, retryAfter: 1800)
        let result = await engine.run(source(items: 1))
        XCTAssertEqual(result, .retryLater(seconds: 1800))
    }

    func testARejectedTokenStopsEverythingWithoutRetrying() async {
        transport.queue(401)
        let a = FakeSource(stream: .workouts), b = FakeSource(stream: .sleep)
        a.pages[nil] = SourcePage(items: someItems(1), anchor: Data([1]))
        b.pages[nil] = SourcePage(items: someItems(1), anchor: Data([1]))
        let results = await engine.run([a, b])
        XCTAssertEqual(results, ["workouts": .unauthorized])
        XCTAssertEqual(transport.bodies.count, 1)
        XCTAssertEqual(store.read { $0.lastError["workouts"] }, "unauthorized")
    }

    func testATooLargeBatchIsHalvedOnceAndRetried() async {
        let s = FakeSource()
        s.pages[nil] = SourcePage(items: someItems(10), anchor: Data([1]))
        transport.queue(413)
        let result = await engine.run(s)
        XCTAssertEqual(s.requested.map { $0.limit }, [2000, 1000])
        XCTAssertEqual(result, .synced(sent: 10, rejected: 0))
    }

    func testAStreamThatStaysTooLargeFailsWithoutBlockingTheOthers() async {
        transport.queue(413)
        transport.queue(413)
        let big = FakeSource(stream: .workouts), other = FakeSource(stream: .sleep)
        big.pages[nil] = SourcePage(items: someItems(2), anchor: Data([1]))
        other.pages[nil] = SourcePage(items: someItems(1), anchor: Data([7]))
        let results = await engine.run([big, other])
        XCTAssertEqual(results["workouts"], .failed(code: "rejected"))
        XCTAssertEqual(results["sleep"], .synced(sent: 1, rejected: 0))
        XCTAssertNil(store.anchor("workouts"))
        XCTAssertEqual(store.anchor("sleep"), Data([7]))
    }

    func testALockedPhoneIsWaitingNotAnError() async {
        let s = FakeSource()
        s.error = SourceError.deviceLocked
        let result = await engine.run(s)
        XCTAssertEqual(result, .waitingForUnlock)
        XCTAssertTrue(transport.bodies.isEmpty)
    }

    func testALockedPhoneRecordsNoErrorAndClearsAnEarlierOne() async throws {
        try store.update { $0.lastError["workouts"] = "server" }
        let s = FakeSource()
        s.error = SourceError.deviceLocked
        _ = await engine.run(s)
        XCTAssertNil(store.read { $0.lastError["workouts"] })
    }

    func testAReadCutShortByCancellationIsNotARecordedFailure() async {
        let s = FakeSource()
        s.error = CancellationError()
        let result = await engine.run(s)
        XCTAssertEqual(result, .failed(code: "cancelled"))
        XCTAssertNil(store.read { $0.lastError["workouts"] })
    }

    func testACheckpointThatCannotBeStoredStopsTheSourceAndIsNotReportedAsSynced() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString)/state.json")
        let broken = StateStore(url: missing)  // its folder does not exist, so every write fails
        let engine = SyncEngine(store: broken, transport: transport, appVersion: "0.1.0", zone: zone("Asia/Kolkata"))
        let result = await engine.run(source(items: 3, hasMore: true))
        XCTAssertEqual(result, .failed(code: "checkpoint"))
        XCTAssertNil(broken.anchor("workouts"))
        XCTAssertEqual(transport.bodies.count, 1)  // it stopped instead of paging on
    }

    func testACancelledRunSendsNothing() async {
        let s = source(items: 3)
        let engine = self.engine!
        let result = await Task { () -> StreamResult in
            withUnsafeCurrentTask { $0?.cancel() }
            return await engine.run(s)
        }.value
        XCTAssertEqual(result, .failed(code: "cancelled"))
        XCTAssertTrue(transport.bodies.isEmpty)
        XCTAssertTrue(s.requested.isEmpty)
    }

    func testNothingNewSendsNothing() async {
        let result = await engine.run(FakeSource())
        XCTAssertEqual(result, .nothingNew)
        XCTAssertTrue(transport.bodies.isEmpty)
    }

    func testAllPagesAreDrainedAndEachAnchorIsStoredAfterItsOwnAcknowledgement() async {
        let s = FakeSource()
        s.pages[nil] = SourcePage(items: someItems(2), anchor: Data([1]), hasMore: true)
        s.pages[Data([1])] = SourcePage(items: someItems(2), anchor: Data([2]), hasMore: true)
        s.pages[Data([2])] = SourcePage(items: someItems(1), anchor: Data([3]), hasMore: false)
        let result = await engine.run(s)
        XCTAssertEqual(result, .synced(sent: 5, rejected: 0))
        XCTAssertEqual(store.anchor("workouts"), Data([3]))
        XCTAssertEqual(transport.bodies.count, 3)
    }

    func testAFailureMidWayKeepsTheLastAcknowledgedAnchor() async {
        let s = FakeSource()
        s.pages[nil] = SourcePage(items: someItems(2), anchor: Data([1]), hasMore: true)
        s.pages[Data([1])] = SourcePage(items: someItems(2), anchor: Data([2]))
        transport.queue(200)
        transport.queue(500)
        let result = await engine.run(s)
        XCTAssertEqual(result, .retryLater(seconds: 30))
        XCTAssertEqual(store.anchor("workouts"), Data([1]))
    }

    func testRejectedItemsInA200AreCountedButTheAnchorStillAdvances() async {
        transport.queue(200, body: #"{"rejected": 2, "received": 3}"#)
        let result = await engine.run(source(items: 3))
        XCTAssertEqual(result, .synced(sent: 3, rejected: 2))
        XCTAssertEqual(store.anchor("workouts"), Data([1]))
    }

    func testTheHourlyStreamSendsItsWindowAndKeepsNoAnchor() async throws {
        let window = Window(from: ts("2025-03-01T08:00:00+05:30"), to: ts("2025-03-01T11:00:00+05:30"))
        let s = FakeSource(stream: .hourly)
        s.pages[nil] = SourcePage(
            items: [.hourlySum(metric: .steps, start: ts("2025-03-01T08:00:00+05:30"), quantity: 10)], window: window)
        _ = await engine.run(s)
        let body = try JSONSerialization.jsonObject(with: transport.bodies[0]) as! [String: Any]
        XCTAssertEqual((body["window"] as! [String: String])["from"], "2025-03-01T08:00:00+05:30")
        XCTAssertNil(store.anchor("hourly"))
    }

    func testTheBatchEnvelopeCarriesTheStoredInstallationIDAndAFreshBatchID() async throws {
        let s = source(items: 1)
        s.pages[Data([1])] = SourcePage(items: someItems(1), anchor: Data([2]))
        _ = await engine.run(s)
        _ = await engine.run(s)
        let bodies = try transport.bodies.map { try JSONSerialization.jsonObject(with: $0) as! [String: Any] }
        XCTAssertEqual(bodies[0]["installation_id"] as? String, store.read { $0.installationID.uuidString.lowercased() })
        XCTAssertNotEqual(bodies[0]["client_batch_id"] as? String, bodies[1]["client_batch_id"] as? String)
        XCTAssertEqual(bodies[0]["schema"] as? String, "kaya.v1")
    }

    func testTodaysCountsAndLastSuccessAreRecorded() async {
        _ = await engine.run(source(items: 4))
        XCTAssertEqual(store.read { $0.itemsSentToday["workouts"] }, 4)
        XCTAssertNotNil(store.read { $0.lastSuccess["workouts"] })
        XCTAssertNil(store.read { $0.lastError["workouts"] })
    }
}
