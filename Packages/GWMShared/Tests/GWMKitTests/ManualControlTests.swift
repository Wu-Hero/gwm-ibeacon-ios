import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class ManualControlTests: ServiceTestCase {
    private let time = TestClock()
    private let owner = Fixture.session().vehicleIdentity!

    private func app(_ transport: MockTransport) async throws -> VehicleRuntime {
        try store.seed(Fixture.session())
        let config = try RuntimeConfiguration(["GWMGroupID": "fixture", "GWMBusinessKey": "fixture",
                                               "GWMBusinessSecret": "fixture", "GWMControlCredential": "fixture"])
        let clock = time
        return try await AppBootstrap.prepare(.app, config: config, db: store.db, transport: transport, clock: { clock.now })
    }

    private func observe(_ sample: VehicleSnapshot) throws {
        let instant = time.now.gwmMilliseconds
        try ledger.update(identity: owner, nowMs: instant) { state, _ in
            ProjectionBuilder.merge(sample, into: &state, identity: owner, nowMs: instant)
        }
    }

    func testExplicitManualTargetsNeedNoVehicleSampleAndWidgetKeepsAllowlist() async throws {
        let mock = MockTransport { request in
            XCTAssertEqual(request.url?.lastPathComponent, "sendCmd")
            return (200, #"{"code":"000000"}"#)
        }
        let runtime = try await app(mock)
        let explicit: [VehicleCommand] = [.unlock, .lock, .find, .startEngine,
            .comfort(.seat(.leftBack, mode: .heat, level: .high, duration: .ten)), .comfort(.windows(.ventPair))]
        for command in explicit {
            XCTAssertTrue(VehicleActionPolicy.allowed(command, in: nil, at: time.now))
            XCTAssertEqual(VehicleActionPolicy.allowed(command, in: nil, at: time.now, source: .widget),
                           [VehicleCommand.lock, .unlock, .find].contains(command))
        }
        for command in [VehicleCommand.openTrunk, .closeTrunk, .enableSentinel, .disableSentinel,
                        .comfort(.airConditioner(.adjust, temperature: .c22, duration: .ten))] {
            let result = try await runtime.perform(command, for: owner)
            XCTAssertEqual(result.status, .cancelled)
        }
        let first = try await runtime.perform(.comfort(.windows(.ventPair)), for: owner)
        XCTAssertEqual(first.status, .accepted)
        let current = try await runtime.observations.current()
        XCTAssertNil(current.projection?.sampleAtMs)
        // The pair is still open: the button stays enabled and the send gate refuses the overlap.
        XCTAssertTrue(VehicleActionPolicy.allowed(.comfort(.windows(.closeLeftFront)), in: current.projection, at: time.now))
        let busy = try await runtime.perform(.comfort(.windows(.closeLeftFront)), for: owner)
        XCTAssertEqual(busy.status, .busy)
        let sent = await mock.count()
        XCTAssertEqual(sent, 1)
    }

    func testTwoHourParkedReadingDoesNotDisableManualCommandsOrConfirmThem() async throws {
        let mock = MockTransport { request in
            XCTAssertEqual(request.url?.lastPathComponent, "sendCmd")
            return (200, #"{"code":0}"#)
        }
        let runtime = try await app(mock)
        let old = VehicleSnapshot(capturedAtMs: time.now.gwmMilliseconds - 7_200_000, locked: true, trunkOpen: false)
        try observe(old)
        let view = try await runtime.observations.current()
        XCTAssertTrue(try XCTUnwrap(view.projection?.stale))
        XCTAssertTrue(VehicleActionPolicy.allowed(.lock, in: view.projection, at: time.now, source: .widget))
        XCTAssertTrue(VehicleActionPolicy.allowed(.openTrunk, in: view.projection, at: time.now))
        for command in [VehicleCommand.unlock, .find, .comfort(.windows(.closeLeftFront)),
                        .comfort(.seat(.rightFront, mode: .ventilate, level: .medium, duration: .ten))] {
            let result = try await runtime.perform(command, for: owner)
            XCTAssertEqual(result.status, .accepted)
            time.advance(4)
        }
        let clock = time
        let updated = try CommandReconciler(ledger: ledger, gateway: GatewayClient(transport: mock, credentials: Fixture.signing),
            clock: { clock.now }).observe(.init(capturedAtMs: old.capturedAtMs, locked: false), identity: owner)
        XCTAssertEqual(updated.doorControl?.phase, .accepted)
        let total = await mock.count()
        XCTAssertEqual(total, 4)
    }

    func testEngineAcceptanceKeepsDirectionAcrossRejectionAndStopsOnNewEvidence() async throws {
        let mock = MockTransport { request in
            let body = try JSONValue.from(data: XCTUnwrap(request.httpBody))
            let action = body.object(at: "instructions")?["0x03"]?.objectValue?["startEngine"]?.objectValue
            if action?["switchOrder"] == .string("2") {
                return (200, #"{"code":"100001","message":"未获受理"}"#)
            }
            XCTAssertEqual(action?["runtime"], .number(30))
            return (200, #"{"code":0}"#)
        }
        let runtime = try await app(mock)
        let before = time.now.gwmMilliseconds - 100
        try observe(.init(capturedAtMs: before, engineRunning: false))
        let start = try await runtime.perform(.startEngine, for: owner)
        XCTAssertEqual(start.status, .accepted)
        time.advance(4)
        try observe(.init(capturedAtMs: before, engineRunning: false))
        let stop = try await runtime.perform(.stopEngine, for: owner)
        XCTAssertEqual(stop.status, .rejected)
        let previous = try await runtime.observations.current()
        XCTAssertEqual(VehicleActionPolicy.engineCommand(in: previous.projection, at: time.now), .stopEngine)
        XCTAssertEqual(previous.snapshot?.engineRunning, false)
        XCTAssertEqual(VehicleActionPolicy.engineCommand(in: previous.projection, at: Fixture.now.addingTimeInterval(1800)), .startEngine)
        try observe(.init(capturedAtMs: time.now.gwmMilliseconds, engineRunning: false))
        let latest = try await runtime.observations.current()
        XCTAssertNil(latest.projection?.engineTarget)
        XCTAssertEqual(VehicleActionPolicy.engineCommand(in: latest.projection, at: time.now), .startEngine)
        let calls = await mock.count()
        XCTAssertEqual(calls, 2)
    }

    func testAcceptedEngineToggleWithoutTelemetryRevertsOnStopAndVehicleChange() async throws {
        let mock = MockTransport { _ in (200, #"{"code":0}"#) }
        let runtime = try await app(mock)
        for command in [VehicleCommand.startEngine, .stopEngine, .startEngine] {
            let current = try await runtime.observations.current()
            XCTAssertEqual(VehicleActionPolicy.engineCommand(in: current.projection, at: time.now), command)
            let result = try await runtime.perform(command, for: owner)
            XCTAssertEqual(result.status, .accepted)
            time.advance(4)
        }
        let started = try await runtime.observations.current()
        XCTAssertEqual(started.projection?.engineTarget?.running, true)
        XCTAssertNil(started.snapshot?.engineRunning)
        try store.seed(Fixture.session(epoch: "new", vin: Fixture.otherVIN))
        let switched = try await runtime.observations.current()
        XCTAssertNil(switched.projection?.engineTarget)
        XCTAssertEqual(VehicleActionPolicy.engineCommand(in: switched.projection, at: time.now), .startEngine)
        let sent = await mock.count()
        XCTAssertEqual(sent, 3)
    }

    func testManualAndWidgetTimeBoundariesAndDirectionChecks() {
        let stamp = time.now.gwmMilliseconds
        var value = WidgetProjection(version: 1, sampleAtMs: stamp, generatedAtMs: stamp, identity: owner,
                                     trunkOpen: false, sentinelOn: false)
        value.trunkSampleAtMs = stamp
        value.sentinelSampleAtMs = stamp
        let before = time.now.addingTimeInterval(299)
        for age in [299, 300, 3600, 86400, 604800] {
            let now = time.now.addingTimeInterval(TimeInterval(age))
            value.stale = age >= 300
            for command in [VehicleCommand.unlock, .lock, .find, .openTrunk, .enableSentinel] {
                XCTAssertTrue(VehicleActionPolicy.allowed(command, in: value, at: now))
                XCTAssertTrue(VehicleActionPolicy.allowed(command, in: value, at: now, source: .widget))
            }
        }
        value.trunkOpen = true
        value.sentinelOn = true
        XCTAssertFalse(VehicleActionPolicy.allowed(.openTrunk, in: value, at: before))
        XCTAssertFalse(VehicleActionPolicy.allowed(.enableSentinel, in: value, at: before))
    }

    func testTapBindingIgnoresAgeAndUnrelatedUpdatesButRejectsRoundTrip() async throws {
        let mock = MockTransport { _ in XCTFail("Cancelled before transport"); return (500, "") }
        let runtime = try await app(mock)
        let base = time.now.gwmMilliseconds
        try observe(.init(capturedAtMs: base - 299_000, trunkOpen: false))
        let screen = try await runtime.observations.current()
        let binding = try XCTUnwrap(VehicleActionPolicy.observation(.openTrunk, in: screen))
        let operation = VehicleOperation(command: .openTrunk, identity: owner, source: .app,
                                         createdAt: time.now, observationBinding: binding)
        let gate = CommandGate()
        let clock = time
        XCTAssertNil(try gate.reserve(operation, in: ledger, clock: { clock.now }))
        time.advance(2)
        try observe(.init(capturedAtMs: base + 1_000, batteryPercent: 70))
        XCTAssertTrue(VehicleActionPolicy.matches(operation, in: try ledger.load(), at: time.now))
        try observe(.init(capturedAtMs: base + 2_000, trunkOpen: false))
        XCTAssertTrue(VehicleActionPolicy.matches(operation, in: try ledger.load(), at: time.now))
        time.advance(2)
        try observe(.init(capturedAtMs: base + 3_000, trunkOpen: true))
        try observe(.init(capturedAtMs: base + 4_000, trunkOpen: false))
        guard case .cancelled = try gate.handoff(operation, in: ledger, clock: { clock.now }) else {
            return XCTFail("Changed twice while queued")
        }
        let result = try await runtime.perform(.openTrunk, for: owner, observedAtTap: binding)
        XCTAssertEqual(result.status, .cancelled)
        let requests = await mock.count()
        XCTAssertEqual(requests, 0)
    }

    func testOldRunningMeasurementDoesNotExtendAcceptedStart() async throws {
        let runtime = try await app(MockTransport { _ in (200, #"{"code":0}"#) })
        let start = try await runtime.perform(.startEngine, for: owner)
        XCTAssertEqual(start.status, .accepted)
        time.advance(1)
        try observe(.init(capturedAtMs: time.now.gwmMilliseconds, engineRunning: true))
        time.advance(600)
        let during = try await runtime.observations.current()
        XCTAssertNil(during.projection?.engineTarget)
        XCTAssertEqual(VehicleActionPolicy.engineCommand(in: during.projection, at: time.now), .stopEngine)
        time.advance(1199)
        let after = try await runtime.observations.current()
        XCTAssertEqual(after.projection?.engineRunning, true)
        XCTAssertEqual(VehicleActionPolicy.engineCommand(in: after.projection, at: time.now), .startEngine)
    }

    func testInFlightEngineRequestExcludesBothDirectionsButNotFind() async throws {
        let entered = TestLatch(), release = TestLatch()
        let mock = MockTransport { _ in
            await entered.signal()
            await release.wait()
            return (200, #"{"code":0}"#)
        }
        let runtime = try await app(mock)
        let id = owner
        async let first = runtime.perform(.startEngine, for: id)
        await entered.wait()
        let duplicate = try await runtime.perform(.startEngine, for: id)
        let gate = CommandGate()
        let clock = time
        XCTAssertEqual(try gate.reserve(operation(.stopEngine), in: ledger, clock: { clock.now }), .busy)
        XCTAssertNil(try gate.reserve(operation(.find), in: ledger, clock: { clock.now }))
        await release.signal()
        let result = try await first
        XCTAssertEqual(result.status, .accepted)
        XCTAssertEqual(duplicate.status, .busy)
        let calls = await mock.count()
        XCTAssertEqual(calls, 1)
    }

    func testEngineStopRechecksDirectionAfterWaitingForDispatch() async throws {
        let mock = MockTransport { _ in (200, #"{"code":0}"#) }
        let runtime = try await app(mock)
        let start = try await runtime.perform(.startEngine, for: owner)
        XCTAssertEqual(start.status, .accepted)
        let op = VehicleOperation(command: .stopEngine, identity: owner, source: .app, createdAt: time.now,
                                  observationBinding: VehicleActionPolicy.observation(.stopEngine, in: try ledger.load()))
        let gate = CommandGate()
        let clock = time
        XCTAssertNil(try gate.reserve(op, in: ledger, clock: { clock.now }))
        time.advance(4)
        try observe(.init(capturedAtMs: time.now.gwmMilliseconds, engineRunning: false))
        guard case .cancelled = try gate.handoff(op, in: ledger, clock: { clock.now }) else {
            return XCTFail("Stale engine direction must not be sent")
        }
        let count = await mock.count()
        XCTAssertEqual(count, 1)
    }
}
