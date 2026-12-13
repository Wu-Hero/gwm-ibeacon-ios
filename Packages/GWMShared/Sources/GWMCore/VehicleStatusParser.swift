import Foundation

public struct VehicleStatusParseResult: Sendable, Equatable {
    public let code: String?
    public let snapshot: VehicleSnapshot?
    public let issue: String?

    public init(code: String?, snapshot: VehicleSnapshot?, issue: String? = nil) {
        self.code = code
        self.snapshot = snapshot
        self.issue = issue
    }
}

/// Tolerant parser for `getLastStatus`.
/// Handles numeric-or-unit-string values, object-or-JSON-string `data` and
/// `vehicleStatusInfo`, and keeps absent fields nil.
public enum VehicleStatusParser {
    public static func parse(_ data: Data) -> VehicleStatusParseResult {
        guard let root = try? JSONValue.from(data: data), let object = root.objectValue else {
            return VehicleStatusParseResult(code: nil, snapshot: nil, issue: "invalid-json")
        }
        return parse(payload: object["data"], code: codeString(object["code"]))
    }

    /// Entry point for callers that already decoded the gateway envelope.
    public static func parse(payload: JSONValue?, code: String?, expectedVIN: String? = nil) -> VehicleStatusParseResult {
        guard var payload = payload?.decodedJSONValue?.objectValue else {
            return VehicleStatusParseResult(code: code, snapshot: nil, issue: "missing-data")
        }

        let nested = payload["vehicleStatusInfo"]?.decodedJSONValue?.objectValue
        if let expectedVIN {
            for field in [payload["vin"], nested?["vin"]].compactMap({ $0 }) {
                guard let vin = field.stringValue, VehicleIdentity.normalizedVIN(vin) == expectedVIN else {
                    return VehicleStatusParseResult(code: code, snapshot: nil, issue: "vehicle-mismatch")
                }
            }
        }
        if let nested {
            // Root-level location/acquisition fields stay alongside status.
            var merged = payload
            merged.removeValue(forKey: "vehicleStatusInfo")
            for (key, value) in nested { merged[key] = value }
            payload = merged
        }
        guard !payload.isEmpty else {
            return VehicleStatusParseResult(code: code, snapshot: nil, issue: "missing-status")
        }

        let comfort = comfortReadings(payload)
        let windows = VehicleCorner.allCases.compactMap { comfort[windowOpen: $0] }
        let snapshot = VehicleSnapshot(
            capturedAtMs: int64(payload["acquisitionTime"]),
            mileageKm: UnitNumber.int(from: payload["mileage"]),
            evRangeKm: UnitNumber.int(from: payload["evContnsDistance"]),
            fuelLiters: UnitNumber.double(from: payload["remainOil"]),
            batteryPercent: UnitNumber.int(from: payload["powerBatteryPercent"]),
            cabinTemperatureC: UnitNumber.double(from: payload["cbnTemp"]),
            speedKmh: UnitNumber.double(from: payload["vehicleSpeed"]),
            locked: lockState(field(payload, "door", "mainDrveDoorLockSts")),
            trunkOpen: onOff(field(payload, "door", "backDoorSts")),
            sentinelOn: sentinelState(payload["sentinelModests"]),
            windowsClosed: windows.count == 4 ? !windows.contains(true) : nil,
            tires: tires(payload),
            latitude: UnitNumber.double(from: payload["latitude"]),
            longitude: UnitNumber.double(from: payload["longitude"]),
            comfort: comfort.isEmpty ? nil : comfort
        )
        return VehicleStatusParseResult(code: code, snapshot: snapshot, issue: nil)
    }

    /// Reads `key` from a nested status group such as `door` or `tirePress`, and
    /// falls back to a flat root key because captured payloads contain both
    /// shapes (see the documented `vehicleStatusInfo` sample).
    private static func field(_ payload: [String: JSONValue], _ group: String, _ key: String) -> JSONValue? {
        if let grouped = payload[group]?.decodedJSONValue?.objectValue?[key] {
            return grouped
        }
        return payload[key]
    }

