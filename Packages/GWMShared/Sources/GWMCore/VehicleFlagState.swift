import Foundation

/// Presentation-neutral reading of one measured vehicle flag.
///
/// A missing field keeps its own case: callers must never render "closed" or
/// "off" from `nil`, and the safety wording lives in the presentation layer.
public enum VehicleFlagState: String, CaseIterable, Codable, Sendable, Equatable {
    /// The vehicle reports the reading that needs no attention.
    case safe
    /// The vehicle reports the reading the driver should look at.
    case attention
    /// No usable sample. Never equal to `safe` or `attention`.
    case unknown

    /// For flags whose `true` reading is the safe one: `locked`, `windowsClosed`,
    /// `sentinelOn`, a closed trunk when read through `attentionWhenTrue` is not needed.
    public init(safeWhenTrue flag: Bool?) {
        switch flag {
        case true: self = .safe
        case false: self = .attention
        case nil: self = .unknown
        }
    }

    /// For flags whose `true` reading needs attention: `trunkOpen`.
    public init(attentionWhenTrue flag: Bool?) {
        switch flag {
        case true: self = .attention
        case false: self = .safe
        case nil: self = .unknown
        }
    }

    public var isKnown: Bool { self != .unknown }
}
