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

        let code = codeString(object["code"])
        guard var payload = object["data"]?.decodedJSONValue?.objectValue else {
            return VehicleStatusParseResult(code: code, snapshot: nil, issue: "missing-data")
        }

        if let nested = payload["vehicleStatusInfo"]?.decodedJSONValue?.objectValue {
            // Root-level location/acquisition fields stay alongside status.
            var merged = payload
            merged.removeValue(forKey: "vehicleStatusInfo")
            for (key, value) in nested { merged[key] = value }
            payload = merged
        }
        guard !payload.isEmpty else {
            return VehicleStatusParseResult(code: code, snapshot: nil, issue: "missing-status")
        }

        let snapshot = VehicleSnapshot(
            capturedAtMs: int64(payload["acquisitionTime"]),
            evRangeKm: UnitNumber.int(from: payload["evContnsDistance"]),
            fuelLiters: UnitNumber.double(from: payload["remainOil"]),
            batteryPercent: UnitNumber.int(from: payload["powerBatteryPercent"]),
            cabinTemperatureC: UnitNumber.double(from: payload["cbnTemp"]),
            speedKmh: UnitNumber.double(from: payload["vehicleSpeed"]),
            locked: lockState(payload["mainDrveDoorLockSts"]),
            trunkOpen: onOff(payload["backDoorSts"]),
            sentinelOn: sentinelState(payload["sentinelModests"]),
            windowsClosed: windowsClosed(payload),
            tires: tires(payload),
            latitude: UnitNumber.double(from: payload["latitude"]),
            longitude: UnitNumber.double(from: payload["longitude"])
        )
        return VehicleStatusParseResult(code: code, snapshot: snapshot, issue: nil)
    }

    private static func codeString(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case let .string(text):
            return text
        case let .number(number):
            return String(Int(number))
        default:
            return nil
        }
    }

    private static func int64(_ value: JSONValue?) -> Int64? {
        guard let number = UnitNumber.double(from: value) else { return nil }
        return Int64(number)
    }

    private static func lockState(_ value: JSONValue?) -> Bool? {
        guard let number = UnitNumber.int(from: value) else { return nil }
        switch number {
        case 0: return true
        case 1: return false
        default: return nil
        }
    }

    private static func onOff(_ value: JSONValue?) -> Bool? {
        guard let number = UnitNumber.int(from: value) else { return nil }
        switch number {
        case 0: return false
        case 1: return true
        default: return nil
        }
    }

    private static func sentinelState(_ value: JSONValue?) -> Bool? {
        guard let number = UnitNumber.int(from: value) else { return nil }
        return number != 0
    }

    private static func windowsClosed(_ payload: [String: JSONValue]) -> Bool? {
        let keys = ["lfWinPosnSts", "rfWinPosnSts", "lbWinPosnSts", "rbWinPosnSts"]
        var states: [Int] = []
        for key in keys {
            guard let value = UnitNumber.int(from: payload[key]) else { return nil }
            guard value == 1 || value == 2 else { return nil }
            states.append(value)
        }
        guard !states.isEmpty else { return nil }
        return states.allSatisfy { $0 == 1 }
    }

    private static func tires(_ payload: [String: JSONValue]) -> TireReadings? {
        let keys = ["lfTirePressVal", "rfTirePressVal", "lbTirePressVal", "rbTirePressVal",
                    "lfTireTempVal", "rfTireTempVal", "lbTireTempVal", "rbTireTempVal",
                    "lfTirePressIndcrSts", "rfTirePressIndcrSts", "lbTirePressIndcrSts", "rbTirePressIndcrSts"]
        guard keys.contains(where: { payload[$0] != nil }) else { return nil }

        let indicators = ["lfTirePressIndcrSts", "rfTirePressIndcrSts", "lbTirePressIndcrSts", "rbTirePressIndcrSts"]
            .compactMap { UnitNumber.int(from: payload[$0]) }
        let allNormal = indicators.isEmpty ? nil : indicators.allSatisfy { $0 == 0 }

        return TireReadings(
            leftFrontKPa: UnitNumber.int(from: payload["lfTirePressVal"]),
            rightFrontKPa: UnitNumber.int(from: payload["rfTirePressVal"]),
            leftRearKPa: UnitNumber.int(from: payload["lbTirePressVal"]),
            rightRearKPa: UnitNumber.int(from: payload["rbTirePressVal"]),
            leftFrontC: UnitNumber.double(from: payload["lfTireTempVal"]),
            rightFrontC: UnitNumber.double(from: payload["rfTireTempVal"]),
            leftRearC: UnitNumber.double(from: payload["lbTireTempVal"]),
            rightRearC: UnitNumber.double(from: payload["rbTireTempVal"]),
            allNormal: allNormal
        )
    }
}
