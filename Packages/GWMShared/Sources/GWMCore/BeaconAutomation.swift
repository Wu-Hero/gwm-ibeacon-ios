import Foundation

/// The physical presence of the phone relative to one monitored beacon.
public enum BeaconPresence: String, Codable, Sendable, Equatable {
    case inside
    case outside
    case unknown
}

/// The direction of a boundary crossing. Enter unlocks, exit locks.
public enum BeaconDirection: String, Codable, Sendable, Equatable {
    case enter
    case exit
}

/// The authorization level derived from Core Location service-session diagnostics.
public enum BeaconAuthorizationStatus: String, Codable, Sendable, Equatable {
    case undetermined
    case requesting
    case whenInUse
    case always
    case denied
    case restricted
    case globallyDenied
}

/// Boolean diagnostics reported by `CLServiceSession.Diagnostics`.
public struct BeaconAuthorizationSignals: Codable, Sendable, Equatable {
    public var alwaysAuthorizationDenied: Bool
    public var authorizationDenied: Bool
    public var authorizationDeniedGlobally: Bool
    public var authorizationRestricted: Bool
    public var authorizationRequestInProgress: Bool
    public var insufficientlyInUse: Bool
    public var servicesSessionRequired: Bool

    public init(
        alwaysAuthorizationDenied: Bool = false,
        authorizationDenied: Bool = false,
        authorizationDeniedGlobally: Bool = false,
        authorizationRestricted: Bool = false,
        authorizationRequestInProgress: Bool = false,
        insufficientlyInUse: Bool = false,
        servicesSessionRequired: Bool = false
    ) {
        self.alwaysAuthorizationDenied = alwaysAuthorizationDenied
        self.authorizationDenied = authorizationDenied
        self.authorizationDeniedGlobally = authorizationDeniedGlobally
        self.authorizationRestricted = authorizationRestricted
        self.authorizationRequestInProgress = authorizationRequestInProgress
        self.insufficientlyInUse = insufficientlyInUse
        self.servicesSessionRequired = servicesSessionRequired
    }

    public var status: BeaconAuthorizationStatus {
        if authorizationDeniedGlobally { return .globallyDenied }
        if authorizationRestricted { return .restricted }
        if authorizationRequestInProgress { return .requesting }
        if authorizationDenied { return .denied }
        if alwaysAuthorizationDenied { return .whenInUse }
        return .always
    }
}

/// The beacon identity the user maintains in Settings.
public struct BeaconIdentity: Codable, Sendable, Equatable {
    public let uuid: String
    public let major: Int
    public let minor: Int

    public init?(uuid: String, major: Int, minor: Int) {
        guard let normalized = Self.normalize(uuid: uuid),
              (0...65535).contains(major), (0...65535).contains(minor) else { return nil }
        self.uuid = normalized
        self.major = major
        self.minor = minor
    }

    /// Accepts 32 hexadecimal digits or the strict 8-4-4-4-12 form and returns lower-case hyphenated text.
    public static func normalize(uuid value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = Array(text.utf8)
        if bytes.count == 32 {
            guard bytes.allSatisfy(isHexDigit) else { return nil }
            let chars = Array(text.lowercased())
            return String(chars[0..<8]) + "-" + String(chars[8..<12]) + "-" + String(chars[12..<16])
                + "-" + String(chars[16..<20]) + "-" + String(chars[20..<32])
        }
        if bytes.count == 36 {
            let hyphens: Set<Int> = [8, 13, 18, 23]
            for index in 0..<36 {
                if hyphens.contains(index) {
                    if bytes[index] != 0x2D { return nil }
                } else if !isHexDigit(bytes[index]) {
                    return nil
                }
            }
            return text.lowercased()
        }
        return nil
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte) || (0x41...0x46).contains(byte)
    }

    /// Field validation for the Settings page. Returns a user-facing message or nil.
    public static func validate(uuid: String, major: String, minor: String) -> String? {
        let trimmed = uuid.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "请输入 UUID" }
        if normalize(uuid: trimmed) == nil {
            return "UUID 须为 32 位十六进制字符，或 8-4-4-4-12 格式（连字符位置固定），可含大小写"
        }
        if let message = validate(identifier: major, label: "Major") { return message }
        return validate(identifier: minor, label: "Minor")
    }

    public static func validate(identifier value: String, label: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "请输入 \(label)" }
        guard text.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
              let number = Int(text), (0...65535).contains(number) else {
            return "\(label) 须为 0–65535 的整数"
        }
        return nil
    }

    /// The CLMonitor condition identifier. Never contains user spelling.
    public var identifier: String { "gwm.beacon.v1.\(uuid).\(major).\(minor)" }
}

/// The beacon identity bound to one account and vehicle at the moment the user enabled it.
public struct BeaconBinding: Codable, Sendable, Equatable {
    public let beacon: BeaconIdentity
    public let owner: ProjectionIdentity
    public let generation: String
    public let enabledAtMs: Int64

    public init(beacon: BeaconIdentity, owner: ProjectionIdentity, generation: String, enabledAtMs: Int64) {
        self.beacon = beacon
        self.owner = owner
        self.generation = generation
        self.enabledAtMs = enabledAtMs
    }

    public func matches(_ identity: ProjectionIdentity?) -> Bool {
        guard let identity else { return false }
        return owner.matches(identity)
    }
}

