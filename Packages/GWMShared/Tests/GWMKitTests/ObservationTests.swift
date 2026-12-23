import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class ObservationTests: ServiceTestCase {
    private let base = Fixture.now.gwmMilliseconds
    private var observer: VehicleObservationService {
        VehicleObservationService(layout: layout, clock: { Fixture.now })
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try store.seed(Fixture.session())
    }

    func testFetchClockAdvancesOnValidRepeatedAndPartialReadsOnly() throws {
        let identity = try XCTUnwrap(store.load()?.vehicleIdentity)
        var state = CommandLedger(identity: identity)
        let sample = VehicleSnapshot(capturedAtMs: base - 100, batteryPercent: 70)
        ProjectionBuilder.merge(sample, into: &state, identity: identity, nowMs: base)
        XCTAssertEqual(state.observed?.lastFetchAtMs, base)
        ProjectionBuilder.merge(sample, into: &state, identity: identity, nowMs: base + 60_000)
        XCTAssertEqual(state.observed?.sampleAtMs, base - 100)
        XCTAssertEqual(state.observed?.lastFetchAtMs, base + 60_000)
        let invalid: [Int64?] = [nil, 0, base - 200, base + 180_000]
        for stamp in invalid {
            ProjectionBuilder.merge(.init(capturedAtMs: stamp, batteryPercent: 1),
                                    into: &state, identity: identity, nowMs: base + 120_000)
            XCTAssertEqual(state.observed?.lastFetchAtMs, base + 60_000)
            XCTAssertEqual(state.observed?.batteryPercent, 70)
        }
        ProjectionBuilder.merge(.init(capturedAtMs: base + 500),
                                into: &state, identity: identity, nowMs: base + 120_000)
        XCTAssertEqual(state.observed?.lastFetchAtMs, base + 60_000)
        state.refreshFailed = true
        let cache = try XCTUnwrap(ProjectionBuilder.build(state, nowMs: base + 86_400_000))
        XCTAssertEqual(cache.lastFetchAtMs, base + 60_000)
        ProjectionBuilder.merge(.init(capturedAtMs: base, locked: true),
                                into: &state, identity: identity, nowMs: base + 86_400_000)
        XCTAssertEqual(state.observed?.lastFetchAtMs, base + 86_400_000)
        XCTAssertEqual(state.observed?.batteryPercent, 70)
        XCTAssertNotEqual(state.observed?.fetchLabel, cache.fetchLabel)
        XCTAssertNil(state.refreshFailed)
    }

    func testCachedMeasurementsRetainOriginalTimesAndNoMixedCoordinatePairs() async throws {
        let id = try XCTUnwrap(store.load()?.vehicleIdentity)
        let initial = VehicleSnapshot(capturedAtMs: base - 400_000, mileageKm: 1234, batteryPercent: 70,
                                      trunkOpen: false, sentinelOn: true, latitude: 12, longitude: 23)
        try ledger.update(identity: id, nowMs: base) { state, _ in
            ProjectionBuilder.merge(initial, into: &state, identity: id, nowMs: base)
        }
        let old = try await observer.current()
        XCTAssertEqual(old.projection?.stale, true)
        XCTAssertEqual(old.phone, "138****00")
        try await observer.saveAddress("模拟停车场", for: id, latitude: 12, longitude: 23)
        try ledger.update(identity: id, nowMs: base) { state, _ in
            ProjectionBuilder.merge(.init(capturedAtMs: base, batteryPercent: 71, latitude: 50),
                                    into: &state, identity: id, nowMs: base)
        }
        let current = try await observer.current()
        XCTAssertEqual(current.snapshot?.latitude, 12)
        XCTAssertEqual(current.projection?.address, "模拟停车场")
        XCTAssertEqual(current.projection?.addressLocale, WidgetProjection.addressMarker)
        XCTAssertEqual(current.snapshot?.mileageKm, 1234)
        XCTAssertEqual(current.snapshot?.sampleTimesMs?["mileage"], initial.capturedAtMs)
        XCTAssertEqual(current.snapshot?.sampleTimesMs?["charge"], base)
        XCTAssertEqual(current.projection?.sentinelSampleAtMs, initial.capturedAtMs)
        XCTAssertEqual(current.projection?.stale, false)
        XCTAssertTrue(VehicleActionPolicy.allowed(.openTrunk, in: try XCTUnwrap(current.projection), at: Fixture.now))
        XCTAssertEqual(current.projection?.hasRetainedControls, true)
        XCTAssertEqual(current.projection?.hasRetainedMetrics, true)
        try await observer.markFailure(for: id)
        let failed = try await observer.current()
        XCTAssertEqual(failed.projection?.stale, true)
        XCTAssertEqual(failed.projection?.refreshFailed, true)
        XCTAssertTrue(VehicleActionPolicy.allowed(.disableSentinel, in: failed.projection, at: Fixture.now))
        XCTAssertEqual(failed.snapshot, current.snapshot)
    }

    func testPartialTireTemperaturesRetainPressureHistoryAndItsOwnTime() throws {
        let id = try XCTUnwrap(store.load()?.vehicleIdentity)
        var state = CommandLedger(identity: id)
        let before = base - 86_400_000
        let tires = TireReadings(leftFrontKPa: 242, rightFrontKPa: 243, leftRearKPa: 240, rightRearKPa: 244,
                                 allNormal: true)
        ProjectionBuilder.merge(.init(capturedAtMs: before, tires: tires), into: &state, identity: id, nowMs: base)
        ProjectionBuilder.merge(.init(capturedAtMs: base, tires: .init(leftFrontC: 20)),
                                into: &state, identity: id, nowMs: base)
        XCTAssertEqual(state.observed?.tireNormal, true)
        XCTAssertEqual(state.snapshot?.sampleTimesMs?["tireStatus"], before)
        XCTAssertEqual(state.snapshot?.sampleTimesMs?["lfC"], base)
        XCTAssertTrue(try XCTUnwrap(ProjectionBuilder.build(state, nowMs: base)).hasRetainedMetrics)
        ProjectionBuilder.merge(.init(capturedAtMs: base + 1, tires: .init(leftFrontKPa: 190)),
                                into: &state, identity: id, nowMs: base + 1)
        XCTAssertNil(state.observed?.tireNormal)
        XCTAssertEqual(state.snapshot?.tires?.rightFrontKPa, 243)
    }

    func testAddressUsesLookupPointAcrossDriftAndStorageRoundTrips() async throws {
        let id = try XCTUnwrap(store.load()?.vehicleIdentity)
        func fix(_ latitude: Double, _ offset: Int64) throws {
            try ledger.update(identity: id, nowMs: base) { state, _ in
                let sample = VehicleSnapshot(capturedAtMs: base + offset, latitude: latitude, longitude: 120)
                ProjectionBuilder.merge(sample, into: &state, identity: id, nowMs: base)
            }
        }
        try fix(30, -3)
        try fix(30.0001, -2)
        // An 11 m change while the lookup was in flight must not throw the result away.
        try await observer.saveAddress("  停车场  ", for: id, latitude: 30, longitude: 120)
        let anchor = try XCTUnwrap(ledger.load().addressAnchor)
        XCTAssertEqual(anchor.point.latitude, 30)
        try fix(30.00026, -1) // ~29 m from the lookup, not from the preceding sample.
        let near = try ledger.load()
        XCTAssertEqual(near.snapshot?.latitude, 30.00026)
        XCTAssertEqual(near.observed?.address, "停车场")
        XCTAssertEqual(near.addressAnchor, anchor)
        try fix(30.00028, 0) // ~31 m, even though the last hop was only 2 m.
        let moved = try ledger.load()
        XCTAssertNil(moved.observed?.address)
        XCTAssertNil(moved.observed?.addressLocale)
        XCTAssertNotEqual(moved.addressAnchor?.id, anchor.id)
        XCTAssertEqual(ProjectionBuilder.build(moved, nowMs: base)?.widgetAddress, "地址待更新")
    }

    func testLegacyAddressOnlyInheritsPreviousFixWithCurrentDatum() throws {
        let id = try XCTUnwrap(store.load()?.vehicleIdentity)
        for marker in [WidgetProjection.addressMarker, WidgetProjection.addressLanguage, nil] {
            var old = CommandLedger(identity: id)
            old.snapshot = VehicleSnapshot(capturedAtMs: base - 2, latitude: 30, longitude: 120)
            old.observed = WidgetProjection(version: 1, sampleAtMs: base - 2, generatedAtMs: base,
                                            identity: id, address: "旧停车场")
            old.observed?.addressLocale = marker
            var state = try JSONDecoder().decode(CommandLedger.self, from: JSONEncoder().encode(old))
            XCTAssertNil(state.addressAnchor)
            let trusted = marker == WidgetProjection.addressMarker
            XCTAssertEqual(ProjectionBuilder.build(state, nowMs: base)?.widgetAddress, trusted ? "旧停车场" : "地址待更新")
            ProjectionBuilder.merge(.init(capturedAtMs: base - 1, latitude: 30.00026, longitude: 120),
                                    into: &state, identity: id, nowMs: base)
            XCTAssertEqual(state.addressAnchor?.point.latitude, trusted ? 30 : 30.00026)
            XCTAssertEqual(state.observed?.address, trusted ? "旧停车场" : nil)
            ProjectionBuilder.merge(.init(capturedAtMs: base, latitude: 30.00028, longitude: 120),
                                    into: &state, identity: id, nowMs: base)
            XCTAssertNil(state.observed?.address)
        }
    }

    func testInvalidPartialAndOlderFixesDoNotInvalidateAddress() async throws {
        let id = try XCTUnwrap(store.load()?.vehicleIdentity)
        try ledger.update(identity: id, nowMs: base) { state, _ in
            ProjectionBuilder.merge(.init(capturedAtMs: base - 4, latitude: 30, longitude: 120),
                                    into: &state, identity: id, nowMs: base)
        }
        try await observer.saveAddress("当前位置", for: id, latitude: 30, longitude: 120)
        var state = try ledger.load()
        let original = state.addressAnchor
        for sample in [VehicleSnapshot(capturedAtMs: base - 5, gpsEnabled: false),
                       VehicleSnapshot(capturedAtMs: base - 3, latitude: 32),
                       VehicleSnapshot(capturedAtMs: base - 2, latitude: 0, longitude: 0),
                       VehicleSnapshot(capturedAtMs: base - 1, latitude: 92, longitude: 120),
                       VehicleSnapshot(capturedAtMs: base, locked: true)] {
            ProjectionBuilder.merge(sample, into: &state, identity: id, nowMs: base)
            XCTAssertEqual(state.addressAnchor, original)
            XCTAssertEqual(state.observed?.address, "当前位置")
            XCTAssertEqual(state.snapshot?.latitude, 30)
        }
    }

    func testGeocoderRejectsMovedCarAndChangedEpoch() async throws {
        let id = try XCTUnwrap(store.load()?.vehicleIdentity)
        for i in 0...1 {
            let sample = VehicleSnapshot(capturedAtMs: base - 1 + Int64(i), latitude: Double(20 + i), longitude: 30)
            try ledger.update(identity: id, nowMs: base) { state, _ in
                ProjectionBuilder.merge(sample, into: &state, identity: id, nowMs: base)
            }
            if i == 0 { try await observer.saveAddress("旧位置", for: id, latitude: 20, longitude: 30) }
        }
        let moved = try await observer.current()
        XCTAssertNil(moved.projection?.address)
        do {
            try await observer.saveAddress("旧位置", for: id, latitude: 20, longitude: 30)
            XCTFail("Coordinates changed")
        } catch SessionIdentityFailure.stale { }
        try store.seed(Fixture.session(epoch: "other"))
        do {
            try await observer.saveAddress("上一辆车", for: id, latitude: 21, longitude: 30)
            XCTFail("Owner changed")
        } catch SessionIdentityFailure.stale { }
        let next = try await observer.current()
        XCTAssertNil(next.snapshot)
        XCTAssertNil(next.projection)
    }

    func testPollingDelayAndRateLimit() {
        var policy = PollDelay()
        let offline = VehicleStatusFailure.upstream(.httpStatus(503))
        XCTAssertEqual((0..<8).map { _ in policy.next(failure: offline, lowPower: false) }, [1, 1, 2, 4, 8, 16, 30, 30])
        XCTAssertEqual(policy.next(failure: nil, lowPower: false), 1)
        XCTAssertEqual(policy.next(failure: VehicleStatusFailure.upstream(.httpStatus(429)), lowPower: false), 2)
        XCTAssertEqual(policy.next(failure: offline, lowPower: false), 4)
        XCTAssertEqual(policy.next(failure: nil, lowPower: true), 10)
    }

    func testRateLimitIsNotRetriedInsideRefresh() async throws {
        let mock = MockTransport { _ in (429, "") }
        do {
            _ = try await makeService(mock).refresh()
            XCTFail("Expected rate limit")
        } catch VehicleStatusFailure.upstream(.httpStatus(429)) { }
        let count = await mock.count()
        XCTAssertEqual(count, 1)
    }

    func testQueuedManualRefreshRunsOnceThenStops() async throws {
        let entered = TestLatch(), release = TestLatch(), sleeping = TestLatch()
        let mock = MockTransport { _ in
            await entered.signal()
            await release.wait()
            return (200, #"{"code":0,"data":{"acquisitionTime":1760000000000,"mileage":"35017,km"}}"#)
        }
        let owner = try XCTUnwrap(store.load()?.vehicleIdentity)
        let poller = PollingCoordinator(service: try makeService(mock), observations: observer) { seconds in
            XCTAssertEqual(seconds, 10)
            await sleeping.signal()
            try await Task.sleep(for: .seconds(20))
        }
        await poller.start(for: owner, lowPower: { true }) { event in
            if case let .updated(screen) = event { XCTAssertEqual(screen.snapshot?.mileageKm, 35017) }
            else { XCTFail("Expected update") }
        }
        await entered.wait()
        for _ in 0..<8 { await poller.manualRefresh() }
        await release.signal()
        await sleeping.wait()
        await poller.stop()
        await poller.manualRefresh()
        let count = await mock.count()
        XCTAssertEqual(count, 2)
        let log = DiagnosticsLog(layout: layout, now: { Fixture.now })
        let events = try diagnosticEvents(log.export())
        XCTAssertEqual(events.map(\.source), ["initial", "manual"])
        XCTAssertEqual(events.compactMap { $0.status?.outcome }, [.partial, .repeated])
    }

    func testStatusSamplesKeepTheLatestTrustedMeasurementsAndTheirTimes() async throws {
        let identity = try XCTUnwrap(store.load()?.vehicleIdentity)
        let cases: [(String, StatusDiagnostics.Outcome)] = [
            (#"{"acquisitionTime":1759992800000,"powerBatteryPercent":40}"#, .stale),
            (#"{"acquisitionTime":1759999999000,"powerBatteryPercent":50}"#, .partial),
            (#"{"acquisitionTime":1759999999000,"powerBatteryPercent":2}"#, .repeated),
            (#"{"acquisitionTime":1759999998000,"powerBatteryPercent":3}"#, .older),
            (#"{"powerBatteryPercent":4}"#, .missingTime),
            (#"{"acquisitionTime":1760000001000,"powerBatteryPercent":5}"#, .future),
            ("null", .missingStatus),
            (#"{"acquisitionTime":1760000000000}"#, .missingStatus),
            (#"{"acquisitionTime":1760000000000,"mainDrveDoorLockSts":0}"#, .partial)
        ]
        let log = DiagnosticsLog(layout: layout, now: { Fixture.now })
        var previous: StatusReport?
        for (payload, expected) in cases {
            let mock = MockTransport { request in
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.lastPathComponent, "getLastStatus")
                return (200, #"{"code":0,"data":\#(payload)}"#)
            }
            let result = try await makeService(mock).refreshStatus(for: identity, trigger: .automatic, previous: previous)
            previous = result.report
            XCTAssertEqual(result.report?.details.outcome, expected)
            let saved = try ledger.load()
            XCTAssertNil(saved.lastRead)
            if [.missingTime, .future, .missingStatus].contains(expected) {
                XCTAssertEqual(result.failure as? VehicleServiceFailure, .invalidStatus)
                XCTAssertEqual(saved.refreshFailed, true)
                XCTAssertEqual(saved.snapshot?.capturedAtMs, base - 1_000)
            } else {
                XCTAssertNoThrow(try result.value())
                XCTAssertNotEqual(saved.refreshFailed, true)
            }
            if expected == .stale {
                XCTAssertEqual(result.projection?.stale, true)
                XCTAssertEqual(result.report?.details.age, .hourOrMore)
                XCTAssertEqual(saved.snapshot?.capturedAtMs, base - 7_200_000)
            } else {
                XCTAssertEqual(saved.snapshot?.batteryPercent, 50)
                XCTAssertEqual(saved.snapshot?.sampleTimesMs?["charge"], base - 1_000)
            }
            let calls = await mock.count()
            XCTAssertEqual(calls, 1)
        }
        let events = try diagnosticEvents(log.export())
        XCTAssertEqual(events.compactMap { $0.status?.outcome }, cases.map { $0.1 })
        XCTAssertEqual(events.compactMap(\.changed), [true, true, false, false, false, false, false, false, true])
        XCTAssertEqual(events.last?.status?.present, [.lock])
        XCTAssertEqual(try ledger.load().snapshot?.capturedAtMs, base)
    }

    func testUnchangedAutomaticReadsAreQuietUntilAgeChangesOrManualRefresh() async throws {
        let identity = try XCTUnwrap(store.load()?.vehicleIdentity)
        let mock = MockTransport { _ in
            (200, #"{"code":0,"data":{"acquisitionTime":1760000000000,"mileage":35017}}"#)
        }
        let clock = TestClock()
        let service = try makeService(mock, clock: { clock.now })
        var previous: StatusReport?
        let triggers: [StatusTrigger] = [.initial, .automatic, .automatic, .manual, .automatic, .automatic]
        for (index, trigger) in triggers.enumerated() {
            if index == 4 { clock.advance(300) }
            let result = try await service.refreshStatus(for: identity, trigger: trigger, previous: previous)
            previous = result.report
            let projection = try result.value()
            XCTAssertEqual(projection.sampleAtMs, base)
            XCTAssertEqual(projection.lastFetchAtMs, clock.now.gwmMilliseconds)
            XCTAssertEqual(projection.stale, index >= 4)
        }
        let events = try diagnosticEvents(DiagnosticsLog(layout: layout, now: { clock.now }).export())
        XCTAssertEqual(events.map(\.source), ["initial", "automatic", "manual", "automatic"])
        XCTAssertEqual(events.last?.status?.age, .fiveToSixtyMinutes)
        let calls = await mock.count("getLastStatus")
        let commands = await mock.count("sendCmd")
        XCTAssertEqual(calls, triggers.count)
        XCTAssertEqual(commands, 0)
    }

    func testPollerSeparatesBusinessSessionRateLimitAndInvalidTimeFailures() async throws {
        let identity = try XCTUnwrap(store.load()?.vehicleIdentity)
        let cases: [(Int, String, String)] = [
            (200, #"{"code":"999999","message":"private-reason"}"#, "未获许可"),
            (401, "private-session", "会话"),
            (429, "private-rate", "频繁"),
            (200, #"{"code":0,"data":{"mileage":1}}"#, "刷新失败"),
            (200, #"{"code":0,"data":{"acquisitionTime":1760000001000,"mileage":2}}"#, "刷新失败")
        ]
        for (http, body, explanation) in cases {
            let sleeping = TestLatch()
            let mock = MockTransport { _ in (http, body) }
            let poller = PollingCoordinator(service: try makeService(mock), observations: observer) { seconds in
                XCTAssertEqual(seconds, http == 429 ? 2 : 1)
                await sleeping.signal()
                try await Task.sleep(for: .seconds(20))
            }
            await poller.start(for: identity, lowPower: { false }) { event in
                guard case let .failed(message) = event else { return XCTFail("Expected failure") }
                XCTAssertTrue(message.contains(explanation))
                XCTAssertFalse(message.contains("private-"))
                XCTAssertFalse(message.contains("上报") || message.contains("采样"))
            }
            await sleeping.wait()
            await poller.stop()
            let calls = await mock.count()
            XCTAssertEqual(calls, 1)
        }
    }

    func testBlockedRenewalClassifiesAuthorizationWithoutSendingARequest() async throws {
        var session = Fixture.session()
        session.accessTokenExpiresAt = base / 1000 - 1
        session.accessRefreshBlockedUntilMs = base + 60_000
        try store.seed(session)
        let mock = MockTransport { _ in XCTFail("Unexpected request"); return (500, "") }
        do {
            _ = try await makeService(mock).refresh()
            XCTFail("Expected blocked authorization")
        } catch VehicleServiceFailure.renewalBlocked { }
        let report = try DiagnosticsLog(layout: layout, now: { Fixture.now }).report()
        XCTAssertEqual(report.latestStatus?.interface, .statusAuthorization)
        XCTAssertEqual(report.latestStatus?.status?.outcome, .authorizationFailed)
        XCTAssertEqual(report.attempts, 0)
        let count = await mock.count()
        XCTAssertEqual(count, 0)
    }

    func testPartialTireIndicatorCannotClaimAllNormal() {
        let payload = Data(#"{"code":0,"data":{"lfTirePressIndcrSts":0,"lfTirePressVal":240}}"#.utf8)
        XCTAssertNil(VehicleStatusParser.parse(payload).snapshot?.tires?.allNormal)
    }
}
