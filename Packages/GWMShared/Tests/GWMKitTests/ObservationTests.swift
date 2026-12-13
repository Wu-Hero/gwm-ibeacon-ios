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
        XCTAssertEqual(current.snapshot?.mileageKm, 1234)
        XCTAssertEqual(current.snapshot?.sampleTimesMs?["mileage"], initial.capturedAtMs)
        XCTAssertEqual(current.snapshot?.sampleTimesMs?["charge"], base)
        XCTAssertEqual(current.projection?.sentinelSampleAtMs, initial.capturedAtMs)
        XCTAssertEqual(current.projection?.stale, false)
        XCTAssertFalse(VehicleActionPolicy.allowed(.openTrunk, in: try XCTUnwrap(current.projection), at: Fixture.now))
        try await observer.markFailure(for: id)
        let failed = try await observer.current()
        XCTAssertEqual(failed.projection?.stale, true)
        XCTAssertEqual(failed.snapshot, current.snapshot)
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
    }

    func testPartialTireIndicatorCannotClaimAllNormal() {
        let payload = Data(#"{"code":0,"data":{"lfTirePressIndcrSts":0,"lfTirePressVal":240}}"#.utf8)
        XCTAssertNil(VehicleStatusParser.parse(payload).snapshot?.tires?.allNormal)
    }
}