    private static func codeString(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case let .string(text):
            return text
        case let .number(number):
            return Int(exactly: number).map { String($0) }
        default:
            return nil
        }
    }

    private static func int64(_ value: JSONValue?) -> Int64? {
        guard let number = UnitNumber.double(from: value) else { return nil }
        return Int64(exactly: number)
    }

    private static func lockState(_ value: JSONValue?) -> Bool? {
        guard let number = UnitNumber.double(from: value) else { return nil }
        switch number {
        case 0: return true
        case 1: return false
        default: return nil
        }
    }

    private static func onOff(_ value: JSONValue?) -> Bool? {
        guard let number = UnitNumber.double(from: value) else { return nil }
        switch number {
        case 0: return false
        case 1: return true
        default: return nil
        }
    }

    private static func sentinelState(_ value: JSONValue?) -> Bool? {
        guard let number = UnitNumber.double(from: value), number >= 0,
              number.rounded() == number else { return nil }
        return number != 0
    }

    private static func comfortReadings(_ payload: [String: JSONValue]) -> VehicleComfort {
        var result = VehicleComfort()
        result[.airConditioner] = onOff(payload["airConditionSts"])
        result[.automatic] = onOff(payload["airConditionAutoModEnaSts"])
        result[.frontDefrost] = onOff(payload["frontFrost"])
        result[.rearDefrost] = onOff(payload["backFrost"])
        result[.purifier] = onOff(payload["airCleanSts"])
        result[.cabinClean] = onOff(payload["cabinClean"])
        result[.steeringHeat] = onOff(payload["steerWheelHeat"]) ?? onOff(payload["gripHeatSts"])

        func level(_ key: String) -> SeatLevel? {
            guard let number = UnitNumber.double(from: field(payload, "seat", key)),
                  let raw = Int(exactly: number) else { return nil }
            return SeatLevel(rawValue: raw)
        }
        func read(_ corner: VehicleCorner, seat: String, window: String) {
            result[corner, .heat] = level(seat + "SeatHeatSts")
            result[corner, .ventilate] = level(seat + "SeatVentSts")
            switch UnitNumber.double(from: field(payload, "windows", window + "WinPosnSts")) {
            case 1: result[windowOpen: corner] = false
            case 2: result[windowOpen: corner] = true
            default: break
            }
        }
        read(.leftFront, seat: "mainDriver", window: "lf")
        read(.rightFront, seat: "vice", window: "rf")
        read(.leftBack, seat: "lb", window: "lb")
        read(.rightBack, seat: "rb", window: "rb")
        return result
    }

    private static func tires(_ payload: [String: JSONValue]) -> TireReadings? {
        let pressKeys = ["lfTirePressVal", "rfTirePressVal", "lbTirePressVal", "rbTirePressVal"]
        let tempKeys = ["lfTireTempVal", "rfTireTempVal", "lbTireTempVal", "rbTireTempVal"]
        let indicatorKeys = ["lfTirePressIndcrSts", "rfTirePressIndcrSts", "lbTirePressIndcrSts", "rbTirePressIndcrSts"]
        func press(_ key: String) -> JSONValue? { field(payload, "tirePress", key) }
        func temp(_ key: String) -> JSONValue? { field(payload, "tireTemp", key) }
        guard (pressKeys + indicatorKeys).contains(where: { press($0) != nil }) || tempKeys.contains(where: { temp($0) != nil }) else {
            return nil
        }

        let indicators = indicatorKeys.compactMap { UnitNumber.int(from: press($0)) }
        let pressures = pressKeys.compactMap { UnitNumber.int(from: press($0)) }
        let allNormal: Bool?
        if indicators.contains(where: { $0 != 0 }) {
            allNormal = false
        } else if indicators.count == 4 || (pressures.count == 4 && !indicators.isEmpty) {
            allNormal = pressures.allSatisfy { (220...280).contains($0) }
        } else {
            allNormal = nil
        }

        return TireReadings(
            leftFrontKPa: UnitNumber.int(from: press("lfTirePressVal")),
            rightFrontKPa: UnitNumber.int(from: press("rfTirePressVal")),
            leftRearKPa: UnitNumber.int(from: press("lbTirePressVal")),
            rightRearKPa: UnitNumber.int(from: press("rbTirePressVal")),
            leftFrontC: UnitNumber.double(from: temp("lfTireTempVal")),
            rightFrontC: UnitNumber.double(from: temp("rfTireTempVal")),
            leftRearC: UnitNumber.double(from: temp("lbTireTempVal")),
            rightRearC: UnitNumber.double(from: temp("rbTireTempVal")),
            allNormal: allNormal
        )
    }
}
