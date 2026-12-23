import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class WidgetRuntimeTests: ServiceTestCase {
    private let time = TestClock()
    private var owner: ProjectionIdentity { Fixture.session().vehicleIdentity! }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try store.seed(Fixture.session())
        try observe(trunk: false, sentinel: false)
    }

    private func observe(trunk: Bool?, sentinel: Bool?) throws {
        let stamp = time.now.gwmMilliseconds
        let sample = VehicleSnapshot(capturedAtMs: stamp, locked: true, trunkOpen: trunk, sentinelOn: sentinel)
        try ledger.update(identity: owner, nowMs: stamp) { state, _ in
            ProjectionBuilder.merge(sample, into: &state, identity: owner, nowMs: stamp)
        }
    }

    private func runtime(_ mock: MockTransport, role: AppBootstrap.Role = .widget, controls: Bool = true) async throws -> VehicleRuntime {
        let config = try RuntimeConfiguration([
            "GWMGroupID": "fixture", "GWMBusinessKey": "fixture", "GWMBusinessSecret": "fixture",
            "GWMControlCredential": controls ? "synthetic" : ""
        ])
        let clock = time
        return try await AppBootstrap.prepare(role, config: config, db: store.db, transport: mock, clock: { clock.now })
    }

    private func action(_ command: VehicleCommand, from widget: VehicleRuntime) async throws -> WidgetAction {
        let snapshot = try await widget.widgetSnapshot(allowDueReadback: false)
        XCTAssertEqual(snapshot.actions.count, 5)
        let action = try XCTUnwrap(snapshot.actions.first { $0.command == command })
        XCTAssertFalse(action.binding.contains(Fixture.vin))
        return action
    }

    func testUnsentRetiredUnlockDoesNotOverrideMeasurementOrBlockAnAuthenticatedTap() async throws {
        let queued = try Fixture.storedDoor(.unlock)
        var state = try ledger.load()
        state.entries = [queued]
        try store.db.save(state, to: CommandLedgerStore.fileName)
        let mock = MockTransport { request in
            XCTAssertEqual(request.url?.lastPathComponent, "sendCmd")
            return (200, #"{"code":0}"#)
        }
        let widget = try await runtime(mock)
        let card = try await widget.widgetSnapshot(allowDueReadback: true)
        XCTAssertEqual(card.projection?.displayLocked(), true)
        XCTAssertEqual(card.projection?.doorControl?.phase, .cancelled)
        XCTAssertNil(card.projection?.nextConfirmationAtMs)
        let app = try await runtime(mock, role: .app)
        let screen = try await app.observations.current()
        XCTAssertEqual(screen.projection?.displayLocked(), true)
        let before = await mock.count()
        XCTAssertEqual(before, 0)

        let button = try XCTUnwrap(card.actions.first { $0.command == .unlock })
        let result = try await widget.performWidget(button, authenticated: true)
        XCTAssertEqual(result.status, .accepted)
        let entries = try ledger.load().entries
        XCTAssertEqual(entries.map(\.id), [queued.id, button.id.uuidString])
        XCTAssertEqual(entries.first?.phase, .cancelled)
        XCTAssertNil(entries.first?.sentAtMs)
        XCTAssertEqual(entries.last?.source, .widget)
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(sends, 1)
    }

    func testSentRetiredUnlockRemainsExclusiveUntilReadbackAndIsNeverReplayed() async throws {
        var sent = try Fixture.storedDoor(.unlock)
        sent.phase = .accepted
        sent.sentAtMs = sent.createdAtMs
        sent.receiptAtMs = sent.createdAtMs
        sent.confirmDueAtMs = sent.createdAtMs + 3_000
        var state = try ledger.load()
        state.entries = [sent]
        state.lastStartMs = sent.sentAtMs
        try store.db.save(state, to: CommandLedgerStore.fileName)
        let mock = MockTransport { request in
            if request.url?.lastPathComponent == "getLastStatus" {
                XCTAssertEqual(request.httpMethod, "GET")
                return (200, #"{"code":0,"data":{"acquisitionTime":1760000002000,"mainDrveDoorLockSts":1}}"#)
            }
            XCTAssertEqual(request.url?.lastPathComponent, "sendCmd")
            return (200, #"{"code":0}"#)
        }
        let app = try await runtime(mock, role: .app)
        let widget = try await runtime(mock)
        time.advance(3) // The send interval has elapsed, but the previous lock operation is still open.
        let conflict = try await app.perform(.lock, for: owner)
        XCTAssertEqual(conflict.status, .busy)
        let card = try await widget.widgetSnapshot(allowDueReadback: true)
        XCTAssertEqual(card.projection?.doorControl?.phase, .confirmed)
        XCTAssertEqual(card.projection?.locked, false)
        _ = try await app.service.restore()
        let reads = await mock.count("getLastStatus")
        let replays = await mock.count("sendCmd")
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(replays, 0)

        let result = try await app.perform(.lock, for: owner)
        XCTAssertEqual(result.status, .accepted)
        XCTAssertEqual(try ledger.load().entries.last?.source, .app)
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(sends, 1)
    }

    func testAuthenticationMissingControlAndInvalidBindingsMakeNoRequests() async throws {
        let mock = MockTransport { _ in XCTFail("No network"); return (500, "") }
        let widget = try await runtime(mock)
        let readOnly = try await runtime(mock, controls: false)
        let view = try await readOnly.widgetSnapshot(allowDueReadback: true)
        XCTAssertEqual(view.state, .controlUnavailable)
        XCTAssertTrue(view.actions.isEmpty)
        let trunk = try await action(.openTrunk, from: widget)
        let guardAction = try await action(.enableSentinel, from: widget)
        let lock = try await action(.unlock, from: widget)
        let forbidden = try await widget.performWidget(lock, authenticated: false)
        let unavailable = try await readOnly.performWidget(lock, authenticated: true)
        XCTAssertEqual(forbidden.status, .cancelled)
        XCTAssertEqual(unavailable.status, .cancelled)
        time.advance(1)
        try observe(trunk: true, sentinel: true)
        time.advance(1)
        try observe(trunk: false, sentinel: false)
        for old in [trunk, guardAction] {
            let result = try await widget.performWidget(old, authenticated: true)
            XCTAssertEqual(result.status, .cancelled)
        }
        try store.seed(Fixture.session(epoch: "second", vin: Fixture.otherVIN))
        let other = try await widget.performWidget(lock, authenticated: true)
        XCTAssertEqual(other.status, .cancelled)
        let count = await mock.count()
        XCTAssertEqual(count, 0)
    }

    func testRepeatedHourOldSampleKeepsAllFiveActionsAndOriginalTime() async throws {
        let mock = MockTransport { request in
            if request.httpMethod == "GET" {
                return (200, #"""
                {"code":"000000","data":{"acquisitionTime":1760000000000,"mileage":35017,
                "evContnsDistance":126,"preMileage":136,"powerBatteryPercent":70,"remainOil":11,"cbnTemp":17,
                "mainDrveDoorLockSts":0,"backDoorSts":0,"sentinelModests":0,"engineSts":0,
                "airConditionSts":1,"frontFrost":0,"backFrost":0}}
                """#)
            }
            return (200, #"{"code":0}"#)
        }
        let widget = try await runtime(mock)
        time.advance(3600)
        let snapshot = try await widget.readForWidgetProvider(timeline: true)
        XCTAssertEqual(snapshot.state, .stale)
        XCTAssertEqual(snapshot.projection?.sampleAtMs, Fixture.now.gwmMilliseconds)
        XCTAssertEqual(snapshot.projection?.lastFetchAtMs, time.now.gwmMilliseconds)
        XCTAssertNil(snapshot.statusText)
        let clock = time
        let log = DiagnosticsLog(layout: layout, now: { clock.now })
        let report = try XCTUnwrap(log.report().latestStatus)
        XCTAssertEqual(report.code, "000000")
        XCTAssertEqual(report.status?.age, .hourOrMore)
        XCTAssertEqual(report.status?.outcome, .repeated)
        XCTAssertEqual(report.status?.present?.count, 13)
        XCTAssertEqual(snapshot.actions.map(\.command), [.unlock, .lock, .find, .openTrunk, .enableSentinel])
        let button = try XCTUnwrap(snapshot.actions.first { $0.command == .openTrunk })
        let result = try await widget.performWidget(button, authenticated: true)
        XCTAssertEqual(result.status, .accepted)
        let reads = await mock.count("getLastStatus")
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(sends, 1)
    }

    func testFirstCardHasThreeExplicitActionsAndNoFabricatedObservation() async throws {
        try store.seed(Fixture.session(epoch: "new", vin: Fixture.otherVIN))
        let mock = MockTransport { request in
            XCTAssertEqual(request.url?.lastPathComponent, "sendCmd")
            return (200, #"{"code":0}"#)
        }
        let widget = try await runtime(mock)
        let snapshot = try await widget.readForWidgetProvider(timeline: false)
        XCTAssertEqual(snapshot.state, .noData)
        XCTAssertEqual(snapshot.actions.map(\.command), [.unlock, .lock, .find])
        XCTAssertEqual(snapshot.controls.count, 5)
        XCTAssertNil(snapshot.projection?.sampleAtMs)
        let button = try XCTUnwrap(snapshot.actions.first)
        let cancelled = try await widget.performWidget(button, authenticated: false)
        XCTAssertEqual(cancelled.status, .cancelled)
        let sent = try await widget.performWidget(button, authenticated: true)
        XCTAssertEqual(sent.status, .accepted)
        let replay = try await widget.performWidget(button, authenticated: true)
        XCTAssertEqual(replay.status, .cancelled)
        XCTAssertNil(try ledger.load().observed)
        let calls = await mock.count()
        XCTAssertEqual(calls, 1)
    }

    func testOldPresentationStartsClockAtTapAndRedeliverySendsOnce() async throws {
        let mock = MockTransport { _ in (200, #"{"code":0}"#) }
        let first = try await runtime(mock)
        let button = try await action(.find, from: first)
        time.advance(90)
        let second = try await runtime(mock)
        async let a = first.performWidget(button, authenticated: true)
        async let b = second.performWidget(button, authenticated: true)
        let outcomes = try await [a, b]
        XCTAssertEqual(outcomes.filter { $0.status == .accepted }.count, 1)
        let entry = try XCTUnwrap(ledger.load().entries.first)
        XCTAssertEqual(entry.createdAtMs, time.now.gwmMilliseconds)
        XCTAssertEqual(entry.id, button.id.uuidString)
        time.advance(65)
        try ledger.update(identity: owner, nowMs: time.now.gwmMilliseconds) { state, _ in state.entries = [] }
        let replay = try await second.performWidget(button, authenticated: true)
        XCTAssertEqual(replay.status, .cancelled)
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(sends, 1)
    }

    func testSentinelConfirmationIsSharedWithForegroundRefresh() async throws {
        let entered = TestLatch(), release = TestLatch()
        let mock = MockTransport { request in
            if request.httpMethod == "GET" {
                await entered.signal()
                await release.wait()
                return (200, #"{"code":0,"data":{"acquisitionTime":1760000002000,"sentinelModests":1}}"#)
            }
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            XCTAssertTrue(body.contains(#""0x20":{"sentinelMode":{"operationType":"1"}}"#))
            return (200, #"{"code":0}"#)
        }
        let widget = try await runtime(mock)
        let app = try await runtime(mock, role: .app)
        let button = try await action(.enableSentinel, from: widget)
        let result = try await widget.performWidget(button, authenticated: true)
        XCTAssertEqual(result.status, .accepted)
        time.advance(3)
        let preview = try await widget.widgetSnapshot(allowDueReadback: false)
        XCTAssertEqual(preview.projection?.sentinelOn, false)
        XCTAssertEqual(preview.projection?.displaySentinelOn(), true)
        XCTAssertTrue(preview.controls[4].active)
        XCTAssertEqual(preview.controls[4].title, "关哨兵")
        XCTAssertNil(preview.statusText)
        let before = await mock.count("getLastStatus")
        XCTAssertEqual(before, 0)
        async let refresh = app.service.refresh()
        await entered.wait()
        let concurrent = try await widget.readForWidgetProvider(timeline: true)
        XCTAssertEqual(concurrent.projection?.nextConfirmationAtMs, time.now.gwmMilliseconds + 8_000)
        await release.signal()
        let refreshed = try await refresh
        XCTAssertEqual(refreshed.sentinelControl?.phase, .confirmed)
        let after = try await widget.widgetSnapshot(allowDueReadback: true)
        XCTAssertNil(after.projection?.nextConfirmationAtMs)
        XCTAssertEqual(after.projection?.sentinelOn, true)
        XCTAssertEqual(after.projection?.lastFetchAtMs, time.now.gwmMilliseconds)
        XCTAssertEqual(after.projection?.fetchLabel, refreshed.fetchLabel)
        XCTAssertTrue(after.controls[4].active)
        XCTAssertTrue(after.actions.contains { $0.command == .disableSentinel })
        let queries = await mock.count("getLastStatus")
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(queries, 1)
        XCTAssertEqual(sends, 1)
    }

    func testAppAndWidgetCannotDispatchToSameResourceInFlight() async throws {
        let entered = TestLatch(), release = TestLatch()
        let mock = MockTransport { _ in
            await entered.signal()
            await release.wait()
            return (200, #"{"code":0}"#)
        }
        let widget = try await runtime(mock)
        let app = try await runtime(mock, role: .app)
        let action = try await action(.openTrunk, from: widget)
        async let first = widget.performWidget(action, authenticated: true)
        await entered.wait()
        let second = try await app.perform(.openTrunk, for: owner)
        await release.signal()
        let receipt = try await first
        XCTAssertEqual(receipt.status, .accepted)
        XCTAssertNotEqual(second.status, .accepted)
        let calls = await mock.count()
        XCTAssertEqual(calls, 1)
    }

    private func cachePosition() throws {
        let stamp = time.now.gwmMilliseconds
        try ledger.update(identity: owner, nowMs: stamp) { state, _ in
            ProjectionBuilder.merge(.init(capturedAtMs: stamp, latitude: 30, longitude: 120),
                                    into: &state, identity: owner, nowMs: stamp)
            state.lastStatusAttemptAtMs = stamp
        }
    }

    func testTimelineGeocodesNewFixThenReusesItWithoutAnotherGET() async throws {
        let mock = MockTransport { request in
            XCTAssertEqual(request.url?.lastPathComponent, "getLastStatus")
            return (200, #"{"code":0,"data":{"acquisitionTime":1760000000000,"latitude":30,"longitude":120,"gpsSwitchOn":true,"backDoorSts":0}}"#)
        }
        let widget = try await runtime(mock)
        let fresh = try await widget.readForWidgetProvider(timeline: true) { place in
            XCTAssertEqual(place.latitude, 30)
            XCTAssertEqual(place.longitude, 120)
            XCTAssertEqual(place.locale, "zh-CN")
            return "  地下停车场  "
        }
        XCTAssertEqual(fresh.projection?.widgetAddress, "地下停车场")
        let app = try await widget.observations.current()
        XCTAssertEqual(app.projection?.address, "地下停车场")
        let again = try await widget.readForWidgetProvider(timeline: true) { _ in
            XCTFail("Resolved point should not need another map request"); return nil
        }
        XCTAssertEqual(again.projection?.widgetAddress, "地下停车场")
        let calls = await mock.count()
        XCTAssertEqual(calls, 1)
    }

    func testCachedAddressFailureBacksOffWithoutChangingStatusOrVersion() async throws {
        try cachePosition()
        let before = try ledger.load()
        let mock = MockTransport { _ in XCTFail("GET during cooldown"); return (500, "") }
        let widget = try await runtime(mock)
        let unexpected: AddressLookup = { _ in XCTFail("Unexpected geocode"); return nil }
        let local = try await widget.readForWidgetProvider(timeline: false, geocode: unexpected)
        XCTAssertEqual(local.projection?.widgetAddress, "地址待更新")
        _ = try await widget.readForWidgetProvider(timeline: true, started: time.now.addingTimeInterval(-8), geocode: unexpected)
        let failed = try await widget.readForWidgetProvider(timeline: true) { _ in throw URLError(.notConnectedToInternet) }
        XCTAssertNil(failed.projection?.address)
        XCTAssertNotEqual(failed.projection?.refreshFailed, true)
        time.advance(59)
        let other = try await runtime(mock)
        _ = try await other.readForWidgetProvider(timeline: true, geocode: unexpected)
        XCTAssertEqual(try ledger.load(), before)
        time.advance(1)
        let retry = try await other.readForWidgetProvider(timeline: true) { _ in "补查成功" }
        XCTAssertEqual(retry.projection?.widgetAddress, "补查成功")
        XCTAssertEqual(retry.projection?.lastFetchAtMs, before.observed?.lastFetchAtMs)
        let calls = await mock.count()
        XCTAssertEqual(calls, 0)
    }

    func testAddressRetryUsesActualLookupPointNotOldAreaEdge() async throws {
        try cachePosition()
        let widget = try await runtime(MockTransport { _ in XCTFail("Unexpected GET"); return (500, "") })
        _ = try await widget.readForWidgetProvider(timeline: true) { _ in nil }
        let db = ledger, id = owner, clock = time
        @Sendable func drift(_ lat: Double) throws {
            let stamp = clock.now.gwmMilliseconds
            try db.update(identity: id, nowMs: stamp) { state, _ in
                ProjectionBuilder.merge(.init(capturedAtMs: stamp, latitude: lat, longitude: 120),
                                        into: &state, identity: id, nowMs: stamp)
            }
        }
        clock.advance(60)
        try drift(30.00026)
        let card = try await widget.readForWidgetProvider(timeline: true) { place in
            XCTAssertEqual(place.latitude, 30.00026)
            clock.advance(1)
            try drift(30.00028)
            return "新解析点"
        }
        XCTAssertEqual(card.projection?.widgetAddress, "新解析点")
        XCTAssertEqual(try db.load().addressAnchor?.point.latitude, 30.00026)
        XCTAssertEqual(try db.load().snapshot?.latitude, 30.00028)
    }

    func testAddressLookupSharesOneClaimWithAppAndOtherWidgets() async throws {
        try cachePosition()
        let mock = MockTransport { _ in XCTFail("Unexpected GET"); return (500, "") }
        let widget = try await runtime(mock), second = try await runtime(mock)
        let app = VehicleObservationService(layout: layout, clock: { Fixture.now })
        let screen = try await app.current()
        let entered = TestLatch(), release = TestLatch()
        async let first = widget.readForWidgetProvider(timeline: true) { _ in
            await entered.signal()
            await release.wait()
            return "先到的请求"
        }
        await entered.wait()
        let duplicate: AddressLookup = { _ in XCTFail("Duplicate map request"); return nil }
        let joined = try await app.resolveAddress(identity: owner, expected: VehiclePlace(screen), geocode: duplicate)
        XCTAssertNil(joined)
        let concurrent = try await second.readForWidgetProvider(timeline: true, geocode: duplicate)
        XCTAssertEqual(concurrent.projection?.widgetAddress, "地址待更新")
        await release.signal()
        let result = try await first
        XCTAssertEqual(result.projection?.widgetAddress, "先到的请求")
    }

    func testTimelineAddressTimeoutCancelsWorkAndKeepsCachedStatus() async throws {
        try cachePosition()
        let widget = try await runtime(MockTransport { _ in XCTFail("Unexpected GET"); return (500, "") })
        let cancelled = TestLatch()
        let started = ContinuousClock.now
        let result = try await widget.readForWidgetProvider(timeline: true, started: time.now.addingTimeInterval(-7.6)) { _ in
            do { try await Task.sleep(for: .seconds(4)) } catch { await cancelled.signal() }
            return "迟到的结果"
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(2))
        await cancelled.wait()
        XCTAssertNotEqual(result.projection?.refreshFailed, true)
        XCTAssertEqual(result.projection?.locked, true)
        XCTAssertNil(try ledger.load().observed?.address)
    }

    func testCancelledAppAddressCanBeTakenOverByTimeline() async throws {
        try cachePosition()
        let entered = TestLatch(), id = owner
        let widget = try await runtime(MockTransport { _ in XCTFail("Unexpected GET"); return (500, "") })
        let app = VehicleObservationService(layout: layout, clock: { Fixture.now })
        let task = Task {
            try await app.resolveAddress(identity: id) { _ in
                await entered.signal()
                try await Task.sleep(for: .seconds(4))
                return "不应写入"
            }
        }
        await entered.wait()
        task.cancel()
        let card = try await widget.readForWidgetProvider(timeline: true) { _ in "小组件已恢复" }
        XCTAssertEqual(card.projection?.address, "小组件已恢复")
        _ = await task.result
        XCTAssertEqual(try ledger.load().observed?.address, "小组件已恢复")
    }

    func testLateGeocodeAfterGPSCycleSwitchAndLogoutIsDiscarded() async throws {
        try cachePosition()
        let widget = try await runtime(MockTransport { _ in XCTFail("Unexpected GET"); return (500, "") })
        let db = ledger, id = owner, clock = time
        let reset = try await widget.readForWidgetProvider(timeline: true) { _ in
            clock.advance(1)
            let now = clock.now.gwmMilliseconds
            try db.update(identity: id, nowMs: now) { state, _ in
                ProjectionBuilder.merge(.init(capturedAtMs: now - 1, gpsEnabled: false), into: &state, identity: id, nowMs: now)
                ProjectionBuilder.merge(.init(capturedAtMs: now, latitude: 30, longitude: 120), into: &state, identity: id, nowMs: now)
            }
            return "关闭前的地址"
        }
        XCTAssertNil(reset.projection?.address)
        let lifecycle = SessionIdentityService(store: store)
        let switched = try await widget.readForWidgetProvider(timeline: true) { _ in
            try await lifecycle.switchActiveVIN(to: Fixture.otherVIN, expectedEpoch: "first")
            return "上一辆车"
        }
        XCTAssertEqual(switched.projection?.identity.vin, Fixture.otherVIN)
        XCTAssertNil(switched.projection?.address)
        try store.seed(Fixture.session())
        try cachePosition()
        let loggedOut = try await widget.readForWidgetProvider(timeline: true) { _ in
            try await lifecycle.signOut()
            return "上一账号"
        }
        XCTAssertEqual(loggedOut.state, .signedOut)
        XCTAssertNil(loggedOut.projection)
    }

    func testTimelineAttemptIntervalIncludesFailuresAndRecoversWithoutChangingVehicleTime() async throws {
        let clock = time
        let mock = MockTransport { request in
            XCTAssertEqual(request.url?.lastPathComponent, "getLastStatus")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertLessThanOrEqual(request.timeoutInterval, 8)
            let elapsed = clock.now.timeIntervalSince(Fixture.now)
            if elapsed == 0 { return (429, "") }
            if elapsed == 900 { throw URLError(.timedOut) }
            return (200, #"{"code":0,"data":{"acquisitionTime":1760000000000,"backDoorSts":0}}"#)
        }
        let widget = try await runtime(mock)
        _ = try await widget.readForWidgetProvider(timeline: false)
        XCTAssertNil(try ledger.load().lastStatusAttemptAtMs)
        let limited = try await widget.readForWidgetProvider(timeline: true)
        XCTAssertEqual(limited.actions.count, 5)
        XCTAssertEqual(limited.projection?.refreshFailed, true)
        XCTAssertEqual(limited.projection?.lastFetchAtMs, Fixture.now.gwmMilliseconds)
        XCTAssertEqual(try ledger.load().lastStatusOutcome, .rateLimited)
        for step in [0, 899, 1, 899, 1] {
            clock.advance(TimeInterval(step))
            _ = try await widget.readForWidgetProvider(timeline: true)
            let calls = await mock.count()
            XCTAssertEqual(calls, 1 + Int(clock.now.timeIntervalSince(Fixture.now)) / 900)
        }
        let state = try ledger.load()
        XCTAssertNil(state.lastRead)
        XCTAssertNotEqual(state.refreshFailed, true)
        XCTAssertEqual(state.lastStatusOutcome, .repeated)
        XCTAssertEqual(state.lastStatusAttemptAtMs, clock.now.gwmMilliseconds)
        XCTAssertEqual(state.observed?.sampleAtMs, Fixture.now.gwmMilliseconds)
        XCTAssertEqual(state.observed?.lastFetchAtMs, clock.now.gwmMilliseconds)
        let log = DiagnosticsLog(layout: layout, now: { clock.now })
        let report = try log.report()
        XCTAssertEqual(report.attempts, 3)
        XCTAssertEqual(report.latestStatus?.source, "widgetTimeline")
        XCTAssertEqual(report.latestStatus?.status?.age, .fiveToSixtyMinutes)
        XCTAssertEqual(report.latestStatus?.status?.outcome, .repeated)
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(sends, 0)
    }

    func testConcurrentWidgetTimelineAndRecentAppQueryDoNotDuplicateGET() async throws {
        let entered = TestLatch(), release = TestLatch()
        let mock = MockTransport { request in
            XCTAssertEqual(request.httpMethod, "GET")
            await entered.signal()
            await release.wait()
            return (200, #"{"code":0,"data":{"acquisitionTime":1760000000000,"backDoorSts":0}}"#)
        }
        let one = try await runtime(mock), two = try await runtime(mock)
        async let first = one.readForWidgetProvider(timeline: true)
        await entered.wait()
        let other = try await two.readForWidgetProvider(timeline: true)
        XCTAssertEqual(other.actions.count, 5)
        await release.signal()
        _ = try await first
        let app = try await runtime(mock, role: .app)
        time.advance(899)
        _ = try await app.service.refresh()
        time.advance(1)
        _ = try await one.readForWidgetProvider(timeline: true)
        let calls = await mock.count()
        XCTAssertEqual(calls, 2)
    }

    func testTimelineConfirmationTakesPriorityOverRoutineCooldown() async throws {
        let clock = time
        let mock = MockTransport { request in
            if request.httpMethod == "POST" { return (200, #"{"code":0}"#) }
            let stamp = clock.now.gwmMilliseconds
            let on = stamp > Fixture.now.gwmMilliseconds ? 1 : 0
            return (200, #"{"code":0,"data":{"acquisitionTime":\#(stamp),"sentinelModests":\#(on)}}"#)
        }
        let widget = try await runtime(mock)
        let card = try await widget.readForWidgetProvider(timeline: true)
        let action = try XCTUnwrap(card.actions.first { $0.command == .enableSentinel })
        let outcome = try await widget.performWidget(action, authenticated: true)
        XCTAssertEqual(outcome.status, .accepted)
        clock.advance(3)
        _ = try await widget.readForWidgetProvider(timeline: false)
        let prior = await mock.count("getLastStatus")
        XCTAssertEqual(prior, 1)
        let result = try await widget.readForWidgetProvider(timeline: true)
        XCTAssertEqual(result.projection?.sentinelControl?.phase, .confirmed)
        XCTAssertEqual(result.projection?.sentinelOn, true)
        _ = try await widget.readForWidgetProvider(timeline: true)
        let reads = await mock.count("getLastStatus")
        XCTAssertEqual(reads, 2)
        let log = DiagnosticsLog(layout: layout, now: { clock.now })
        XCTAssertEqual(try log.report().latestStatus?.kind, "readReturned")
    }

    func testExpiredAccessDoesNotRenewOrDiscardCachedWidget() async throws {
        var expired = Fixture.session()
        expired.accessTokenExpiresAt = Int64(time.now.timeIntervalSince1970)
        try store.seed(expired)
        let mock = MockTransport { _ in XCTFail("No renewal"); return (500, "") }
        let widget = try await runtime(mock)
        let view = try await widget.readForWidgetProvider(timeline: true)
        XCTAssertEqual(view.projection?.locked, true)
        XCTAssertNil(try ledger.load().lastStatusAttemptAtMs)
        let calls = await mock.count()
        XCTAssertEqual(calls, 0)
    }

    func testFirstQueryFailureKeepsExplicitActionsAndIsVisibleToTheAppAndPreview() async throws {
        try store.seed(Fixture.session(epoch: "next", vin: Fixture.otherVIN))
        let mock = MockTransport { request in
            XCTAssertEqual(request.httpMethod, "GET")
            return (503, "")
        }
        let widget = try await runtime(mock)
        let card = try await widget.readForWidgetProvider(timeline: true)
        let screen = try await widget.observations.current()
        let id = try XCTUnwrap(store.load()?.vehicleIdentity)
        let preview = WidgetSnapshot.preview(screen, for: id, artwork: nil, at: time.now)
        XCTAssertEqual(card.statusText, "刷新失败")
        XCTAssertEqual(card.projection?.fetchLabel, "暂无车况")
        XCTAssertNil(card.projection?.lastFetchAtMs)
        XCTAssertEqual(card.statusText, preview.statusText)
        XCTAssertEqual(card.controls.compactMap(\.action).map(\.command), [.unlock, .lock, .find])
        XCTAssertTrue(preview.actions.isEmpty)
        XCTAssertTrue(screen.projection?.refreshFailed == true)
        XCTAssertNil(screen.projection?.sampleAtMs)
        XCTAssertNil(try ledger.load().observed)
        let calls = await mock.count()
        XCTAssertEqual(calls, 1)
    }

    func testLateResponseNeverExposesPreviousVehicleAfterSwitchOrLogout() async throws {
        let lifecycle = SessionIdentityService(store: store)
        let mock = MockTransport { _ in
            try await lifecycle.switchActiveVIN(to: Fixture.otherVIN, expectedEpoch: "first")
            return (200, #"{"code":0,"data":{"acquisitionTime":1760000000000,"backDoorSts":1}}"#)
        }
        let widget = try await runtime(mock)
        let previous = try await action(.openTrunk, from: widget)
        let switched = try await widget.readForWidgetProvider(timeline: true)
        XCTAssertEqual(switched.state, .noData)
        XCTAssertNil(switched.projection?.trunkOpen)
        XCTAssertEqual(switched.projection?.identity.vin, Fixture.otherVIN)
        let rejected = try await widget.performWidget(previous, authenticated: true)
        XCTAssertEqual(rejected.status, .cancelled)
        let second = try await runtime(MockTransport { _ in
            try await lifecycle.signOut()
            return (200, #"{"code":0,"data":{"acquisitionTime":1760000000000,"backDoorSts":1}}"#)
        })
        let loggedOut = try await second.readForWidgetProvider(timeline: true)
        XCTAssertEqual(loggedOut.state, .signedOut)
        XCTAssertNil(loggedOut.projection)
        XCTAssertTrue(loggedOut.actions.isEmpty)
    }

    func testTimelineRespectsRemainingBudgetAndDiscardsResponseAfterAccessRotation() async throws {
        let clock = time, sessions = store
        clock.advance(10)
        let mock = MockTransport { request in
            XCTAssertLessThanOrEqual(request.timeoutInterval, 2)
            var next = Fixture.session()
            next.sessionRevision += 1
            next.accessToken = "new-fixture"
            try sessions.seed(next)
            return (200, #"{"code":0,"data":{"acquisitionTime":1760000010000,"backDoorSts":1}}"#)
        }
        let widget = try await runtime(mock)
        _ = try await widget.readForWidgetProvider(timeline: true, started: Fixture.now)
        XCTAssertNil(try ledger.load().lastStatusAttemptAtMs)
        let result = try await widget.readForWidgetProvider(timeline: true, started: clock.now.addingTimeInterval(-6))
        XCTAssertEqual(result.projection?.trunkOpen, false)
        XCTAssertEqual(try ledger.load().lastStatusOutcome, .authorizationFailed)
        XCTAssertNil(try ledger.load().lastRead)
        let calls = await mock.count()
        XCTAssertEqual(calls, 1)
    }

    func testRenewalExhaustsClickBudgetAndCannotSend() async throws {
        var session = Fixture.session()
        session.securityToken = ""
        try store.seed(session)
        let clock = time
        let mock = MockTransport { request in
            XCTAssertEqual(request.url?.lastPathComponent, "generate-token")
            XCTAssertLessThanOrEqual(request.timeoutInterval, 1)
            clock.advance(2)
            return (200, #"{"code":0,"data":"synthetic"}"#)
        }
        let widget = try await runtime(mock)
        let button = try await action(.find, from: widget)
        let result = try await widget.performWidget(button, authenticated: true, started: time.now.addingTimeInterval(-59))
        XCTAssertEqual(result.status, .cancelled)
        let sends = await mock.count("sendCmd")
        let renewals = await mock.count("generate-token")
        XCTAssertEqual(sends, 0)
        XCTAssertEqual(renewals, 1)
    }

    func testSentinelOppositeMeasurementAndTimeoutWithdrawTarget() async throws {
        let widget = try await runtime(MockTransport { _ in (200, #"{"code":0}"#) })
        let button = try await action(.enableSentinel, from: widget)
        _ = try await widget.performWidget(button, authenticated: true)
        time.advance(1)
        try observe(trunk: nil, sentinel: false)
        let opposite = try await widget.widgetSnapshot(allowDueReadback: false)
        XCTAssertEqual(opposite.projection?.displaySentinelOn(), false)
        time.advance(59)
        let expired = try await widget.widgetSnapshot(allowDueReadback: true)
        XCTAssertNil(expired.projection?.sentinelControl)
        let screen = try await widget.observations.current()
        XCTAssertEqual(screen.projection?.sentinelControl?.phase, .unconfirmed)
        XCTAssertNil(screen.projection?.sentinelControl?.optimisticValue)
        XCTAssertNil(expired.projection?.nextConfirmationAtMs)
    }
}
