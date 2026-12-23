import Foundation

/// Compact projection read by the widget. It intentionally excludes tokens and
/// full vehicle status.
public struct WidgetProjection: Codable, Sendable, Equatable {
    public enum Phase: String, Codable, Sendable {
        case none
        case pending
        case sending
        case accepted
        case unknown
        /// The gateway answered with a business rejection: the vehicle did not act.
        case rejected
        case cancelled
        case confirmed
        case unconfirmed
    }

    public struct Target: Codable, Sendable, Equatable {
        public var locked: Bool?
        public var trunkOpen: Bool?
        public var sentinelOn: Bool?
        public var comfort: VehicleComfort?

        public init(locked: Bool? = nil, trunkOpen: Bool? = nil, sentinelOn: Bool? = nil,
                    comfort: VehicleComfort? = nil) {
            self.locked = locked
            self.trunkOpen = trunkOpen
            self.sentinelOn = sentinelOn
            self.comfort = comfort
        }
    }

    public struct Control: Codable, Sendable, Equatable {
        public let id: String
        public let phase: Phase
        public let deadlineMs: Int64
        /// Door, trunk and sentinel targets. `nil` once the phase no longer supports a display value.
        public let optimisticValue: Bool?
        /// Comfort targets (seat level, window position, climate switches) of the same accepted command.
        public let optimisticComfort: VehicleComfort?

        public init(id: String, phase: Phase, deadlineMs: Int64, optimisticValue: Bool?,
                    optimisticComfort: VehicleComfort? = nil) {
            self.id = id
            self.phase = phase
            self.deadlineMs = deadlineMs
            self.optimisticValue = optimisticValue
            self.optimisticComfort = optimisticComfort
        }
    }

    /// An accepted remote operation can drive a button, never a measured sensor.
    public struct EngineTarget: Codable, Sendable, Equatable {
        public static let windowMs: Int64 = 1_800_000
        public let running: Bool
        public let acceptedAtMs: Int64

        public init(running: Bool, acceptedAtMs: Int64) {
            self.running = running
            self.acceptedAtMs = acceptedAtMs
        }

        public func valid(at nowMs: Int64) -> Bool {
            acceptedAtMs > 0 && acceptedAtMs <= nowMs && nowMs - acceptedAtMs < Self.windowMs
        }
    }

    public var engineTarget: EngineTarget?
    public var engineStartAcceptedAtMs: Int64?
    public var engineRunning: Bool?
    public var engineSampleAtMs: Int64?

    public var doorControl: Control?
    public var trunkControl: Control?
    public var sentinelControl: Control?
    public var comfort: VehicleComfort?
    public var comfortControls: [CommandLedgerEntry.Resource: Control]?
    public var lockSampleAtMs: Int64?
    public var trunkSampleAtMs: Int64?
    public var sentinelSampleAtMs: Int64?
    /// Earliest pending read-only check. A timeline may wake later than this date.
    public var nextConfirmationAtMs: Int64?

    public var schemaVersion: Int
    public var version: Int
    public var sampleAtMs: Int64?
    public var generatedAtMs: Int64
    public var lastFetchAtMs: Int64?

