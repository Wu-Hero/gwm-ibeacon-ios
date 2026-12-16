import Foundation
import XCTest
@testable import GWMCore

final class VehicleActiveControlTests: XCTestCase {
    private func resolve(
        locked: Bool? = nil, windowsClosed: Bool? = nil, trunkOpen: Bool? = nil,
        engineRunning: Bool? = nil, sentinelOn: Bool? = nil, comfort: VehicleComfort? = nil
    ) -> [VehicleActiveControl] {
        VehicleActiveControls.resolve(
            locked: locked, windowsClosed: windowsClosed, trunkOpen: trunkOpen,
            engineRunning: engineRunning, sentinelOn: sentinelOn, comfort: comfort
        )
    }

    func testRestingAndUnknownStatesProduceNoControls() {
        XCTAssertEqual(resolve(), [])
        var comfort = VehicleComfort()
        comfort[.airConditioner] = false
        comfort[.cabinClean] = false
        comfort[.purifier] = false
        comfort[.frontDefrost] = false
        comfort[.rearDefrost] = false
        comfort[.steeringHeat] = false
        comfort[.leftFront, .heat] = .off
        comfort[.leftFront, .ventilate] = .off
        comfort[windowOpen: .leftFront] = false
        XCTAssertEqual(resolve(locked: true, windowsClosed: true, trunkOpen: false,
                               engineRunning: false, sentinelOn: false, comfort: comfort), [])
    }

    func testLockAndWindowsAttentionStatesEachAppear() {
        XCTAssertEqual(resolve(locked: false), [.init(kind: .lock)])
        XCTAssertEqual(resolve(windowsClosed: false), [.init(kind: .windows)])
        XCTAssertEqual(resolve(locked: true, windowsClosed: true), [])
    }

    func testCombinedOrderAndSeatLevels() {
        var comfort = VehicleComfort()
        comfort[.airConditioner] = true
        comfort[.purifier] = true
        comfort[.frontDefrost] = true
        comfort[.steeringHeat] = true
        comfort[.leftFront, .heat] = .medium
        comfort[.rightBack, .ventilate] = .low
        comfort[windowOpen: .leftFront] = true
        let result = resolve(locked: false, windowsClosed: false, trunkOpen: true,
                             engineRunning: true, sentinelOn: true, comfort: comfort)
        XCTAssertEqual(result, [
            .init(kind: .lock), .init(kind: .windows), .init(kind: .trunk), .init(kind: .engine),
            .init(kind: .sentinel), .init(kind: .climate(.airConditioner)),
            .init(kind: .climate(.purifier)), .init(kind: .climate(.frontDefrost)),
            .init(kind: .steeringHeat), .init(kind: .seat(.leftFront, .heat), level: .medium),
            .init(kind: .seat(.rightBack, .ventilate), level: .low),
            .init(kind: .windowVent(.leftFront))
        ])
    }

    func testOffSeatsClosedWindowsAndUnexposedClimateStayOut() {
        var comfort = VehicleComfort()
        comfort[.automatic] = true
        comfort[.leftBack, .heat] = .off
        comfort[.rightFront, .ventilate] = .off
        comfort[windowOpen: .rightBack] = false
        XCTAssertEqual(resolve(comfort: comfort), [])
    }

    func testClosedWindowReadingDoesNotCreateWindowVent() {
        var comfort = VehicleComfort()
        comfort[windowOpen: .leftFront] = false
        XCTAssertEqual(resolve(windowsClosed: false, comfort: comfort), [.init(kind: .windows)])
        comfort[windowOpen: .leftFront] = true
        XCTAssertEqual(resolve(windowsClosed: true, comfort: comfort), [.init(kind: .windowVent(.leftFront))])
    }
}
