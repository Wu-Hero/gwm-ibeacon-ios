import Foundation
import XCTest
@testable import GWMCore

final class VehicleStatusParserTests: XCTestCase {
    func testParsesDocumentedShapeAndUnits() throws {
        let json = """
        {
          "code": "000000",
          "data": {
            "acquisitionTime": 1710000000000,
            "latitude": 31.123,
            "longitude": 121.456,
            "vehicleStatusInfo": {
              "powerBatteryPercent": "80,%",
              "evContnsDistance": "420,km",
              "remainOil": "30,L",
              "cbnTemp": "22.5,℃",
              "vehicleSpeed": "0,km/h",
              "sentinelModests": 0,
              "mainDrveDoorLockSts": 0,
              "backDoorSts": 0,
              "tirePress": {
                "lfTirePressVal": 240,
                "rfTirePressVal": 241,
                "lbTirePressVal": 242,
                "rbTirePressVal": 243,
                "lfTirePressIndcrSts": 0
              },
              "tireTemp": { "lfTireTempVal": 25, "rfTireTempVal": 26, "lbTireTempVal": 27, "rbTireTempVal": 28 },
              "windows": { "lfWinPosnSts": 1, "rfWinPosnSts": 1, "lbWinPosnSts": 1, "rbWinPosnSts": 1 }
            }
          }
        }
        """
        let result = VehicleStatusParser.parse(Data(json.utf8))
        XCTAssertEqual(result.code, "000000")
        let snapshot = try XCTUnwrap(result.snapshot)
        XCTAssertEqual(snapshot.capturedAtMs, 1_710_000_000_000)
        XCTAssertEqual(snapshot.batteryPercent, 80)
        XCTAssertEqual(snapshot.evRangeKm, 420)
        XCTAssertEqual(snapshot.fuelLiters, 30)
        XCTAssertEqual(snapshot.cabinTemperatureC, 22.5)
        XCTAssertEqual(snapshot.speedKmh, 0)
        XCTAssertEqual(snapshot.locked, true)
        XCTAssertEqual(snapshot.trunkOpen, false)
        XCTAssertEqual(snapshot.sentinelOn, false)
        XCTAssertEqual(snapshot.windowsClosed, true)
        XCTAssertEqual(snapshot.tires?.leftFrontKPa, 240)
        XCTAssertEqual(snapshot.tires?.allNormal, true)
        let latitude = try XCTUnwrap(snapshot.latitude)
        let longitude = try XCTUnwrap(snapshot.longitude)
        XCTAssertEqual(latitude, 31.123, accuracy: 0.0001)
        XCTAssertEqual(longitude, 121.456, accuracy: 0.0001)
    }

    func testParsesStringifiedPayloadsAndMissingValues() throws {
        let statusObject: [String: Any] = [
            "mainDrveDoorLockSts": 1,
            "backDoorSts": 1,
            "windows": ["lfWinPosnSts": 2, "rfWinPosnSts": 2, "lbWinPosnSts": 2, "rbWinPosnSts": 2],
        ]
        let statusData = try JSONSerialization.data(withJSONObject: statusObject)
        let statusString = try XCTUnwrap(String(data: statusData, encoding: .utf8))
        let dataObject: [String: Any] = ["acquisitionTime": "1710000000000", "vehicleStatusInfo": statusString]
        let dataData = try JSONSerialization.data(withJSONObject: dataObject)
        let dataString = try XCTUnwrap(String(data: dataData, encoding: .utf8))
        let rootData = try JSONSerialization.data(withJSONObject: ["code": 0, "data": dataString])

        let result = VehicleStatusParser.parse(rootData)
        XCTAssertEqual(result.code, "0")
        let snapshot = try XCTUnwrap(result.snapshot)
        XCTAssertEqual(snapshot.capturedAtMs, 1_710_000_000_000)
        XCTAssertEqual(snapshot.locked, false)
        XCTAssertEqual(snapshot.trunkOpen, true)
        XCTAssertEqual(snapshot.windowsClosed, false)
        XCTAssertNil(snapshot.speedKmh)
        XCTAssertNil(snapshot.batteryPercent)
        XCTAssertNil(snapshot.cabinTemperatureC)
    }

    func testMissingWindowsStayUnknown() throws {
        let json = """
        {"code":"000000","data":{"vehicleStatusInfo":{"mainDrveDoorLockSts":0,"backDoorSts":0}}}
        """
        let snapshot = try XCTUnwrap(VehicleStatusParser.parse(Data(json.utf8)).snapshot)
        XCTAssertEqual(snapshot.locked, true)
        XCTAssertNil(snapshot.windowsClosed)
        XCTAssertNil(snapshot.tires)
    }

