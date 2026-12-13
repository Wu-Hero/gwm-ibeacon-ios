import Foundation

/// Compact projection read by the widget. It intentionally excludes tokens and
/// full vehicle status.
public struct WidgetProjection: Codable, Sendable, Equatable {
    public enum Phase: String, Codable, Sendable {
        case none
        case pending
        case accepted
        case unknown
        /// The gateway answered with a business rejection: the vehicle did not act.
        case rejected
    }

    public struct Target: Codable, Sendable, Equatable {
        public var locked: Bool?
        public var trunkOpen: Bool?
        public var sentinelOn: Bool?

        public init(locked: Bool? = nil, trunkOpen: Bool? = nil, sentinelOn: Bool? = nil) {
            self.locked = locked
            self.trunkOpen = trunkOpen
            self.sentinelOn = sentinelOn
        }
    }

    public var schemaVersion: Int
    public var version: Int
    public var sampleAtMs: Int64?
    public var generatedAtMs: Int64
    public var lastFetchAtMs: Int64?
    public var identity: ProjectionIdentity
    public var rangeKm: Int?
    public var evRangeKm: Int?
    public var fuelLiters: Double?
    public var batteryPercent: Int?
    public var tireNormal: Bool?
    public var windowsClosed: Bool?
    public var address: String?
    public var locked: Bool?
    public var trunkOpen: Bool?
    public var sentinelOn: Bool?
    public var phase: Phase
    public var target: Target?
    public var owner: String?
    public var stale: Bool

    public init(
        schemaVersion: Int = 1,
        version: Int,
        sampleAtMs: Int64? = nil,
        generatedAtMs: Int64,
        lastFetchAtMs: Int64? = nil,
        identity: ProjectionIdentity,
        rangeKm: Int? = nil,
        evRangeKm: Int? = nil,
        fuelLiters: Double? = nil,
        batteryPercent: Int? = nil,
        tireNormal: Bool? = nil,
        windowsClosed: Bool? = nil,
        address: String? = nil,
        locked: Bool? = nil,
        trunkOpen: Bool? = nil,
        sentinelOn: Bool? = nil,
        phase: Phase = .none,
        target: Target? = nil,
        owner: String? = nil,
        stale: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.version = version
        self.sampleAtMs = sampleAtMs
        self.generatedAtMs = generatedAtMs
        self.lastFetchAtMs = lastFetchAtMs
        self.identity = identity
        self.rangeKm = rangeKm
        self.evRangeKm = evRangeKm
        self.fuelLiters = fuelLiters
        self.batteryPercent = batteryPercent
        self.tireNormal = tireNormal
        self.windowsClosed = windowsClosed
        self.address = address
        self.locked = locked
        self.trunkOpen = trunkOpen
        self.sentinelOn = sentinelOn
        self.phase = phase
        self.target = target
        self.owner = owner
        self.stale = stale
    }

    /// Value the widget should render: target while a command is pending or
    /// accepted, otherwise the last confirmed sample.
    public func displayLocked() -> Bool? {
        if phase == .pending || phase == .accepted, let targetLocked = target?.locked {
            return targetLocked
        }
        return locked
    }

    public func displayTrunkOpen() -> Bool? {
        if phase == .pending || phase == .accepted, let targetTrunk = target?.trunkOpen {
            return targetTrunk
        }
        return trunkOpen
    }

    public func displaySentinelOn() -> Bool? {
        if phase == .pending || phase == .accepted, let targetSentinel = target?.sentinelOn {
            return targetSentinel
        }
        return sentinelOn
    }
}

public struct CommandLedgerEntry: Codable, Sendable, Equatable {
    public enum Resource: String, Codable, Sendable {
        case locked
        case trunkOpen
        case sentinelOn
        /// Commands without a Widget state (find, engine). They are recorded for
        /// send evidence but never block another command.
        case stateless
    }

    public var id: String
    public var resource: Resource
    public var command: String
    public var phase: WidgetProjection.Phase
    public var target: WidgetProjection.Target?
    public var createdAtMs: Int64
    public var settledAtMs: Int64?

    public init(
        id: String,
        resource: Resource,
        command: String,
        phase: WidgetProjection.Phase,
        target: WidgetProjection.Target? = nil,
        createdAtMs: Int64,
        settledAtMs: Int64? = nil
    ) {
        self.id = id
        self.resource = resource
        self.command = command
        self.phase = phase
        self.target = target
        self.createdAtMs = createdAtMs
        self.settledAtMs = settledAtMs
    }
}
