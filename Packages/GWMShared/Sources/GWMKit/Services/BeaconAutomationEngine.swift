import Foundation
import GWMCore

public enum BeaconBlockReason: String, Codable, Sendable, Equatable {
    case disabled
    case noSession
    case identityChanged
    case unlockBrake
}

/// One boundary already durably consumed. Dispatch may run at most once for it.
public struct BeaconClaimedBoundary: Sendable, Equatable {
    public let eventID: UUID
    public let direction: BeaconDirection
    public let binding: BeaconBinding
    public let owner: ProjectionIdentity
    public let eventDateMs: Int64

    public init(
        eventID: UUID, direction: BeaconDirection, binding: BeaconBinding,
        owner: ProjectionIdentity, eventDateMs: Int64
    ) {
        self.eventID = eventID
        self.direction = direction
        self.binding = binding
        self.owner = owner
        self.eventDateMs = eventDateMs
    }
}

public enum BeaconClaimOutcome: Sendable, Equatable {
    case ignored(BeaconIgnoreReason)
    case adopted(BeaconPresence)
    case blocked(BeaconBlockReason)
    case dispatch(BeaconClaimedBoundary)
}

public enum BeaconDispatchOutcome: String, Sendable, Equatable {
    case accepted
    case rejected
    case unknown
    case busy
    case cancelled
    case lockPending
    case lockDeferredResolved
    case lockDeferredDropped
    case deadline
}

/// Owns the durable boundary claim, the automatic unlock frequency brake, the bounded
/// deferred lock and the allowlisted diagnostics of the beacon feature.
public struct BeaconAutomationEngine: Sendable {
    public static let unlockBrakeWindowMs: Int64 = 10 * 60 * 1000
    public static let unlockBrakeLimit = 4
    public static let deferredLockLifetimeMs: Int64 = 10 * 60 * 1000

    let store: BeaconAutomationStore
    let clock: @Sendable () -> Date
    let newGeneration: @Sendable () -> String
    let newEventID: @Sendable () -> UUID

    public init(
        layout: StorageLayout,
        clock: @escaping @Sendable () -> Date = { Date() },
        newGeneration: @escaping @Sendable () -> String = BeaconAutomationEngine.randomGeneration,
        newEventID: @escaping @Sendable () -> UUID = { UUID() }
    ) {
        store = BeaconAutomationStore(layout: layout)
        self.clock = clock
        self.newGeneration = newGeneration
        self.newEventID = newEventID
    }

    public var layout: StorageLayout { store.db.layout }

    public static func randomGeneration() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    // MARK: - State and configuration

    public func state() throws -> BeaconAutomationState {
        let loaded = try store.loadResult()
        if loaded.corrupted {
            trace("corrupted", source: "foreground")
            store.resetCorrupted()
        }
        return loaded.state
    }

    public func currentIdentity() throws -> ProjectionIdentity? {
        try SessionStore(layout: store.db.layout).load()?.vehicleIdentity
    }

    @discardableResult
    public func saveBinding(
        _ beacon: BeaconIdentity, owner: ProjectionIdentity, now: Date? = nil
    ) throws -> BeaconBinding {
        let stamp = (now ?? clock()).gwmMilliseconds
        var saved: BeaconBinding?
        let update = try store.update { state, currentIdentity in
            guard let currentIdentity, currentIdentity.matches(owner) else {
                throw SessionIdentityFailure.stale
            }
            let binding = BeaconBinding(
                beacon: beacon, owner: currentIdentity,
                generation: newGeneration(), enabledAtMs: stamp
            )
            state.binding = binding
            state.boundary = BeaconBoundaryState()
            state.deferredLock = nil
            state.unlockActionTimesMs = []
            saved = binding
        }
        if update.corrupted { trace("corrupted", source: "foreground") }
        guard let saved else { throw StorageError.corruptedFile(BeaconAutomationStore.fileName) }
        return saved
    }

    public func setEnabled(
        _ enabled: Bool, owner: ProjectionIdentity, now: Date? = nil
    ) throws {
        let stamp = (now ?? clock()).gwmMilliseconds
        let update = try store.update { state, currentIdentity in
            guard let currentIdentity, currentIdentity.matches(owner),
                  let binding = state.binding, binding.matches(currentIdentity) else {
                throw SessionIdentityFailure.stale
            }
            state.enabled = enabled
            state.boundary = BeaconBoundaryState()
            state.deferredLock = nil
            if enabled {
                state.binding = BeaconBinding(
                    beacon: binding.beacon, owner: currentIdentity,
                    generation: newGeneration(), enabledAtMs: stamp
                )
            } else {
                state.unlockActionTimesMs = []
            }
        }
        if update.corrupted { trace("corrupted", source: "foreground") }
    }

