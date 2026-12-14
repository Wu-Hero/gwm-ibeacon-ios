import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class ComfortCommandTests: XCTestCase {
    func testStableLegacyStringsAndEveryParameterizedCommandRoundTrips() throws {
        let legacy = ["unlock", "lock", "openTrunk", "closeTrunk", "find", "startEngine", "stopEngine",
                      "enableSentinel", "disableSentinel"]
        XCTAssertEqual(VehicleCommand.allCases.prefix(legacy.count).map(\.rawValue), legacy)
        XCTAssertEqual(Set(VehicleCommand.allCases.map(\.rawValue)).count, VehicleCommand.allCases.count)
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        for command in VehicleCommand.allCases {
            XCTAssertEqual(VehicleCommand(rawValue: command.rawValue), command)
            let data = try encoder.encode(command)
            XCTAssertEqual(try decoder.decode(String.self, from: data), command.rawValue)
            XCTAssertEqual(try decoder.decode(VehicleCommand.self, from: data), command)
        }
        XCTAssertNil(VehicleCommand(rawValue: "comfort.windows.ventRightFront"))
        XCTAssertNil(VehicleCommand(rawValue: "comfort.air.start.23.15"))
        XCTAssertNil(VehicleCommand(rawValue: "comfort.seat.leftFront.heat.4.15"))
        XCTAssertThrowsError(try decoder.decode(VehicleCommand.self, from: Data(#""unknown""#.utf8)))
        XCTAssertEqual(VehicleActionPolicy.widgetCommands,
                       [.unlock, .lock, .find, .openTrunk, .closeTrunk, .enableSentinel, .disableSentinel])
    }

    func testLegacyLedgerStillDecodes() throws {
        let json = #"""
        {"schemaVersion":2,"version":4,"identity":{"vin":"ABC12345678901234","ssoId":"user","identityEpoch":"first"},
         "entries":[{"id":"original","resource":"locked","command":"lock","createdAtMs":1,
                     "target":{"locked":true},"phase":"confirmed"}]}
        """#
        let ledger = try JSONDecoder().decode(CommandLedger.self, from: Data(json.utf8))
        let entry = try XCTUnwrap(ledger.entries.first)
        XCTAssertEqual(VehicleCommand(rawValue: entry.command), .lock)
        XCTAssertEqual(entry.target?.locked, true)
        XCTAssertFalse(entry.isOpen)
    }

    private func check(_ action: ComfortCommand, _ json: String, line: UInt = #line) throws {
        let request = try CommandEndpoint.sendCmd(vin: Fixture.vin, command: .comfort(action), seqNo: "fixture")
        let body = try JSONValue.from(data: XCTUnwrap(request.body))
        XCTAssertEqual(body.value(at: "instructions"), try JSONValue.from(data: Data(json.utf8)), line: line)
        XCTAssertTrue(request.requiresSecurityToken, line: line)
    }

    func testClimateInstructionsPreserveWireTypesAndUnchangedDefrostSide() throws {
        XCTAssertEqual(ClimateDuration.allCases.map(\.rawValue), [0, 10, 15, 30])
        XCTAssertEqual((16...32).map { ClimateTemperature.nearest(to: Double($0)).rawValue },
                       [16, 17, 18, 18, 20, 20, 22, 22, 24, 24, 26, 26, 28, 28, 30, 30, 32])
        try check(.airConditioner(.start, temperature: .c22, duration: .vehicleDefault),
                  #"{"0x04":{"airConditioner":{"switchOrder":"1","temperature":"22","operationTime":"0"}}}"#)
        try check(.airConditioner(.adjust, temperature: .c28, duration: .thirty),
                  #"{"0x04":{"airConditioner":{"switchOrder":"1","temperature":"28","operationTime":"30"}}}"#)
        try check(.airConditioner(.stop, temperature: .c18, duration: .ten),
                  #"{"0x04":{"airConditioner":{"switchOrder":"2","temperature":"18","operationTime":"10"}}}"#)
        try check(.defrost(.front, on: false, otherOn: true, duration: .fifteen),
                  #"{"0x0B":{"defrost":{"switchOrder":"1","defrostFront":0,"defrostBack":1,"operationTime":"15"}}}"#)
        try check(.defrost(.rear, on: false, otherOn: false, duration: .vehicleDefault),
                  #"{"0x0B":{"defrost":{"switchOrder":"2","defrostFront":0,"defrostBack":0,"operationTime":"0"}}}"#)
        try check(.cabinClean(on: true, duration: .fifteen),
                  #"{"0x11":{"cabinClean":{"switchOrder":"1","operationTime":"15"}}}"#)
        try check(.cabinClean(on: false, duration: .thirty),
                  #"{"0x11":{"cabinClean":{"switchOrder":"2","operationTime":"0"}}}"#)
        try check(.purifier(on: true, duration: .ten),
                  #"{"0x0C":{"airPurifier":{"switchOrder":"1","operationTime":"10"}}}"#)
        try check(.steeringHeat(on: false, duration: .vehicleDefault),
                  #"{"0x19":{"steerWheelHeat":{"switchOrder":"2","operationTime":"0"}}}"#)
    }

    func testEverySeatInstructionIsIndependentAndUsesBooleanOption() {
        for corner in VehicleCorner.allCases {
            for mode in SeatMode.allCases {
                for level in SeatLevel.allCases {
                    let action = ComfortCommand.seat(corner, mode: mode, level: level, duration: .fifteen)
                    let fields = action.instructions.object(at: "0x0A")?["seat"]
                    XCTAssertEqual(fields, .object([
                        "operationTime": .string("15"), "switchOrder": .string(level == .off ? "2" : "1"),
                        "operationMode": .string(mode == .heat ? "1" : "2"),
                        corner.rawValue: .number(Double(level.rawValue)), corner.rawValue + "Option": .bool(true)
                    ]))
                    XCTAssertEqual(action.target?[corner, mode], level)
                }
            }
        }
    }

    func testOnlySupportedWindowDirectionsAndExactlyRequestedFields() throws {
        XCTAssertEqual(WindowAction.allCases.count, 6)
        XCTAssertNil(VehicleCommand(rawValue: "comfort.windows.closeRightFront"))
        XCTAssertNil(VehicleCommand(rawValue: "comfort.windows.closeLeftBack"))
        for key in ["rightFrontWindow", "leftBackWindow"] {
            let legacy = try JSONDecoder().decode(CommandLedgerEntry.Resource.self, from: JSONEncoder().encode(key))
            XCTAssertEqual(legacy.rawValue, key)
        }
        try check(.windows(.closeLeftFront), #"{"0x08":{"window":{"leftFront":0}}}"#)
        try check(.windows(.closeRightBack), #"{"0x08":{"window":{"rightBack":0}}}"#)
        try check(.windows(.ventLeftFront), #"{"0x08":{"window":{"leftFront":4}}}"#)
        try check(.windows(.ventRightBack), #"{"0x08":{"window":{"rightBack":4}}}"#)
        try check(.windows(.ventPair), #"{"0x08":{"window":{"leftFront":4,"rightBack":4}}}"#)
        try check(.windows(.closePair), #"{"0x08":{"window":{"leftFront":0,"rightBack":0}}}"#)
    }
}
