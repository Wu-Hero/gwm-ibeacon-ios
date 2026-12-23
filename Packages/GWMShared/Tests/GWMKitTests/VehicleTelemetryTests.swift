import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class VehicleTelemetryTests: XCTestCase {
    private let owner = ProjectionIdentity(vin: "ABC12345678901234", ssoId: "sample", identityEpoch: "first")
    private let stamp: Int64 = 1_760_000_000_000

    private func parse(_ data: String) throws -> VehicleSnapshot {
        try XCTUnwrap(VehicleStatusParser.parse(payload: .string(data), code: "0").snapshot)
    }

    func testVehiclePlatformOptionalModelFallbackAndOldCache() throws {
        let list: JSONValue = .object(["acquireVehiclesList": .array([
            .object(["vin": .string("ABC12345678901234"), "commonModelName": .string("  "),
                     "appShowSeriesName": .string(" 蓝山 "), "modelName": .string("other"),
                     "belongPlatform": .string(" GTSP "), "vehicleNetworkType": .string("2")]),
            .object(["vin": .string("XYZ12345678901234"), "modelName": .string("高山")])
        ])])
        let cars = try VehicleListService.decodeList(list)
        XCTAssertEqual(cars.map(\.modelName), ["蓝山", "高山"])
        XCTAssertEqual(cars.first?.belongPlatform, "gtsp")
        XCTAssertEqual(cars.first?.vehicleNetworkType, 2)
        XCTAssertNil(cars.last?.belongPlatform)
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode([VehicleSummary].self, from: JSONEncoder().encode(cars)), cars)
        let legacy = try decoder.decode(VehicleSummary.self, from: Data(#"{"vin":"ABC12345678901234"}"#.utf8))
        XCTAssertNil(legacy.vehicleNetworkType)
    }

    func testEnergyUnitsTimePrecedenceAndPartialRange() throws {
        let sample = try parse(#"""
        {"acquisitionTime":"1760000000000","remainElectricPercent":"12,%","vehicleStatusInfo":{
          "acquisitionTime":1760000001000,"vehFuelTotDistance":"6484,km","mileage":"36900km",
          "charge":"{\"powerBatteryPercent\":\"70,%\",\"evContnsDistance\":126,\"preMileage\":\"136,km\"}",
          "remainOil":"11,L","cbnTemp":"0,℃"}}
        """#)
        XCTAssertEqual(sample.capturedAtMs, stamp)
        XCTAssertEqual(sample.mileageKm, 36900)
        XCTAssertEqual(sample.fuelMileageKm, 6484)
        XCTAssertEqual(sample.batteryPercent, 70)
        XCTAssertEqual(sample.fuelLiters, 11)
        XCTAssertEqual(sample.totalRangeKm, 262)
        XCTAssertEqual(sample.cabinTemperatureC, 0)
        var state = CommandLedger(identity: owner)
        ProjectionBuilder.merge(sample, into: &state, identity: owner, nowMs: stamp)
        XCTAssertEqual(state.observed?.rangeKm, 262)
        XCTAssertEqual(state.observed?.fuelRangeKm, 136)
        ProjectionBuilder.merge(.init(capturedAtMs: stamp + 1, evRangeKm: 0), into: &state, identity: owner, nowMs: stamp + 1)
        XCTAssertNil(state.observed?.rangeKm)
        XCTAssertNil(state.snapshot?.totalRangeKm)
        XCTAssertEqual(state.snapshot?.sampleTimesMs?["fuelRange"], stamp)
        XCTAssertEqual(state.observed?.evRangeKm, 0)
        ProjectionBuilder.merge(sample, into: &state, identity: owner, nowMs: stamp + 2)
        XCTAssertNil(state.observed?.rangeKm)
        XCTAssertEqual(state.observed?.evRangeKm, 0)
    }

    func testMalformedAndAccessoryReadingsCannotBecomeEnergy() throws {
        let sample = try parse(#"""
        {"vehicleStatusInfo":{"acquisitionTime":1760000000000,"remainElectricPercent":87,
          "remainOil":"11,%","preMileage":"136,L","evContnsDistance":"-1,km","cbnTemp":"0,°C",
          "tireTemp":{"lfTireTempVal":"-4,℃","rfTireTempVal":"12,kPa"}}}
        """#)
        XCTAssertEqual(sample.capturedAtMs, stamp)
        XCTAssertNil(sample.batteryPercent)
        XCTAssertNil(sample.fuelLiters)
        XCTAssertNil(sample.fuelRangeKm)
        XCTAssertNil(sample.evRangeKm)
        XCTAssertEqual(sample.tires?.leftFrontC, -4)
        XCTAssertNil(sample.tires?.rightFrontC)
        let zero = try parse(#"{"acquisitionTime":1760000000000,"powerBatteryPercent":0,"preMileage":0,"evContnsDistance":0}"#)
        XCTAssertEqual(zero.batteryPercent, 0)
        XCTAssertEqual(zero.totalRangeKm, 0)
        XCTAssertNil(try parse(#"{"powerBatteryPercent":"101,%"}"#).batteryPercent)
    }

    func testDisabledLocationDropsAddressWhilePartialCoordinatesNeverCombine() throws {
        let partial = try parse(#"{"latitude":30,"vehicleStatusInfo":{"longitude":120}}"#)
        XCTAssertNil(partial.latitude)
        XCTAssertNil(partial.longitude)
        var state = CommandLedger(identity: owner)
        ProjectionBuilder.merge(.init(capturedAtMs: stamp, latitude: 30, longitude: 120),
                                into: &state, identity: owner, nowMs: stamp)
        state.observed?.address = "旧地址"
        state.observed?.addressLocale = WidgetProjection.addressMarker
        let off = try parse(#"{"acquisitionTime":1760000000001,"gpsSwitchOn":false,"latitude":30,"longitude":120}"#)
        ProjectionBuilder.merge(off, into: &state, identity: owner, nowMs: stamp + 1)
        XCTAssertNil(state.observed?.address)
        XCTAssertNil(state.observed?.addressLocale)
        XCTAssertNil(state.addressAnchor)
        XCTAssertNil(ProjectionBuilder.build(state, nowMs: stamp + 1)?.widgetAddress)
        XCTAssertNil(state.snapshot?.latitude)
        XCTAssertNil(state.snapshot?.longitude)
    }

    func testSecondsAndOutOfRangeWallClockDoNotBecomeA1970Sample() throws {
        XCTAssertNil(try parse(#"{"acquisitionTime":1760000000,"mileage":1}"#).capturedAtMs)
        XCTAssertNil(try parse(#"{"acquisitionTime":999999999999999}"#).capturedAtMs)
        let nested = try parse(#"{"acquisitionTime":0,"vehicleStatusInfo":{"acquisitionTime":"1760000000000"}}"#)
        XCTAssertEqual(nested.capturedAtMs, stamp)
    }

    func testEngineDoesNotGuessRunningFromNonzeroCodes() throws {
        XCTAssertEqual(try parse(#"{"engineSts":"0"}"#).engineRunning, false)
        XCTAssertEqual(try parse(#"{"engineSts":4,"power":"0"}"#).engineRunning, false)
        for raw in [1, 4, 5, 101] {
            XCTAssertNil(try parse("{\"engineSts\":\(raw),\"power\":1}").engineRunning)
        }
    }
}