    /// Account, vehicle or sign-out changed. Revoke authority and clear pending work.
    public func clearForIdentityChange() throws {
        let update = try store.update { state, _ in
            state.enabled = false
            state.boundary = BeaconBoundaryState()
            state.deferredLock = nil
            state.unlockActionTimesMs = []
        }
        if update.corrupted { trace("corrupted", source: "reconcile") }
    }

    /// Foreground activation probe. Adopts the current presence once; never dispatches.
    public func noteInitial(_ presence: BeaconPresence, eventDateMs: Int64, receivedAtMs: Int64) throws {
        guard presence != .unknown else { return }
        let update = try store.update { state, _ in
            guard state.enabled, state.boundary.adopted == nil else { return }
            if let last = state.boundary.lastEventDateMs, eventDateMs < last { return }
            state.boundary.adopted = presence
            state.boundary.lastEventDateMs = eventDateMs
            state.boundary.lastEventPresence = presence
            state.boundary.conflict = false
        }
        if update.corrupted { trace("corrupted", source: "initial") }
    }

    // MARK: - Wake path

    /// Runs the pure boundary policy and durably consumes the boundary in one transaction.
    /// Whatever the outcome, the same boundary can never be dispatched twice.
    public func claim(
        presence: BeaconPresence, eventDateMs: Int64, receivedAtMs: Int64
    ) throws -> BeaconClaimOutcome {
        let nowMs = clock().gwmMilliseconds
        var outcome: BeaconClaimOutcome = .ignored(.duplicate)
        let update = try store.update { state, currentIdentity in
            let result = BeaconBoundaryPolicy.observe(
                &state.boundary, presence: presence,
                eventDateMs: eventDateMs, receivedAtMs: receivedAtMs
            )
            switch result {
            case let .ignored(reason):
                outcome = .ignored(reason)
            case let .adopted(value):
                outcome = .adopted(value)
            case let .boundary(direction):
                guard state.enabled, let binding = state.binding else {
                    outcome = .blocked(.disabled)
                    return
                }
                guard let currentIdentity else {
                    outcome = .blocked(.noSession)
                    return
                }
                guard binding.matches(currentIdentity) else {
                    outcome = .blocked(.identityChanged)
                    return
                }
                if direction == .enter {
                    let cutoff = nowMs - Self.unlockBrakeWindowMs
                    state.unlockActionTimesMs.removeAll { $0 < cutoff }
                    if state.unlockActionTimesMs.count >= Self.unlockBrakeLimit {
                        outcome = .blocked(.unlockBrake)
                        return
                    }
                }
                outcome = .dispatch(BeaconClaimedBoundary(
                    eventID: newEventID(), direction: direction, binding: binding,
                    owner: currentIdentity, eventDateMs: eventDateMs
                ))
            }
        }
        if update.corrupted {
            trace("corrupted", source: presence == .inside ? "enter" : "exit")
        }
        return outcome
    }

    public func dispatch(
        _ claim: BeaconClaimedBoundary,
        runtime: VehicleRuntime,
        started: Date,
        deadlineMs: Int64
    ) async -> BeaconDispatchOutcome {
        let source = claim.direction.rawValue
        trace("wake", source: source)
        guard clock().gwmMilliseconds < deadlineMs else {
            trace("deadline", source: source)
            return .deadline
        }
        if claim.direction == .enter {
            let attempt = await send(.enter, claim: claim, runtime: runtime, started: started)
            trace(attempt.diagnostic, source: source)
            if attempt == .accepted || attempt == .rejected { recordUnlockAttempt() }
            return outcome(attempt)
        }
        let first = await send(.exit, claim: claim, runtime: runtime, started: started)
        if first != .busy {
            trace(first.diagnostic, source: source)
            if first == .accepted || first == .rejected || first == .unknown { clearDeferredLock() }
            return outcome(first)
        }
        // The lock resource still has an unsettled operation. One bounded readback, then at most one retry.
        if clock().gwmMilliseconds < deadlineMs - 500, !Task.isCancelled {
            trace("lockDeferredRead", source: source)
            do {
                try await runtime.readStatusForDeferredLock(identity: claim.owner, deadlineMs: deadlineMs)
            } catch { /* A failed readback falls through to the deferred decision. */ }
            if clock().gwmMilliseconds < deadlineMs - 500, !Task.isCancelled {
                let second = await send(.exit, claim: claim, runtime: runtime, started: clock())
                trace(second.diagnostic, source: source)
                if second == .accepted || second == .rejected || second == .unknown {
                    clearDeferredLock()
                    return outcome(second)
                }
            }
        }
        storeDeferredLock(owner: claim.owner, at: clock().gwmMilliseconds)
        trace("lockPending", source: source)
        return .lockPending
    }

