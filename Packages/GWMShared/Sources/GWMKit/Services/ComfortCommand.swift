import GWMCore

public enum ClimateDuration: Int, CaseIterable, Sendable {
    case vehicleDefault = 0, ten = 10, fifteen = 15, thirty = 30
}

public enum ClimateTemperature: Int, CaseIterable, Sendable {
    case c16 = 16, c17, c18, c20 = 20, c22 = 22, c24 = 24, c26 = 26, c28 = 28, c30 = 30, c32 = 32

    /// Slider positions between two verified set points use the lower one on a tie.
    public static func nearest(to value: Double) -> Self {
        allCases.reduce(.c16) { best, next in
            abs(value - Double(next.rawValue)) < abs(value - Double(best.rawValue)) ? next : best
        }
    }
}

public enum AirAction: String, CaseIterable, Sendable {
    case start, stop, adjust
}

public enum DefrostSide: String, CaseIterable, Sendable {
    case front, rear

    public var sensor: ClimateSwitch { self == .front ? .frontDefrost : .rearDefrost }
    public var otherSensor: ClimateSwitch { self == .front ? .rearDefrost : .frontDefrost }
}

/// The protocol only verifies venting the front left and rear right windows.
public enum WindowAction: String, CaseIterable, Sendable {
    case closeLeftFront, closeRightFront, closeLeftBack, closeRightBack, closePair
    case ventLeftFront, ventRightBack, ventPair

    public var corners: [VehicleCorner] {
        switch self {
        case .closeLeftFront, .ventLeftFront: [.leftFront]
        case .closeRightFront: [.rightFront]
        case .closeLeftBack: [.leftBack]
        case .closeRightBack, .ventRightBack: [.rightBack]
        case .closePair, .ventPair: [.leftFront, .rightBack]
        }
    }

    public var ventilates: Bool {
        switch self {
        case .ventLeftFront, .ventRightBack, .ventPair: true
        default: false
        }
    }
}

public enum ComfortCommand: Hashable, Sendable, CaseIterable {
    case airConditioner(AirAction, temperature: ClimateTemperature, duration: ClimateDuration)
    case cabinClean(on: Bool, duration: ClimateDuration)
    case purifier(on: Bool, duration: ClimateDuration)
    case steeringHeat(on: Bool, duration: ClimateDuration)
    case defrost(DefrostSide, on: Bool, otherOn: Bool, duration: ClimateDuration)
    case seat(VehicleCorner, mode: SeatMode, level: SeatLevel, duration: ClimateDuration)
    case windows(WindowAction)

    public static let allCases: [Self] = {
        var result = WindowAction.allCases.map { Self.windows($0) }
        for duration in ClimateDuration.allCases {
            for action in AirAction.allCases {
                for temperature in ClimateTemperature.allCases {
                    result.append(.airConditioner(action, temperature: temperature, duration: duration))
                }
            }
            for on in [true, false] {
                result.append(.cabinClean(on: on, duration: duration))
                result.append(.purifier(on: on, duration: duration))
                result.append(.steeringHeat(on: on, duration: duration))
                for side in DefrostSide.allCases {
                    for other in [true, false] {
                        result.append(.defrost(side, on: on, otherOn: other, duration: duration))
                    }
                }
            }
            for corner in VehicleCorner.allCases {
                for mode in SeatMode.allCases {
                    for level in SeatLevel.allCases {
                        result.append(.seat(corner, mode: mode, level: level, duration: duration))
                    }
                }
            }
        }
        return result
    }()

    var key: String {
        switch self {
        case let .airConditioner(action, temp, duration): "air.\(action.rawValue).\(temp.rawValue).\(duration.rawValue)"
        case let .cabinClean(on, duration): "clean.\(on).\(duration.rawValue)"
        case let .purifier(on, duration): "purify.\(on).\(duration.rawValue)"
        case let .steeringHeat(on, duration): "steering.\(on).\(duration.rawValue)"
        case let .defrost(side, on, other, duration): "defrost.\(side.rawValue).\(on).\(other).\(duration.rawValue)"
        case let .seat(corner, mode, level, duration):
            "seat.\(corner.rawValue).\(mode.rawValue).\(level.rawValue).\(duration.rawValue)"
        case let .windows(action): "windows.\(action.rawValue)"
        }
    }

