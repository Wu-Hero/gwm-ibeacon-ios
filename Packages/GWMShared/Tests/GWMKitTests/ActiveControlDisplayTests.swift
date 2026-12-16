import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class ActiveControlDisplayTests: XCTestCase {
    private let base: Int64 = 1_760_000_000_000
    private let owner = ProjectionIdentity(vin: String(repeating: "A", count: 17), ssoId: "fixture",
                                           identityEpoch: "first")

    private func emptyComfort() -> VehicleComfort { VehicleComfort() }

    private func at(_ offsetMs: Int64) -> Date {
        Date(timeIntervalSince1970: Double(base + offsetMs) / 1_000)
    }

    func testMeasuredAttentionStatesAppearAndRestingStatesDoNot() {
        let value = WidgetProjection(version: 1, generatedAtMs: base, identity: owner,
                                     windowsClosed: false, locked: false, trunkOpen: true,
                                     sentinelOn: true)
        let active = value.activeControls(snapshot: nil, measuredComfort: emptyComfort(), engineRunning: nil)
        XCTAssertEqual(active, [
            .init(kind: .lock), .init(kind: .windows), .init(kind: .trunk), .init(kind: .sentinel)
        ])
        XCTAssertEqual(value.activeControls(snapshot: nil, measuredComfort: emptyComfort(),
                                            engineRunning: false), active)
        let resting = WidgetProjection(version: 1, generatedAtMs: base, identity: owner,
                                       windowsClosed: true, locked: true, trunkOpen: false, sentinelOn: false)
        XCTAssertEqual(resting.activeControls(snapshot: nil, measuredComfort: emptyComfort(),
                                              engineRunning: false), [])
    }

    func testInFlightTargetsShowOnTheStrip() {
        let bare = WidgetProjection(version: 1, generatedAtMs: base, identity: owner, locked: true)
        let unlocking = bare.applyingPending(.unlock, at: base)
        XCTAssertEqual(unlocking.activeControls(snapshot: nil, measuredComfort: emptyComfort(),
                                                engineRunning: nil), [.init(kind: .lock)])
        let trunk = bare.applyingPending(.openTrunk, at: base)
        XCTAssertEqual(trunk.activeControls(snapshot: nil, measuredComfort: emptyComfort(),
                                            engineRunning: nil), [.init(kind: .trunk)])
        let seat = bare.applyingPending(.comfort(.seat(.rightBack, mode: .heat, level: .low, duration: .fifteen)),
                                        at: base)
        XCTAssertEqual(seat.activeControls(snapshot: nil, measuredComfort: emptyComfort(),
                                           engineRunning: nil),
                       [.init(kind: .seat(.rightBack, .heat), level: .low)])
        let engine = bare.applyingPending(.startEngine, at: base)
        XCTAssertEqual(engine.activeControls(snapshot: nil, measuredComfort: emptyComfort(),
                                             engineRunning: false), [.init(kind: .engine)])
    }

    func testRetainedComfortStaysVisibleWhileFutureReadingsAreFiltered() {
        var measured = VehicleComfort()
        measured[.airConditioner] = true
        measured[.leftFront, .heat] = .high
        var ledger = CommandLedger(identity: owner)
        ProjectionBuilder.merge(.init(capturedAtMs: base - 600_000, comfort: measured),
                                into: &ledger, identity: owner, nowMs: base)
        let value = ProjectionBuilder.build(ledger, nowMs: base)!
        // Older but valid readings are retained, exactly as the control page displays them.
        let retained = VehicleActionPolicy.measuredComfort(in: value, at: at(0))
        XCTAssertEqual(value.activeControls(snapshot: nil, measuredComfort: retained, engineRunning: nil), [
            .init(kind: .climate(.airConditioner)),
            .init(kind: .seat(.leftFront, .heat), level: .high)
        ])

        // A reading sampled after the injected clock is not usable evidence.
        var futureComfort = VehicleComfort()
        futureComfort[.airConditioner] = true
        let future = WidgetProjection(version: 1, sampleAtMs: base + 600_000, generatedAtMs: base,
                                      identity: owner, comfort: futureComfort)
        let usable = VehicleActionPolicy.measuredComfort(in: future, at: at(0))
        XCTAssertTrue(usable.isEmpty)
        XCTAssertEqual(future.activeControls(snapshot: nil, measuredComfort: usable, engineRunning: nil), [])
    }
}