    /// A previous exit lock could not be sent. Attempt it once per process start, within ten minutes.
    public func runDeferredLockIfDue(
        runtime: VehicleRuntime, started: Date, deadlineMs: Int64
    ) async -> BeaconDispatchOutcome? {
        guard let state = try? store.load(), state.enabled, let binding = state.binding,
              let pending = state.deferredLock else { return nil }
        let nowMs = clock().gwmMilliseconds
        guard binding.matches(pending.owner) else {
            clearDeferredLock()
            trace("lockDeferredDropped", source: "reconcile")
            return .lockDeferredDropped
        }
        guard nowMs - pending.createdAtMs <= Self.deferredLockLifetimeMs,
              nowMs + 2_000 >= pending.createdAtMs else {
            clearDeferredLock()
            trace("lockDeferredDropped", source: "reconcile")
            return .lockDeferredDropped
        }
        guard clock().gwmMilliseconds < deadlineMs, !Task.isCancelled else {
            trace("deadline", source: "reconcile")
            return nil
        }
        let claim = BeaconClaimedBoundary(
            eventID: newEventID(), direction: .exit, binding: binding,
            owner: pending.owner, eventDateMs: pending.createdAtMs
        )
        let attempt = await send(.exit, claim: claim, runtime: runtime, started: started)
        trace(attempt.diagnostic, source: "reconcile")
        if attempt == .accepted || attempt == .rejected || attempt == .unknown {
            clearDeferredLock()
            trace("lockDeferredResolved", source: "reconcile")
            return outcome(attempt)
        }
        return outcome(attempt)
    }

    // MARK: - Diagnostics

    public func trace(_ outcome: String, source: String = "foreground") {
        let instant = clock()
        let log = DiagnosticsLog(layout: store.db.layout, now: clock)
        let event = DiagnosticEvent(
            ts: instant.gwmMilliseconds, kind: "beacon", source: source, outcome: outcome
        )
        try? log.append(event)
    }

    // MARK: - Private

    private enum Attempt: Sendable {
        case accepted, rejected, unknown, busy, cancelled

        var diagnostic: String {
            switch self {
            case .accepted: "accepted"
            case .rejected: "rejected"
            case .unknown: "unknown"
            case .busy: "busy"
            case .cancelled: "cancelled"
            }
        }
    }

    private func send(
        _ direction: BeaconDirection, claim: BeaconClaimedBoundary,
        runtime: VehicleRuntime, started: Date
    ) async -> Attempt {
        do {
            let result = try await runtime.performBeacon(direction, binding: claim.binding, started: started)
            switch result.status {
            case .accepted: return .accepted
            case .rejected: return .rejected
            case .unknown: return .unknown
            case .busy: return .busy
            case .cancelled: return .cancelled
            }
        } catch {
            return .cancelled
        }
    }

    private func outcome(_ attempt: Attempt) -> BeaconDispatchOutcome {
        switch attempt {
        case .accepted: return .accepted
        case .rejected: return .rejected
        case .unknown: return .unknown
        case .busy: return .busy
        case .cancelled: return .cancelled
        }
    }

    private func recordUnlockAttempt() {
        let nowMs = clock().gwmMilliseconds
        _ = try? store.update { state, _ in
            state.unlockActionTimesMs.removeAll { nowMs - $0 >= Self.unlockBrakeWindowMs }
            state.unlockActionTimesMs.append(nowMs)
        }
    }

    private func storeDeferredLock(owner: ProjectionIdentity, at nowMs: Int64) {
        _ = try? store.update { state, _ in
            if state.deferredLock == nil {
                state.deferredLock = BeaconDeferredLock(owner: owner, createdAtMs: nowMs)
            }
        }
    }

    private func clearDeferredLock() {
        let pending = ((try? store.load())?.deferredLock) != nil
        guard pending else { return }
        _ = try? store.update { state, _ in state.deferredLock = nil }
    }
}