    /// The app and widget display the same local, minute-precision retrieval time.
    public var fetchLabel: String {
        guard let sampleAtMs, sampleAtMs > 0 else { return "暂无车况" }
        guard let lastFetchAtMs, lastFetchAtMs > 0 else { return "—" }
        let date = Date(timeIntervalSince1970: Double(lastFetchAtMs) / 1_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        guard let month = parts.month, let day = parts.day, let hour = parts.hour, let minute = parts.minute else {
            return "—"
        }
        return String(format: "%02d/%02d %02d:%02d", month, day, hour, minute)
    }

    /// Retrieval and sampling are independent. Optional metadata keeps older cards decodable.
    public var refreshFailed: Bool?
    public var windowsSampleAtMs: Int64?
    package var retainedMetrics: Bool?
    public var hasRetainedMetrics: Bool { retainedMetrics == true }
    public var hasRetainedControls: Bool {
        guard let latest = sampleAtMs else { return false }
        return [lockSampleAtMs, trunkSampleAtMs, sentinelSampleAtMs, windowsSampleAtMs]
            .contains { ($0 ?? latest) < latest }
    }
    public var hasRetainedComfort: Bool {
        guard let latest = sampleAtMs, let comfort else { return false }
        return comfort.readings.values.contains { ($0.sampledAtMs ?? latest) < latest }
    }
    public var identity: ProjectionIdentity
    public var rangeKm: Int?
    public var evRangeKm: Int?
    public var fuelRangeKm: Int?
    public var fuelLiters: Double?
    public var batteryPercent: Int?
    public var tireNormal: Bool?
    public var windowsClosed: Bool?
    public var address: String?
    public static let addressLanguage = "zh-CN"
    /// Language and datum stamp of the saved address. Changing it forces exactly one new lookup
    /// at the current sample, which is how a coordinate-datum fix reaches an existing install.
    public static let addressMarker = "zh-CN@gcj02"
    public var addressLocale: String?
    /// Derived when building the card. Raw vehicle coordinates never enter a widget entry.
    public var hasPosition: Bool?

    public var resolvedAddress: String? {
        guard addressLocale == Self.addressMarker,
              let text = address?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    public var widgetAddress: String? {
        guard hasPosition != false else { return nil }
        return resolvedAddress ?? (hasPosition == true ? "地址待更新" : nil)
    }

    public var locked: Bool?
    public var trunkOpen: Bool?
    public var sentinelOn: Bool?
    public var phase: Phase
    public var target: Target?
    public var owner: String?
    public var stale: Bool

    public init(
        schemaVersion: Int = 2,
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
        stale: Bool = false,
        comfort: VehicleComfort? = nil,
        fuelRangeKm: Int? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.version = version
        self.sampleAtMs = sampleAtMs
        self.generatedAtMs = generatedAtMs
        self.lastFetchAtMs = lastFetchAtMs
        self.identity = identity
        self.rangeKm = rangeKm
        self.evRangeKm = evRangeKm
        self.fuelRangeKm = fuelRangeKm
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
        self.comfort = comfort?.sampled(at: sampleAtMs)
    }

    /// Value the widget should render: target while a command is pending or
    /// accepted, otherwise the last confirmed sample.
    public func displayLocked() -> Bool? {
        if let doorControl { return doorControl.optimisticValue ?? locked }
        if phase == .pending || phase == .accepted, let targetLocked = target?.locked {
            return targetLocked
        }
        return locked
    }

    public func displayTrunkOpen() -> Bool? {
        if let trunkControl { return trunkControl.optimisticValue ?? trunkOpen }
        if phase == .pending || phase == .accepted, let targetTrunk = target?.trunkOpen {
            return targetTrunk
        }
        return trunkOpen
    }

    public func displaySentinelOn() -> Bool? {
        if let sentinelControl { return sentinelControl.optimisticValue ?? sentinelOn }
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
        case airConditioner, cabinClean, purifier, steeringHeat, defrost
        case leftFrontSeat, rightFrontSeat, leftBackSeat, rightBackSeat
        case leftFrontWindow, rightFrontWindow, leftBackWindow, rightBackWindow, windowPair
        /// Commands without a Widget state (find, engine). They are recorded for
        /// send evidence but never block another command.
        case stateless
    }

    public enum Source: String, Codable, Sendable {
        case app, widget
    }

    // Keep the original wire value through ledger and history rewrites, but never
    // expose a retired sender as an operation source or conflate it with a missing key.
    private enum StoredSource: String, Codable, Sendable {
        case app, widget
        case retired = "beacon"
    }

    private enum CodingKeys: String, CodingKey {
        case identity, storedSource = "source", baselineAtMs, sentAtMs, receiptAtMs, deadlineMs, confirmDueAtMs
        case id, resource, command, phase, target, createdAtMs, settledAtMs
    }

    private var storedSource: StoredSource?
    package var hasRetiredSource: Bool { storedSource == .retired }

    public var source: Source? {
        get { storedSource.flatMap { Source(rawValue: $0.rawValue) } }
        set { storedSource = newValue.flatMap { StoredSource(rawValue: $0.rawValue) } }
    }

    // Legacy records lack identity or deadline and are never eligible for recovery.
    public var identity: ProjectionIdentity?
    public var baselineAtMs: Int64?
    public var sentAtMs: Int64?
    public var receiptAtMs: Int64?
    public var deadlineMs: Int64?
    public var confirmDueAtMs: Int64?

    public var isOpen: Bool {
        guard settledAtMs == nil, deadlineMs != nil, identity != nil else { return false }
        switch phase {
        case .pending, .sending, .accepted, .unknown: return true
        default: return false
        }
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