    var resource: CommandLedgerEntry.Resource {
        switch self {
        case .airConditioner: .airConditioner
        case .cabinClean: .cabinClean
        case .purifier: .purifier
        case .steeringHeat: .steeringHeat
        case .defrost: .defrost
        case let .seat(corner, _, _, _):
            switch corner {
            case .leftFront: .leftFrontSeat
            case .rightFront: .rightFrontSeat
            case .leftBack: .leftBackSeat
            case .rightBack: .rightBackSeat
            }
        case let .windows(action):
            switch action {
            case .closeLeftFront, .ventLeftFront: .leftFrontWindow
            case .closeRightFront: .rightFrontWindow
            case .closeLeftBack: .leftBackWindow
            case .closeRightBack, .ventRightBack: .rightBackWindow
            case .closePair, .ventPair: .windowPair
            }
        }
    }

    /// Only power state can be confirmed for AC. Cabin temperature is never a set point.
    var target: VehicleComfort? {
        var values = VehicleComfort()
        switch self {
        case .airConditioner(.adjust, _, _): return nil
        case let .airConditioner(action, _, _): values[.airConditioner] = action == .start
        case let .cabinClean(on, _): values[.cabinClean] = on
        case let .purifier(on, _): values[.purifier] = on
        case let .steeringHeat(on, _): values[.steeringHeat] = on
        case let .defrost(side, on, other, _):
            values[side.sensor] = on
            values[side.otherSensor] = other
        case let .seat(corner, mode, level, _): values[corner, mode] = level
        case let .windows(action):
            for corner in action.corners { values[windowOpen: corner] = action.ventilates }
        }
        return values
    }

    var instructions: JSONValue {
        func instruction(_ code: String, _ name: String, on: Bool, duration: ClimateDuration,
                         _ parameters: [String: JSONValue] = [:]) -> JSONValue {
            var fields = parameters
            fields["switchOrder"] = .string(on ? "1" : "2")
            fields["operationTime"] = .string(String(duration.rawValue))
            return .object([code: .object([name: .object(fields)])])
        }
        switch self {
        case let .airConditioner(action, temp, duration):
            return instruction("0x04", "airConditioner", on: action != .stop, duration: duration,
                               ["temperature": .string(String(temp.rawValue))])
        case let .cabinClean(on, duration):
            return instruction("0x11", "cabinClean", on: on, duration: on ? duration : .vehicleDefault)
        case let .purifier(on, duration):
            return instruction("0x0C", "airPurifier", on: on, duration: duration)
        case let .steeringHeat(on, duration):
            return instruction("0x19", "steerWheelHeat", on: on, duration: duration)
        case let .defrost(side, on, other, duration):
            let front = side == .front ? on : other
            let back = side == .rear ? on : other
            return instruction("0x0B", "defrost", on: front || back, duration: duration, [
                "defrostFront": .number(front ? 1 : 0), "defrostBack": .number(back ? 1 : 0)
            ])
        case let .seat(corner, mode, level, duration):
            return instruction("0x0A", "seat", on: level != .off, duration: duration, [
                corner.rawValue: .number(Double(level.rawValue)), corner.rawValue + "Option": .bool(true),
                "operationMode": .string(mode == .heat ? "1" : "2")
            ])
        case let .windows(action):
            var fields: [String: JSONValue] = [:]
            for corner in action.corners { fields[corner.rawValue] = .number(action.ventilates ? 4 : 0) }
            return .object(["0x08": .object(["window": .object(fields)])])
        }
    }
}
