import Foundation

/// One vehicle control that is currently on or needs attention. Presentation-neutral:
/// wording, glyph and tone stay in GWMDesign.
public struct VehicleActiveControl: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case lock
        case windows
        case trunk
        case engine
        case sentinel
        case climate(ClimateSwitch)
        case steeringHeat
        case seat(VehicleCorner, SeatMode)
        case windowVent(VehicleCorner)
    }

    public let kind: Kind
    /// Only seat controls carry a level.
    public let level: SeatLevel?

    public init(kind: Kind, level: SeatLevel? = nil) {
        self.kind = kind
        self.level = level
    }
}

/// Lists the controls that need a place on the vehicle page, in a fixed order.
/// A missing reading never becomes an active control.
public enum VehicleActiveControls {
    /// Climate switches the app exposes on the control page, in display order.
    public static let climateSwitches: [ClimateSwitch] = [
        .airConditioner, .cabinClean, .purifier, .frontDefrost, .rearDefrost
    ]

    public static func resolve(
        locked: Bool?, windowsClosed: Bool?, trunkOpen: Bool?, engineRunning: Bool?,
        sentinelOn: Bool?, comfort: VehicleComfort?
    ) -> [VehicleActiveControl] {
        var result: [VehicleActiveControl] = []
        if locked == false { result.append(.init(kind: .lock)) }
        if windowsClosed == false { result.append(.init(kind: .windows)) }
        if trunkOpen == true { result.append(.init(kind: .trunk)) }
        if engineRunning == true { result.append(.init(kind: .engine)) }
        if sentinelOn == true { result.append(.init(kind: .sentinel)) }
        guard let comfort else { return result }
        for feature in climateSwitches where comfort[feature] == true {
            result.append(.init(kind: .climate(feature)))
        }
        if comfort[.steeringHeat] == true { result.append(.init(kind: .steeringHeat)) }
        for corner in VehicleCorner.allCases {
            for mode in SeatMode.allCases {
                if let level = comfort[corner, mode], level != .off {
                    result.append(.init(kind: .seat(corner, mode), level: level))
                }
            }
        }
        for corner in VehicleCorner.allCases where comfort[windowOpen: corner] == true {
            result.append(.init(kind: .windowVent(corner)))
        }
        return result
    }
}