    func testInvalidAndMissingData() {
        XCTAssertEqual(VehicleStatusParser.parse(Data("not json".utf8)).issue, "invalid-json")
        XCTAssertEqual(VehicleStatusParser.parse(Data("{\"code\":\"000000\"}".utf8)).issue, "missing-data")
    }

    func testUnitNumberRejectsDashAndParsesSuffixes() {
        XCTAssertEqual(UnitNumber.double(from: "250,kPa"), 250)
        XCTAssertEqual(UnitNumber.double(from: "22.5,℃"), 22.5)
        XCTAssertEqual(UnitNumber.double(from: "30,L"), 30)
        XCTAssertNil(UnitNumber.double(from: "—"))
        XCTAssertNil(UnitNumber.double(from: ""))
    }

    func testJWTExpiration() throws {
        let payload = try JSONSerialization.data(withJSONObject: ["exp": 1_800_000_000])
        let token = "header." + payload.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "") + ".sig"
        let expiration = try XCTUnwrap(JWT.expiration(token))
        XCTAssertEqual(expiration.timeIntervalSince1970, 1_800_000_000, accuracy: 0.001)
    }

    func testSessionRefreshThresholds() throws {
        let issued = Date(timeIntervalSince1970: 1_700_000_000)
        let session = SessionFile(
            accessToken: "a",
            accessTokenExpiresAt: Int64(issued.timeIntervalSince1970 + 7 * 24 * 3600),
            securityToken: "s",
            securityTokenExpiresAt: Int64(issued.timeIntervalSince1970 + 30 * 24 * 3600),
            deviceId: "dev",
            updatedAtMs: Int64(issued.timeIntervalSince1970 * 1000)
        )
        XCTAssertFalse(session.shouldRefreshAccessToken(now: issued.addingTimeInterval(4 * 24 * 3600)))
        XCTAssertTrue(session.shouldRefreshAccessToken(now: issued.addingTimeInterval(5.7 * 24 * 3600)))
        XCTAssertFalse(session.shouldRefreshSecurityToken(now: issued.addingTimeInterval(20 * 24 * 3600)))
        XCTAssertTrue(session.shouldRefreshSecurityToken(now: issued.addingTimeInterval(26 * 24 * 3600)))
    }

    func testVINNormalization() {
        XCTAssertEqual(VehicleIdentity.normalizedVIN("  ABC12345678901234 "), "ABC12345678901234")
        XCTAssertEqual(VehicleIdentity.normalizedVIN("ABC-12345678901234"), "ABC12345678901234")
        XCTAssertNil(VehicleIdentity.normalizedVIN("ABC1234567890123"))
        XCTAssertNil(VehicleIdentity.normalizedVIN("ABC 1234567890123"))
        XCTAssertNil(VehicleIdentity.normalizedVIN(""))
    }

    func testProjectionDisplaysTargetWhilePending() {
        let projection = WidgetProjection(
            version: 1,
            generatedAtMs: 0,
            identity: ProjectionIdentity(vin: "VIN", ssoId: "SSO"),
            locked: true,
            phase: .pending,
            target: .init(locked: false)
        )
        XCTAssertEqual(projection.displayLocked(), false)
        var accepted = projection
        accepted.phase = .accepted
        XCTAssertEqual(accepted.displayLocked(), false)
        accepted.phase = .unknown
        XCTAssertEqual(accepted.displayLocked(), true)
    }

    func testInvalidControlEvidenceIsNotRoundedIntoAValidState() throws {
        let data = #"{"code":0,"data":{"acquisitionTime":"1e100","mainDrveDoorLockSts":0.25,"backDoorSts":0.8}}"#
        let sample = try XCTUnwrap(VehicleStatusParser.parse(Data(data.utf8)).snapshot)
        XCTAssertNil(sample.capturedAtMs)
        XCTAssertNil(sample.locked)
        XCTAssertNil(sample.trunkOpen)
    }

    func testAccessThresholdIsUnaffectedByAnUnrelatedWrite() {
        var session = SessionFile(accessTokenExpiresAt: 2_000, deviceId: "test", updatedAtMs: 1_000_000)
        session.updatedAtMs = 1_900_000
        XCTAssertTrue(session.shouldRefreshAccessToken(now: Date(timeIntervalSince1970: 1_900)))
    }

    func testExplicitVehicleMismatchRejectsRootAndNestedStatus() {
        let expected = "ABC12345678901234"
        let wrong: JSONValue = .string("XYZ12345678901234")
        let samples: [JSONValue] = [
            .object(["vin": wrong, "mainDrveDoorLockSts": .number(0)]),
            .object(["vin": .string(expected), "vehicleStatusInfo": .object(["vin": wrong])])
        ]
        for value in samples {
            let result = VehicleStatusParser.parse(payload: value, code: "0", expectedVIN: expected)
            XCTAssertNil(result.snapshot)
            XCTAssertEqual(result.issue, "vehicle-mismatch")
        }
    }
}
