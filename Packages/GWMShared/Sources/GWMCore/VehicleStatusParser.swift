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
        let rootTime = timestamp(payload["acquisitionTime"])
        let coordinates = (payload["latitude"] != nil || payload["longitude"] != nil) ? payload : (nested ?? [:])
        let gps = payload["gpsSwitchOn"] ?? nested?["gpsSwitchOn"]
        let gpsEnabled = gps?.boolValue ?? onOff(gps) ?? gps?.stringValue.flatMap {
            Bool($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        if let nested {
            // Do not erase root readings when the nested response omits a value.
            var merged = payload
            merged.removeValue(forKey: "vehicleStatusInfo")
            for (key, value) in nested where value != .null { merged[key] = value }
            payload = merged
        }
        guard !payload.isEmpty else {
            return VehicleStatusParseResult(code: code, snapshot: nil, issue: "missing-status")
        }

        let comfort = comfortReadings(payload)
        let windows = VehicleCorner.allCases.compactMap { comfort[windowOpen: $0] }
        let charge = payload["charge"]?.decodedJSONValue?.objectValue
        func energy(_ key: String) -> JSONValue? {
            if let main = payload[key], main != .null { return main }
            return charge?[key]
        }
        let engine = UnitNumber.double(from: payload["engineSts"])
        let off = engine == 0 || (engine == 4 && UnitNumber.double(from: payload["power"]) == 0)
        let lat = UnitNumber.double(from: coordinates["latitude"])
        let lon = UnitNumber.double(from: coordinates["longitude"])
        let validPosition = gpsEnabled != false && lat.map { (-90...90).contains($0) } == true
            && lon.map { (-180...180).contains($0) } == true && (lat != 0 || lon != 0)
        let snapshot = VehicleSnapshot(
            capturedAtMs: rootTime ?? timestamp(nested?["acquisitionTime"]),
            mileageKm: reading(payload["mileage"], ["km"], 0...10_000_000).map { Int($0.rounded()) },
            evRangeKm: reading(energy("evContnsDistance"), ["km"], 0...10_000).map { Int($0.rounded()) },
            fuelLiters: reading(payload["remainOil"], ["L"], 0...300),
            batteryPercent: reading(energy("powerBatteryPercent"), ["%"], 0...100).map { Int($0.rounded()) },
            cabinTemperatureC: reading(payload["cbnTemp"], ["℃", "°C", "C"], -60...100),
            speedKmh: reading(payload["vehicleSpeed"], ["km/h"], 0...500),
            locked: lockState(field(payload, "door", "mainDrveDoorLockSts")),
            trunkOpen: onOff(field(payload, "door", "backDoorSts")),
            sentinelOn: sentinelState(payload["sentinelModests"]),
            windowsClosed: windows.count == 4 ? !windows.contains(true) : nil,
            tires: tires(payload),
            latitude: validPosition ? lat : nil,
            longitude: validPosition ? lon : nil,
            comfort: comfort.isEmpty ? nil : comfort,
            fuelRangeKm: reading(energy("preMileage"), ["km"], 0...10_000).map { Int($0.rounded()) },
            fuelMileageKm: reading(payload["vehFuelTotDistance"], ["km"], 0...10_000_000).map { Int($0.rounded()) },
            engineRunning: off ? false : nil, gpsEnabled: gpsEnabled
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

    private static func timestamp(_ value: JSONValue?) -> Int64? {
        guard let raw = value?.numberValue ?? value?.stringValue.flatMap({
            Double($0.trimmingCharacters(in: .whitespacesAndNewlines))
        }), let milliseconds = Int64(exactly: raw),
              (100_000_000_000...253_402_300_799_999).contains(milliseconds) else { return nil }
        return milliseconds
    }

    /// Accept a bare number or a matching explicit unit. Never strip an unrelated unit.
    private static func reading(_ value: JSONValue?, _ units: [String], _ bounds: ClosedRange<Double>) -> Double? {
        var number = value?.numberValue
        if var text = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if let comma = text.firstIndex(of: ",") {
                let unit = text[text.index(after: comma)...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard units.contains(unit) else { return nil }
                text = String(text[..<comma])
            } else if let unit = units.first(where: { text.hasSuffix($0) }) {
                text.removeLast(unit.count)
            }
            number = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard let number, number.isFinite, bounds.contains(number) else { return nil }
        return number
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
        let pressures = pressKeys.map { reading(press($0), ["kPa"], 0...600).map { Int($0.rounded()) } }
        let temperatures = tempKeys.map { reading(temp($0), ["℃", "°C", "C"], -40...125) }
        let allNormal: Bool?
        if indicators.contains(where: { $0 != 0 }) {
            allNormal = false
        } else if pressures.compactMap({ $0 }).count == 4 && !indicators.isEmpty {
            allNormal = pressures.compactMap { $0 }.allSatisfy { (220...280).contains($0) }
        } else {
            allNormal = nil
        }

        return TireReadings(
            leftFrontKPa: pressures[0], rightFrontKPa: pressures[1],
            leftRearKPa: pressures[2], rightRearKPa: pressures[3],
            leftFrontC: temperatures[0], rightFrontC: temperatures[1],
            leftRearC: temperatures[2], rightRearC: temperatures[3],
            allNormal: allNormal
        )
    }
}