/// Durable boundary dedupe state. Survives app termination.
public struct BeaconBoundaryState: Codable, Sendable, Equatable {
    public var adopted: BeaconPresence?
    public var lastEventDateMs: Int64?
    public var lastEventPresence: BeaconPresence?
    public var conflict: Bool

    public init(
        adopted: BeaconPresence? = nil,
        lastEventDateMs: Int64? = nil,
        lastEventPresence: BeaconPresence? = nil,
        conflict: Bool = false
    ) {
        self.adopted = adopted
        self.lastEventDateMs = lastEventDateMs
        self.lastEventPresence = lastEventPresence
        self.conflict = conflict
    }
}

public enum BeaconIgnoreReason: String, Codable, Sendable, Equatable {
    case invalidDate
    case unknownState
    case stale
    case duplicate
    case conflict
    case clockRollback
}

public enum BeaconBoundaryOutcome: Sendable, Equatable {
    case ignored(BeaconIgnoreReason)
    case adopted(BeaconPresence)
    case boundary(BeaconDirection)
}

/// Pure boundary state machine shared by the foreground probe and the background wake path.
public enum BeaconBoundaryPolicy {
    public static let clockSkewToleranceMs: Int64 = 2_000

    public static func observe(
        _ state: inout BeaconBoundaryState,
        presence: BeaconPresence,
        eventDateMs: Int64,
        receivedAtMs: Int64
    ) -> BeaconBoundaryOutcome {
        if let last = state.lastEventDateMs, receivedAtMs + clockSkewToleranceMs < last {
            // The wall clock moved backwards. Rebase without acting so the feature is not muted forever.
            state.lastEventDateMs = eventDateMs
            if presence != .unknown { state.lastEventPresence = presence }
            state.conflict = false
            return .ignored(.clockRollback)
        }
        guard eventDateMs >= 0, eventDateMs <= receivedAtMs + clockSkewToleranceMs else {
            return .ignored(.invalidDate)
        }
        guard presence != .unknown else { return .ignored(.unknownState) }
        if let last = state.lastEventDateMs {
            if eventDateMs < last { return .ignored(.stale) }
            if eventDateMs == last {
                if state.lastEventPresence != presence {
                    state.conflict = true
                    return .ignored(.conflict)
                }
                return .ignored(.duplicate)
            }
        }
        state.lastEventDateMs = eventDateMs
        state.lastEventPresence = presence
        state.conflict = false
        guard let adopted = state.adopted else {
            state.adopted = presence
            if presence == .outside { return .boundary(.exit) }
            return .adopted(.inside)
        }
        guard adopted != presence else { return .ignored(.duplicate) }
        state.adopted = presence
        return .boundary(presence == .inside ? .enter : .exit)
    }
}

/// Pure lifecycle plan for `CLServiceSession` and `CLMonitor`.
public struct BeaconMonitorPlan: Sendable, Equatable {
    public var createSession: Bool
    public var invalidateSession: Bool
    public var addCondition: Bool
    public var removeCondition: Bool
    public var startEvents: Bool
    public var stopEvents: Bool

    public init(
        createSession: Bool, invalidateSession: Bool, addCondition: Bool,
        removeCondition: Bool, startEvents: Bool, stopEvents: Bool
    ) {
        self.createSession = createSession
        self.invalidateSession = invalidateSession
        self.addCondition = addCondition
        self.removeCondition = removeCondition
        self.startEvents = startEvents
        self.stopEvents = stopEvents
    }

    public static func resolve(
        enabled: Bool,
        bindingMatches: Bool,
        authorization: BeaconAuthorizationStatus,
        conditionPresent: Bool,
        eventsRunning: Bool
    ) -> BeaconMonitorPlan {
        let wantsSession = enabled && bindingMatches
        let wantsMonitor = wantsSession && authorization == .always
        return BeaconMonitorPlan(
            createSession: wantsSession,
            invalidateSession: !wantsSession,
            addCondition: wantsMonitor && !conditionPresent,
            removeCondition: !wantsMonitor && conditionPresent,
            startEvents: wantsMonitor && !eventsRunning,
            stopEvents: !wantsMonitor && eventsRunning
        )
    }
}

/// Whether the user may turn the automatic feature on for the current account and vehicle.
public enum BeaconEnableEligibility {
    public static func allowsToggleOn(
        canControl: Bool,
        identity: ProjectionIdentity?,
        binding: BeaconBinding?
    ) -> Bool {
        guard canControl, let identity, let binding else { return false }
        return binding.matches(identity)
    }
}

/// Pure mapping from the OS background allowance to one bounded software window.
public enum BeaconTaskBudget {
    public static let maximumMs: Int64 = 25_000
    public static let cleanupMarginMs: Int64 = 1_000
    public static let minimumMs: Int64 = 3_000

    public static func windowMs(backgroundTimeRemaining remaining: Double) -> Int64? {
        if remaining.isNaN { return nil }
        if remaining <= 0 { return nil }
        if !remaining.isFinite { return maximumMs }
        let capped = min(remaining, Double(maximumMs) / 1000 + Double(cleanupMarginMs) / 1000)
        let available = Int64((capped * 1000).rounded(.down)) - cleanupMarginMs
        guard available > 0 else { return nil }
        return min(available, maximumMs)
    }
}
