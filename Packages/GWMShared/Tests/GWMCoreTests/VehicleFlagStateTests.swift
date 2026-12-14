import Foundation
import XCTest
@testable import GWMCore

final class VehicleFlagStateTests: XCTestCase {
    func testSafeWhenTrueMapsBothReadingsAndKeepsMissingUnknown() {
        XCTAssertEqual(VehicleFlagState(safeWhenTrue: true), .safe)
        XCTAssertEqual(VehicleFlagState(safeWhenTrue: false), .attention)
        XCTAssertEqual(VehicleFlagState(safeWhenTrue: nil), .unknown)
        XCTAssertFalse(VehicleFlagState(safeWhenTrue: nil).isKnown)
    }

    func testAttentionWhenTrueInvertsThePolarityWithoutGuessing() {
        XCTAssertEqual(VehicleFlagState(attentionWhenTrue: true), .attention)
        XCTAssertEqual(VehicleFlagState(attentionWhenTrue: false), .safe)
        XCTAssertEqual(VehicleFlagState(attentionWhenTrue: nil), .unknown)
    }

    func testUnknownIsDistinctFromEveryKnownReading() {
        let known = VehicleFlagState.allCases.filter(\.isKnown)
        XCTAssertEqual(known, [.safe, .attention])
        XCTAssertEqual(VehicleFlagState.allCases.count, 3)
        XCTAssertNotEqual(VehicleFlagState.unknown, VehicleFlagState(safeWhenTrue: false))
    }
}
