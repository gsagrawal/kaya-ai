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
    var clock: TestClock!

    override func setUp() {
        store = StateStore(url: temporaryStateURL())
        transport = FakeTransport()
        clock = TestClock()
        let clock = self.clock!
        engine = SyncEngine(
            store: store, transport: transport, appVersion: "0.1.0", zone: tz("Asia/Kolkata"), now: { clock.date })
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

        let second = await engine.run(s, manual: true)  // the server is back (a manual sync skips the wait)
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
        let engine = SyncEngine(store: broken, transport: transport, appVersion: "0.1.0", zone: tz("Asia/Kolkata"))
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
        transport.queue(200, rejected: 2)
        let result = await engine.run(source(items: 3))
        XCTAssertEqual(result, .synced(sent: 3, rejected: 2))
        XCTAssertEqual(store.anchor("workouts"), Data([1]))
        XCTAssertEqual(store.read { $0.rejectedRows["workouts"] }, 2)  // shown on the status screen
    }

    func testRejectedRowsAccumulateAcrossRuns() async {
        let s = source(items: 1)
        s.pages[Data([1])] = SourcePage(items: someItems(1), anchor: Data([2]))
        transport.queue(200, rejected: 2)
        transport.queue(200, rejected: 1)
        _ = await engine.run(s)
        _ = await engine.run(s)
        XCTAssertEqual(store.read { $0.rejectedRows["workouts"] }, 3)
    }

    // MARK: 2xx must name the batch

    func testA2xxThatDoesNotEchoTheBatchIDDoesNotMoveTheAnchor() async {
        transport.queue(200, body: #"{"client_batch_id": "00000000-0000-4000-8000-000000000999", "rejected": 0}"#)
        let result = await engine.run(source(items: 2))
        XCTAssertEqual(result, .failed(code: "response"))
        XCTAssertNil(store.anchor("workouts"))
        XCTAssertEqual(store.read { $0.lastError["workouts"] }, "response")
        XCTAssertNil(store.read { $0.lastSuccess["workouts"] })
    }

    func testA2xxWithAnEmptyOrNonJSONBodyDoesNotMoveTheAnchor() async {
        let s = source(items: 2)
        transport.queue(200, body: "")
        let first = await engine.run(s)
        transport.queue(204, body: "<html>captive portal</html>")
        let second = await engine.run(s)
        XCTAssertEqual(first, .failed(code: "response"))
        XCTAssertEqual(second, .failed(code: "response"))
        XCTAssertNil(store.anchor("workouts"))
    }

    // MARK: Retry state across triggers

    func testAnAutomaticTriggerWaitsOutAnEarlierFailureWithoutSendingOrReading() async {
        let s = source(items: 1)
        transport.queue(503)
        _ = await engine.run(s)
        clock.advance(10)
        let blocked = await engine.run(s)  // e.g. the observer fires 10 s later
        XCTAssertEqual(blocked, .retryLater(seconds: 20))
        XCTAssertEqual(transport.bodies.count, 1)
        XCTAssertEqual(s.requested.count, 1)
        XCTAssertEqual(store.read { $0.lastError["workouts"] }, "server")  // the wait is not a new error
    }

    func testTheWaitSurvivesARestart() async {
        let s = source(items: 1)
        transport.queue(503)
        _ = await engine.run(s)
        let clock = self.clock!
        let restarted = SyncEngine(
            store: StateStore(url: store.url), transport: transport, appVersion: "0.1.0", zone: tz("Asia/Kolkata"),
            now: { clock.date })
        let result = await restarted.run(s)
        XCTAssertEqual(result, .retryLater(seconds: 30))
        XCTAssertEqual(transport.bodies.count, 1)
    }

    func testAfterTheWaitTheNextTriggerSendsAndSuccessClearsTheState() async {
        let s = source(items: 1)
        transport.queue(503)
        _ = await engine.run(s)
        clock.advance(31)
        let result = await engine.run(s)
        XCTAssertEqual(result, .synced(sent: 1, rejected: 0))
        XCTAssertNil(store.read { $0.failures["workouts"] })
        XCTAssertNil(store.read { $0.nextEligible["workouts"] })
    }

    func testTheServerErrorWaitGrowsWithEachConsecutiveFailure() async {
        let s = source(items: 1)
        var waits: [TimeInterval] = []
        for _ in 0..<6 {
            transport.queue(503)
            if case .retryLater(let seconds) = await engine.run(s, manual: true) { waits.append(seconds) }
        }
        XCTAssertEqual(waits, [30, 120, 600, 1800, 3600, 3600])
    }

    func testALongerRetryAfterWinsOverTheBackoffAndBlocksAutomaticTriggers() async {
        let s = source(items: 1)
        transport.queue(429, retryAfter: 1800)
        _ = await engine.run(s)
        clock.advance(1000)
        let blocked = await engine.run(s)
        XCTAssertEqual(blocked, .retryLater(seconds: 800))
        XCTAssertEqual(transport.bodies.count, 1)
    }

    func testAManualSyncIgnoresTheWait() async {
        let s = source(items: 1)
        transport.queue(503)
        _ = await engine.run(s)
        let result = await engine.run(s, manual: true)
        XCTAssertEqual(result, .synced(sent: 1, rejected: 0))
        XCTAssertEqual(transport.bodies.count, 2)
    }

    func testOneSourcesWaitDoesNotBlockAnother() async {
        let a = FakeSource(stream: .workouts), b = FakeSource(stream: .sleep)
        a.pages[nil] = SourcePage(items: someItems(1), anchor: Data([1]))
        b.pages[nil] = SourcePage(items: someItems(1), anchor: Data([1]))
        transport.queue(503)
        _ = await engine.run(a)
        let result = await engine.run(b)
        XCTAssertEqual(result, .synced(sent: 1, rejected: 0))
    }

    // MARK: Backfill

    private func hourlySource(_ window: Window) -> StreamSource {
        let s = FakeSource(stream: .hourly)
        s.pages[nil] = SourcePage(
            items: [.hourlySum(metric: .steps, start: window.from, quantity: 1)], window: window)
        return s
    }

    private func windows(_ n: Int) -> [Window] {
        (0..<n).map { i in
            Window(from: ts("2025-03-0\(i + 1)T00:00:00+05:30"), to: ts("2025-03-0\(i + 2)T00:00:00+05:30"))
        }
    }

    func testAFailedWindowStaysOwedAndTheOthersAreCleared() async {
        let w = windows(3)
        transport.queue(200)
        transport.queue(500)  // window 2 fails; the server asked us to wait, so window 3 is not tried
        let outcome = await engine.backfill(windows: w, source: hourlySource)
        XCTAssertEqual(outcome, SyncEngine.BackfillOutcome(total: 3, remaining: 2, unauthorized: false))
        XCTAssertEqual(store.read { $0.pendingBackfill }, [w[1], w[2]])
        XCTAssertEqual(transport.bodies.count, 2)
    }

    func testTheOwedWindowsSurviveARestartAndTheNextBackfillRetriesOnlyThose() async {
        let w = windows(3)
        transport.queue(200)
        transport.queue(500)
        _ = await engine.backfill(windows: w, source: hourlySource)
        let reloaded = StateStore(url: store.url)
        XCTAssertEqual(reloaded.read { $0.pendingBackfill }, [w[1], w[2]])
        let clock = self.clock!
        let again = SyncEngine(
            store: reloaded, transport: transport, appVersion: "0.1.0", zone: tz("Asia/Kolkata"), now: { clock.date })
        let todo = await again.backfillWindows(now: ts("2025-03-04T12:00:00+05:30").date)
        XCTAssertEqual(todo, [w[1], w[2]])
        let outcome = await again.backfill(windows: todo, source: hourlySource)
        XCTAssertEqual(outcome.remaining, 0)
        XCTAssertEqual(reloaded.read { $0.pendingBackfill }, [])
    }

    func testAWindowWithRejectedRowsStaysOwed() async {
        let w = windows(2)
        transport.queue(200, rejected: 1)
        let outcome = await engine.backfill(windows: w, source: hourlySource)
        XCTAssertEqual(outcome.remaining, 1)
        XCTAssertEqual(store.read { $0.pendingBackfill }, [w[0]])
    }

    func testARejectedTokenKeepsEveryWindowOwed() async {
        transport.queue(401)
        let outcome = await engine.backfill(windows: windows(3), source: hourlySource)
        XCTAssertTrue(outcome.unauthorized)
        XCTAssertEqual(outcome.remaining, 3)
        XCTAssertEqual(transport.bodies.count, 1)
    }

    func testABackfillThatCannotStoreItsOwedListSendsNothingAndReportsIncomplete() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString)/state.json")
        let broken = SyncEngine(
            store: StateStore(url: missing), transport: transport, appVersion: "0.1.0", zone: tz("Asia/Kolkata"))
        let outcome = await broken.backfill(windows: windows(2), source: hourlySource)
        XCTAssertEqual(outcome, SyncEngine.BackfillOutcome(total: 2, remaining: 2, unauthorized: false))
        XCTAssertTrue(transport.bodies.isEmpty)
    }

    func testAPageWithNothingToSendStillAdvancesTheAnchorAndKeepsReading() async {
        let s = FakeSource()
        s.pages[nil] = SourcePage(items: [], anchor: Data([1]), hasMore: true)  // only too-old samples
        s.pages[Data([1])] = SourcePage(items: someItems(2), anchor: Data([2]))
        let result = await engine.run(s)
        XCTAssertEqual(result, .synced(sent: 2, rejected: 0))
        XCTAssertEqual(store.anchor("workouts"), Data([2]))
        XCTAssertEqual(transport.bodies.count, 1)
    }

    func testAnEmptyFinalPageStoresItsAnchorWithoutReportingASync() async {
        let s = FakeSource()
        s.pages[nil] = SourcePage(items: [], anchor: Data([5]))
        let result = await engine.run(s)
        XCTAssertEqual(result, .nothingNew)
        XCTAssertEqual(store.anchor("workouts"), Data([5]))
        XCTAssertNil(store.read { $0.lastSuccess["workouts"] })
        XCTAssertTrue(transport.bodies.isEmpty)
    }

    func testACancelledBackfillKeepsEveryWindowOwed() async {
        let engine = self.engine!
        let w = windows(3)
        let outcome = await Task { () -> SyncEngine.BackfillOutcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return await engine.backfill(windows: w, source: hourlySource)
        }.value
        XCTAssertEqual(outcome.remaining, 3)
        XCTAssertTrue(transport.bodies.isEmpty)
    }

    func testABackfillIgnoresTheWaitLeftByAnEarlierFailure() async {
        let w = windows(1)
        transport.queue(503)
        _ = await engine.run(hourlySource(w[0]))
        let outcome = await engine.backfill(windows: w, source: hourlySource)
        XCTAssertEqual(outcome.remaining, 0)
    }

    func testWindowsOlderThanTheHistoryLimitAreDroppedFromTheOwedList() async throws {
        let old = Window(from: ts("2024-01-01T00:00:00+05:30"), to: ts("2024-01-08T00:00:00+05:30"))
        try store.update { $0.pendingBackfill = [old] }
        let todo = await engine.backfillWindows(now: ts("2025-03-10T12:00:00+05:30").date)
        XCTAssertNotEqual(todo, [old])
        XCTAssertGreaterThan(todo.count, 1)  // the whole history again
    }

    func testAStateFileFromAnOlderBuildStillLoadsWithItsAnchors() throws {
        let url = temporaryStateURL()
        let old = SyncState()
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as! [String: Any]
        for key in ["failures", "nextEligible", "rejectedRows", "pendingBackfill"] { legacy[key] = nil }
        legacy["anchors"] = ["workouts": Data([7]).base64EncodedString()]
        try JSONSerialization.data(withJSONObject: legacy).write(to: url)
        let store = StateStore(url: url)
        XCTAssertEqual(store.anchor("workouts"), Data([7]))
        XCTAssertEqual(store.read { $0.installationID }, old.installationID)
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
