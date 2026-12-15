import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class ControlDisplayTests: XCTestCase {
    private let base: Int64 = 1_760_000_000_000
    private let owner = ProjectionIdentity(vin: String(repeating: "A", count: 17), ssoId: "fixture",
                                           identityEpoch: "first")

    private func ledger(comfort: VehicleComfort? = nil) -> CommandLedger {
        var state = CommandLedger(identity: owner)
        if let comfort {
            ProjectionBuilder.merge(.init(capturedAtMs: base - 5_000, comfort: comfort),
                                    into: &state, identity: owner, nowMs: base)
        }
        return state
    }

    private func entry(_ command: VehicleCommand, phase: WidgetProjection.Phase = .pending,
                       id: String = "op") -> CommandLedgerEntry {
        var entry = CommandLedgerEntry(id: id, resource: command.ledgerResource, command: command.rawValue,
                                       phase: phase, target: command.observedTarget, createdAtMs: base)
        entry.identity = owner
        entry.source = .app
        entry.baselineAtMs = base - 5_000
        entry.deadlineMs = base + 60_000
        switch phase {
        case .pending: break
        case .sending, .unknown: entry.sentAtMs = base
        case .accepted, .rejected: entry.sentAtMs = base; entry.receiptAtMs = base + 100
        default: break
        }
        if phase == .rejected { entry.settledAtMs = base + 100 }
        if phase == .confirmed || phase == .unconfirmed || phase == .cancelled {
            entry.sentAtMs = base
            entry.settledAtMs = base + 100
        }
        return entry
    }

    private func shown(_ value: WidgetProjection) -> VehicleComfort {
        value.presentedComfort(measured: VehicleActionPolicy.measuredComfort(
            in: value, at: Date(timeIntervalSince1970: Double(base + 500) / 1_000)))
    }

    func testPendingTargetShowsBeforeTheGatewayAnswers() throws {
        for phase in [WidgetProjection.Phase.pending, .sending, .accepted] {
            var state = ledger()
            state.entries = [entry(.enableSentinel, phase: phase)]
            let value = try XCTUnwrap(ProjectionBuilder.build(state, nowMs: base + 500))
            XCTAssertNil(value.sentinelOn)
            XCTAssertEqual(value.displaySentinelOn(), true, "\(phase)")
            XCTAssertEqual(value.sentinelControl?.optimisticValue, true)
        }
    }

    func testSettledOrUnansweredPhasesRollBack() throws {
        for phase in [WidgetProjection.Phase.rejected, .cancelled, .unknown, .unconfirmed, .confirmed] {
            var state = ledger()
            state.entries = [entry(.enableSentinel, phase: phase)]
            let value = try XCTUnwrap(ProjectionBuilder.build(state, nowMs: base + 500))
            XCTAssertNil(value.sentinelControl?.optimisticValue, "\(phase) must not show a target")
            XCTAssertNil(value.displaySentinelOn(), "\(phase) falls back to the measured value")
        }
    }

    func testPendingComfortControlCarriesTheWholeTarget() throws {
        var state = ledger()
        state.entries = [entry(.comfort(.seat(.rightBack, mode: .heat, level: .low, duration: .fifteen)))]
        let value = try XCTUnwrap(ProjectionBuilder.build(state, nowMs: base + 500))
        let control = try XCTUnwrap(value.comfortControls?[.rightBackSeat])
        XCTAssertEqual(control.phase, .pending)
        XCTAssertEqual(control.optimisticComfort?[.rightBack, .heat], .low)
    }

    func testComfortTargetAppliesUntilAMeasuredValueReplacesIt() throws {
        var measured = VehicleComfort()
        measured[.leftFront, .heat] = .medium
        measured[windowOpen: .leftFront] = false
        measured[.airConditioner] = false
        var state = ledger(comfort: measured)
        state.entries = [
            entry(.comfort(.seat(.leftFront, mode: .ventilate, level: .high, duration: .fifteen))),
            entry(.comfort(.windows(.ventLeftFront)), id: "window"),
            entry(.comfort(.airConditioner(.start, temperature: .c22, duration: .fifteen)), id: "air")
        ]
        let value = try XCTUnwrap(ProjectionBuilder.build(state, nowMs: base + 500))
        let presented = shown(value)
        XCTAssertEqual(presented[.leftFront, .ventilate], .high)
        // Heat and ventilation share one seat: turning ventilation on clears the heat row.
        XCTAssertEqual(presented[.leftFront, .heat], .off)
        XCTAssertEqual(presented[windowOpen: .leftFront], true)
        XCTAssertEqual(presented[.airConditioner], true)
    }

    func testRejectedComfortCommandReturnsThePreviousReadings() throws {
        var measured = VehicleComfort()
        measured[.leftFront, .heat] = .medium
        var state = ledger(comfort: measured)
        state.entries = [entry(.comfort(.seat(.leftFront, mode: .ventilate, level: .high, duration: .fifteen)),
                               phase: .rejected)]
        let value = try XCTUnwrap(ProjectionBuilder.build(state, nowMs: base + 500))
        let presented = shown(value)
        XCTAssertEqual(presented[.leftFront, .heat], .medium)
        XCTAssertNil(presented[.leftFront, .ventilate])
    }

    func testInFlightCommandUsesTheWidgetFields() {
        let bare = WidgetProjection(version: 0, generatedAtMs: base, identity: owner)
        XCTAssertEqual(bare.applyingPending(.lock, at: base).displayLocked(), true)
        XCTAssertEqual(bare.applyingPending(.unlock, at: base).displayLocked(), false)
        XCTAssertEqual(bare.applyingPending(.openTrunk, at: base).displayTrunkOpen(), true)
        XCTAssertEqual(bare.applyingPending(.closeTrunk, at: base).displayTrunkOpen(), false)
        XCTAssertEqual(bare.applyingPending(.enableSentinel, at: base).displaySentinelOn(), true)
        XCTAssertEqual(bare.applyingPending(.disableSentinel, at: base).displaySentinelOn(), false)

        let seat = bare.applyingPending(.comfort(.seat(.rightBack, mode: .heat, level: .low, duration: .fifteen)),
                                        at: base)
        XCTAssertEqual(shown(seat)[.rightBack, .heat], .low)

        let window = bare.applyingPending(.comfort(.windows(.ventRightBack)), at: base)
        XCTAssertEqual(shown(window)[windowOpen: .rightBack], true)

        let air = bare.applyingPending(.comfort(.airConditioner(.start, temperature: .c22, duration: .fifteen)),
                                       at: base)
        XCTAssertEqual(shown(air)[.airConditioner], true)

        // A set-point adjustment never invents a power state.
        let adjust = bare.applyingPending(.comfort(.airConditioner(.adjust, temperature: .c24, duration: .fifteen)),
                                          at: base)
        XCTAssertNil(shown(adjust)[.airConditioner])
    }

    func testEngineDisplayFollowsTheTargetUntilItExpires() {
        let bare = WidgetProjection(version: 0, generatedAtMs: base, identity: owner)
        XCTAssertEqual(bare.displayEngineRunning(measured: false), false)
        XCTAssertEqual(bare.applyingPending(.startEngine, at: base).displayEngineRunning(measured: false), true)
        XCTAssertEqual(bare.applyingPending(.stopEngine, at: base).displayEngineRunning(measured: true), false)
        var accepted = bare
        accepted.engineTarget = .init(running: true, acceptedAtMs: base)
        accepted.engineSampleAtMs = base - 5_000
        accepted.engineRunning = false
        XCTAssertEqual(accepted.displayEngineRunning(measured: false), true)
        // Once the window has passed the property is gone and the measured value shows again.
        XCTAssertEqual(bare.displayEngineRunning(measured: accepted.engineRunning), false)
    }
}
