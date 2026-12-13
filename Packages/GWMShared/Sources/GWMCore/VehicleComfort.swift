/// Names used by the seat and window instructions. Status keys differ by corner.
public enum VehicleCorner: String, CaseIterable, Codable, Sendable {
    case leftFront, rightFront, leftBack, rightBack
}

public enum SeatMode: String, CaseIterable, Codable, Sendable {
    case heat, ventilate
}

public enum SeatLevel: Int, CaseIterable, Codable, Sendable {
    case off = 0, low, medium, high
}

public enum ClimateSwitch: String, Codable, Sendable {
    case airConditioner, automatic, cabinClean, purifier, steeringHeat, frontDefrost, rearDefrost
}

/// Only measured fields have timestamps. A target can use the same typed values
/// without giving a requested temperature or duration a fictitious sensor.
public struct VehicleComfort: Codable, Equatable, Sendable {
    package enum Field: Hashable, Codable, Sendable {
        case climate(ClimateSwitch)
        case seat(VehicleCorner, SeatMode)
        case window(VehicleCorner)
    }

    package struct Reading: Codable, Equatable, Sendable {
        let value: Int
        package var sampledAtMs: Int64?
        package var changedAtMs: Int64?
    }

    package var readings: [Field: Reading] = [:]

    public init() {}

    public var isEmpty: Bool { readings.isEmpty }

    private subscript(flag field: Field) -> Bool? {
        get {
            switch readings[field]?.value {
            case 0: false
            case 1: true
            default: nil
            }
        }
        set { readings[field] = newValue.map { Reading(value: $0 ? 1 : 0) } }
    }

    public subscript(_ feature: ClimateSwitch) -> Bool? {
        get { self[flag: .climate(feature)] }
        set { self[flag: .climate(feature)] = newValue }
    }

    public subscript(windowOpen corner: VehicleCorner) -> Bool? {
        get { self[flag: .window(corner)] }
        set { self[flag: .window(corner)] = newValue }
    }

    public subscript(_ seat: VehicleCorner, _ mode: SeatMode) -> SeatLevel? {
        get { readings[.seat(seat, mode)].flatMap { SeatLevel(rawValue: $0.value) } }
        set { readings[.seat(seat, mode)] = newValue.map { Reading(value: $0.rawValue) } }
    }

    /// Give raw measurements the enclosing sample time once. Retained fields
    /// must keep their own timestamps when a partial sample arrives later.
    func sampled(at stamp: Int64?) -> Self {
        guard let stamp, stamp > 0 else { return self }
        var result = self
        for (field, reading) in readings where reading.sampledAtMs == nil {
            result.readings[field] = Reading(value: reading.value, sampledAtMs: stamp, changedAtMs: stamp)
        }
        return result
    }

    package mutating func merge(_ sample: Self, captured: Int64) {
        for (field, reading) in sample.readings {
            let prior = readings[field]
            guard captured > (prior?.sampledAtMs ?? 0) else { continue }
            let changed = prior?.value == reading.value ? prior?.changedAtMs : captured
            readings[field] = Reading(value: reading.value, sampledAtMs: captured, changedAtMs: changed)
        }
    }

    /// A batch needs evidence for every target in the same post-dispatch sample.
    package func matches(_ sample: Self?, measured: Self?, captured: Int64) -> Bool {
        !readings.isEmpty && readings.allSatisfy { field, target in
            sample?.readings[field]?.value == target.value && measured?.readings[field]?.value == target.value
                && measured?.readings[field]?.sampledAtMs == captured
        }
    }
}
