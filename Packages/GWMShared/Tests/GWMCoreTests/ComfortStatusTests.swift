import Foundation
import XCTest
@testable import GWMCore

final class ComfortStatusTests: XCTestCase {
    func testStatusReadsClimateAndIndependentSeatsFromStringifiedGroups() throws {
        let status = #"""
        {
          "airConditionSts": "1", "airConditionAutoModEnaSts": 0,
          "cbnTemp": "17.5,℃", "frontFrost": 0, "backFrost": 1,
          "airCleanSts": 1, "cabinClean": 0, "gripHeatSts": 1,
          "seat": "{\"mainDriverSeatHeatSts\":2,\"viceSeatVentSts\":3,\"lbSeatVentSts\":1,\"rbSeatHeatSts\":0}",
          "windows": {"lfWinPosnSts": 2, "rbWinPosnSts": "1"}
        }
        """#
        let result = VehicleStatusParser.parse(payload: .object([
            "vehicleStatusInfo": .string(status), "acquisitionTime": .number(1000)
        ]), code: "0")
        let sample = try XCTUnwrap(result.snapshot)
        let values = try XCTUnwrap(sample.comfort)
        XCTAssertEqual(values[.airConditioner], true)
        XCTAssertEqual(values[.automatic], false)
        XCTAssertEqual(values[.frontDefrost], false)
        XCTAssertEqual(values[.rearDefrost], true)
        XCTAssertEqual(values[.purifier], true)
        XCTAssertEqual(values[.cabinClean], false)
        XCTAssertEqual(values[.steeringHeat], true)
        XCTAssertEqual(values[.leftFront, .heat], .medium)
        XCTAssertNil(values[.leftFront, .ventilate])
        XCTAssertEqual(values[.rightFront, .ventilate], .high)
        XCTAssertEqual(values[.leftBack, .ventilate], .low)
        XCTAssertEqual(values[.rightBack, .heat], .off)
        XCTAssertEqual(values[windowOpen: .leftFront], true)
        XCTAssertEqual(values[windowOpen: .rightBack], false)
        XCTAssertNil(values[windowOpen: .rightFront])
        XCTAssertNil(sample.windowsClosed)
        XCTAssertEqual(sample.cabinTemperatureC, 17.5)
        XCTAssertEqual(try JSONDecoder().decode(VehicleSnapshot.self, from: JSONEncoder().encode(sample)), sample)
    }

    func testFlatStatusRejectsBadFlagsLevelsAndWindowSentinels() throws {
        let json = #"""
        {"data":{"airConditionSts":2,"frontFrost":1.2,"backFrost":true,"airCleanSts":-1,
         "steerWheelHeat":0,"gripHeatSts":1,"viceSeatHeatSts":3.1,"mainDriverSeatVentSts":-1,
         "lbSeatHeatSts":4,"rbSeatVentSts":"2,档","lfWinPosnSts":4,"rfWinPosnSts":1.4,
         "lbWinPosnSts":1,"rbWinPosnSts":2}}
        """#
        let sample = try XCTUnwrap(VehicleStatusParser.parse(Data(json.utf8)).snapshot)
        let values = try XCTUnwrap(sample.comfort)
        XCTAssertNil(values[.airConditioner])
        XCTAssertNil(values[.frontDefrost])
        XCTAssertNil(values[.rearDefrost])
        XCTAssertNil(values[.purifier])
        XCTAssertEqual(values[.steeringHeat], false)
        XCTAssertNil(values[.leftFront, .ventilate])
        XCTAssertNil(values[.rightFront, .heat])
        XCTAssertNil(values[.leftBack, .heat])
        XCTAssertEqual(values[.rightBack, .ventilate], .medium)
        XCTAssertNil(values[windowOpen: .leftFront])
        XCTAssertNil(values[windowOpen: .rightFront])
        XCTAssertEqual(values[windowOpen: .leftBack], false)
        XCTAssertEqual(values[windowOpen: .rightBack], true)
        XCTAssertNil(sample.windowsClosed)
    }

    func testLegacyRecordsStillDecodeWithoutComfort() throws {
        let decoder = JSONDecoder()
        let oldSample = try decoder.decode(VehicleSnapshot.self, from: Data(#"{"capturedAtMs":1000,"locked":true}"#.utf8))
        XCTAssertNil(oldSample.comfort)
        let oldCard = #"""
        {"schemaVersion":2,"version":9,"generatedAtMs":1000,"identity":{},"phase":"accepted",
         "target":{"locked":false},"stale":true}
        """#
        let projection = try decoder.decode(WidgetProjection.self, from: Data(oldCard.utf8))
        XCTAssertNil(projection.comfort)
        XCTAssertNil(projection.comfortControls)
        XCTAssertNil(projection.target?.comfort)
        XCTAssertEqual(projection.displayLocked(), false)
    }
}
