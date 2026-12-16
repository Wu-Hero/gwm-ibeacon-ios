import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class ComfortExecutionTests: ServiceTestCase {
    private let clock = TestClock()
    private let mock = MockTransport { _ in (200, #"{"code":0}"#) }
    private let owner = Fixture.session().vehicleIdentity!
    private let adjust = ComfortCommand.airConditioner(.adjust, temperature: .c28, duration: .fifteen)
    private let clean = ComfortCommand.cabinClean(on: true, duration: .ten)
    private let defrost = ComfortCommand.defrost(.front, on: true, otherOn: false, duration: .fifteen)

    override func setUpWithError() throws {
        try super.setUpWithError()
        try store.seed(Fixture.session())
    }

    private func bound(_ action: ComfortCommand, source: CommandLedgerEntry.Source = .app) throws -> VehicleOperation {
        let command = VehicleCommand.comfort(action)
        let binding = VehicleActionPolicy.observation(command, in: try ledger.load())
        return VehicleOperation(command: command, identity: owner, source: source, createdAt: clock.now,
                                observationBinding: binding)
    }

    @discardableResult
    private func observe(_ fields: String, at stamp: Int64? = nil) throws -> WidgetProjection {
        let time = clock
        let data = Data("{\"data\":{\"acquisitionTime\":\(stamp ?? time.now.gwmMilliseconds),\(fields)}}".utf8)
        let sample = try XCTUnwrap(VehicleStatusParser.parse(data).snapshot)
        let reader = CommandReconciler(ledger: ledger, gateway: GatewayClient(transport: mock, credentials: Fixture.signing),
                                       clock: { time.now })
        return try reader.observe(sample, identity: owner)
    }

    private func allowed(_ action: ComfortCommand, _ value: WidgetProjection) -> Bool {
        VehicleActionPolicy.allowed(.comfort(action), in: value, at: clock.now)
    }

    func testLastKnownAirSurvivesPartialReadsAndFailureWithoutGuessingDefrost() throws {
        let off = try observe(#""airConditionSts":0,"frontFrost":0,"backFrost":0,"cabinClean":0,"airCleanSts":0,"steerWheelHeat":0"#)
        for action in [adjust, clean, defrost] { XCTAssertFalse(allowed(action, off)) }
        XCTAssertTrue(allowed(.purifier(on: true, duration: .fifteen), off))
        XCTAssertTrue(allowed(.steeringHeat(on: true, duration: .fifteen), off))
        clock.advance(1)
        let on = try observe(#""airConditionSts":1"#)
        for action in [adjust, clean, defrost] { XCTAssertTrue(allowed(action, on)) }
        XCTAssertFalse(allowed(.defrost(.front, on: true, otherOn: true, duration: .ten), on))
        clock.advance(299)
        let partial = try observe(#""frontFrost":0"#)
        XCTAssertTrue(allowed(defrost, partial))
        XCTAssertTrue(partial.hasRetainedComfort)
        XCTAssertTrue(allowed(clean, partial))
        clock.advance(1)
        let latest = try observe(#""backFrost":0,"cabinClean":1"#)
        XCTAssertEqual(VehicleActionPolicy.measuredComfort(in: latest, at: clock.now)[.airConditioner], true)
        for action in [adjust, defrost] { XCTAssertTrue(allowed(action, latest)) }
        XCTAssertFalse(allowed(clean, latest))
        XCTAssertTrue(allowed(.cabinClean(on: false, duration: .fifteen), latest))
        XCTAssertEqual(latest.comfort?[.airConditioner], true)
        var failed = latest
        failed.stale = true
        XCTAssertTrue(allowed(.windows(.ventPair), failed))
        XCTAssertTrue(allowed(adjust, failed))
        XCTAssertEqual(VehicleActionPolicy.measuredComfort(in: failed, at: clock.now)[.airConditioner], true)
        failed.comfort = nil
        XCTAssertFalse(allowed(adjust, failed))
        XCTAssertFalse(allowed(defrost, failed))
    }

    func testHistoryCanAdjustOnceWithoutPreflightAndNeverConfirmsFromOldData() async throws {
        _ = try observe(#""airConditionSts":1"#)
        clock.advance(86_400)
        try ledger.update(identity: owner, nowMs: clock.now.gwmMilliseconds) { state, _ in state.refreshFailed = true }
        let op = try bound(adjust)
        let outcome = try await makeExecutor(mock, clock: { [clock] in clock.now }).execute(op)
        XCTAssertEqual(outcome.status, .accepted)
        let calls = await mock.count()
        let sends = await mock.count("sendCmd")
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(try ledger.load().entries.last?.phase, .accepted)
    }

    func testAppOnlyEvenWithWidgetBindingAndValidCredentials() async throws {
        try observe(#""airConditionSts":1,"backDoorSts":0,"sentinelModests":0"#)
        let config = try RuntimeConfiguration(["GWMGroupID": "fixture", "GWMBusinessKey": "fixture",
                                               "GWMBusinessSecret": "fixture", "GWMControlCredential": "fixture"])
        let time = clock
        let app = try await AppBootstrap.prepare(.app, config: config, db: store.db, transport: mock, clock: { time.now })
        let widget = try await AppBootstrap.prepare(.widget, config: config, db: store.db, transport: mock, clock: { time.now })
        let card = try await widget.widgetSnapshot(allowDueReadback: false)
        XCTAssertEqual(card.actions.count, 5)
        let command = VehicleCommand.comfort(adjust)
        let id = UUID()
        let binding = VehicleActionPolicy.card(command, id: id, in: try ledger.load())
        let result = try await widget.performWidget(.init(command: command, binding: binding, id: id), authenticated: true)
        XCTAssertEqual(result.status, .cancelled)
        let wrongRole = try await widget.perform(command, for: owner)
        let wrongSource = try await makeExecutor(mock).execute(bound(adjust, source: .widget))
        let unbound = try await makeExecutor(mock).execute(operation(command))
        XCTAssertEqual([wrongRole.status, wrongSource.status, unbound.status], [.cancelled, .cancelled, .cancelled])
        let before = await mock.count()
        XCTAssertEqual(before, 0)
        let accepted = try await app.perform(command, for: owner)
        XCTAssertEqual(accepted.status, .accepted)
        let after = await mock.count("sendCmd")
        XCTAssertEqual(after, 1)
        clock.advance(4)
        let sample = try observe(#""cbnTemp":28,"airConditionSts":1"#)
        XCTAssertNil(sample.nextConfirmationAtMs)
        XCTAssertNil(sample.comfortControls)
        XCTAssertEqual(try ledger.load().entries.first?.phase, .accepted)
    }

    func testCrossEntrySpacingAndRoundTripWhileQueuedCancelOldDependency() async throws {
        try observe(#""airConditionSts":1,"frontFrost":0,"backFrost":0"#)
        let time = clock
        let gate = CommandGate { seconds in
            XCTAssertEqual(seconds, 3)
            time.advance(seconds)
        }
        let executor = makeExecutor(mock, gate: gate, clock: { time.now })
        _ = try await executor.execute(operation(.find, source: .widget))
        let sent = try await executor.execute(bound(.windows(.closeRightBack)))
        XCTAssertEqual(sent.status, .accepted)
        XCTAssertEqual(try ledger.load().lastStartMs, Fixture.now.gwmMilliseconds + 3000)
        let queued = try bound(defrost)
        XCTAssertNil(try gate.reserve(queued, in: ledger, clock: { time.now }))
        clock.advance(1)
        try observe(#""backFrost":1"#)
        clock.advance(2)
        let restored = try observe(#""backFrost":0"#)
        // The open front defrost shows its target, so a rear command must keep otherOn true.
        XCTAssertFalse(allowed(.defrost(.rear, on: true, otherOn: false, duration: .ten), restored))
        XCTAssertTrue(allowed(.defrost(.rear, on: true, otherOn: true, duration: .ten), restored))
        // The open defrost reservation no longer disables the control; the gate refuses the overlap.
        let overlap = try gate.reserve(bound(.defrost(.rear, on: true, otherOn: true, duration: .ten)),
                                       in: ledger, clock: { time.now })
        XCTAssertEqual(overlap, .busy)
        guard case .cancelled = try gate.handoff(queued, in: ledger, clock: { time.now }) else {
            return XCTFail("Defrost must preserve the other side observed at the tap")
        }
        let count = await mock.count("sendCmd")
        XCTAssertEqual(count, 2)
    }

    func testSeatModesShareOnlyTheirOwnSeatAndRequireNewMatchingEvidence() async throws {
        try observe(#""mainDriverSeatHeatSts":0,"rbSeatVentSts":0"#)
        let heat = ComfortCommand.seat(.leftFront, mode: .heat, level: .high, duration: .ten)
        let vent = ComfortCommand.seat(.leftFront, mode: .ventilate, level: .low, duration: .ten)
        let other = ComfortCommand.seat(.rightBack, mode: .ventilate, level: .medium, duration: .ten)
        let executor = makeExecutor(mock)
        let first = try await executor.execute(bound(heat))
        let second = try await executor.execute(bound(vent))
        let third = try await executor.execute(bound(other))
        XCTAssertEqual([first.status, second.status, third.status], [.accepted, .busy, .accepted])
        let sameTime = try observe(#""mainDriverSeatHeatSts":3"#)
        XCTAssertEqual(sameTime.comfort?[.leftFront, .heat], .off)
        // The seat stays enabled while the heat command is open; the gate refuses a second send.
        XCTAssertTrue(allowed(vent, sameTime))
        let blocked = try await executor.execute(bound(vent))
        XCTAssertEqual(blocked.status, .busy)
        clock.advance(1)
        let partial = try observe(#""mainDriverSeatHeatSts":2,"rbSeatVentSts":2"#)
        XCTAssertEqual(partial.comfortControls?[.leftFrontSeat]?.phase, .accepted)
        XCTAssertNil(partial.comfortControls?[.rightBackSeat])
        clock.advance(1)
        let matched = try observe(#""mainDriverSeatHeatSts":3"#)
        XCTAssertTrue(allowed(vent, matched))
        XCTAssertNil(matched.comfortControls)
        XCTAssertEqual(try ledger.load().entries.map(\.phase), [.confirmed, .confirmed])
        let count = await mock.count("sendCmd")
        XCTAssertEqual(count, 2)
    }

    func testWindowBatchExcludesOverlapsInBothDirectionsAndNeedsBothMeasurements() async throws {
        try observe(#""lfWinPosnSts":1,"rfWinPosnSts":1,"lbWinPosnSts":1,"rbWinPosnSts":1"#)
        let time = clock
        let executor = makeExecutor(mock, clock: { time.now })
        let pair = try bound(.windows(.ventPair))
        let first = try await executor.execute(pair)
        let duplicate = try await executor.execute(pair)
        let single = try await executor.execute(bound(.windows(.closeRightBack)))
        XCTAssertEqual([first.status, duplicate.status, single.status], [.accepted, .busy, .busy])
        clock.advance(1)
        let left = try observe(#""lfWinPosnSts":2"#)
        XCTAssertNil(left.windowsClosed)
        XCTAssertTrue(allowed(.windows(.closeLeftFront), left))
        XCTAssertTrue(allowed(.windows(.closeRightBack), left))
        XCTAssertTrue(allowed(.seat(.rightFront, mode: .heat, level: .low, duration: .ten), left))
        clock.advance(1)
        let right = try observe(#""rbWinPosnSts":2"#)
        XCTAssertEqual(right.comfortControls?[.windowPair]?.phase, .accepted)
        clock.advance(1)
        let both = try observe(#""lfWinPosnSts":2,"rbWinPosnSts":2"#)
        XCTAssertNil(both.comfortControls)
        let member = try await executor.execute(bound(.windows(.closeLeftFront)))
        let overlap = try await executor.execute(bound(.windows(.closePair)))
        XCTAssertEqual([member.status, overlap.status], [.accepted, .busy])
        let count = await mock.count("sendCmd")
        XCTAssertEqual(count, 2)
    }

    func testUnknownAdjustmentHasNoRetryOrFalseConfirmationAndExpiresAtSixtySeconds() async throws {
        try observe(#""airConditionSts":1"#)
        let transport = MockTransport { _ in (503, "") }
        let time = clock
        let executor = makeExecutor(transport, clock: { time.now })
        let edit = try bound(adjust)
        let result = try await executor.execute(edit)
        XCTAssertEqual(result.status, .unknown)
        clock.advance(59)
        let pending = try observe(#""cbnTemp":28,"airConditionSts":1"#)
        XCTAssertNil(pending.nextConfirmationAtMs)
        XCTAssertEqual(pending.comfortControls?[.airConditioner]?.phase, .unknown)
        let blocked = try await executor.execute(bound(adjust))
        XCTAssertEqual(blocked.status, .busy)
        clock.advance(1)
        let replay = try await executor.execute(edit)
        XCTAssertEqual(replay.status, .cancelled)
        let expired = try observe(#""airConditionSts":1"#)
        XCTAssertTrue(allowed(adjust, expired))
        let count = await transport.count()
        XCTAssertEqual(count, 1)
    }

    func testOldOperationCannotFollowVehicleSwitch() async throws {
        try observe(#""airConditionSts":1"#)
        let action = try bound(clean)
        try store.seed(Fixture.session(epoch: "replacement", vin: Fixture.otherVIN))
        do {
            _ = try await makeExecutor(mock).execute(action)
            XCTFail("Owner changed")
        } catch SessionIdentityFailure.stale { }
        let state = try ledger.load()
        XCTAssertNil(state.snapshot)
        XCTAssertNil(state.observed)
        XCTAssertTrue(state.entries.isEmpty)
        let count = await mock.count()
        XCTAssertEqual(count, 0)
    }
}
