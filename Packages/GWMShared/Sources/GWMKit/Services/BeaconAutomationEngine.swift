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
    case unlockPending
    case lockDeferredResolved
    case lockDeferredDropped
    case deadline
}

/// Owns the durable boundary claim, the automatic unlock frequency brake, the bounded
/// pending-action replay and the allowlisted diagnostics of the beacon feature.
public struct BeaconAutomationEngine: Sendable {
    public static let unlockBrakeWindowMs: Int64 = 10 * 60 * 1000
    public static let unlockBrakeLimit = 4
    public static let deferredLockLifetimeMs: Int64 = BeaconPendingPolicy.lockLifetimeMs

    let store: BeaconAutomationStore
    let clock: @Sendable () -> Date
    let newGeneration: @Sendable () -> String
    let newEventID: @Sendable () -> UUID
    let waitUntilDue: @Sendable (Int) async -> Void

    public init(
        layout: StorageLayout,
        clock: @escaping @Sendable () -> Date = { Date() },
        newGeneration: @escaping @Sendable () -> String = BeaconAutomationEngine.randomGeneration,
        newEventID: @escaping @Sendable () -> UUID = { UUID() },
        waitUntilDue: @escaping @Sendable (Int) async -> Void = { ms in
            try? await Task.sleep(for: .milliseconds(ms))
        }
    ) {
        store = BeaconAutomationStore(layout: layout)
        self.clock = clock
        self.newGeneration = newGeneration
        self.newEventID = newEventID
        self.waitUntilDue = waitUntilDue
    }

    public var layout: StorageLayout { store.db.layout }

    public static func randomGeneration() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    // MARK: - State and configuration

    /// Pure read. Corruption repair happens only through `stateRepairingCorruption()`.
    public func state() throws -> BeaconAutomationState {
        try store.loadResult().state
    }

    /// First foreground read of a process: reports and resets a corrupted file once.
    public func stateRepairingCorruption() throws -> BeaconAutomationState {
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
            state.pendingAction = nil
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
            state.pendingAction = nil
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
            state.pendingAction = nil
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

    /// Cheap read probe used when protected data is reported unavailable.
    public func probeStorageRead() -> Bool {
        (try? store.load()) != nil
    }

    // MARK: - Wake path

    /// Runs the pure boundary policy and durably consumes the boundary in one transaction.
    /// Whatever the outcome, the same boundary can never be dispatched twice.
    /// A dispatchable boundary also records a pending action so an execution failure
    /// (protected data, unavailable budget, cancellation) can be replayed later.
    public func claim(
        presence: BeaconPresence, eventDateMs: Int64, receivedAtMs: Int64, adoptOnly: Bool = false
    ) throws -> BeaconClaimOutcome {
        let nowMs = clock().gwmMilliseconds
        var outcome: BeaconClaimOutcome = .ignored(.duplicate)
        let update = try store.update { state, currentIdentity in
            let result = BeaconBoundaryPolicy.observe(
                &state.boundary, presence: presence,
                eventDateMs: eventDateMs, receivedAtMs: receivedAtMs, adoptOnly: adoptOnly
            )
            switch result {
            case let .ignored(reason):
                outcome = .ignored(reason)
            case let .adopted(value):
                outcome = .adopted(value)
            case let .boundary(direction):
                guard state.enabled, let binding = state.binding else {
                    state.pendingAction = nil
                    outcome = .blocked(.disabled)
                    return
                }
                guard let currentIdentity else {
                    state.pendingAction = nil
                    outcome = .blocked(.noSession)
                    return
                }
                guard binding.matches(currentIdentity) else {
                    state.pendingAction = nil
                    outcome = .blocked(.identityChanged)
                    return
                }
                if direction == .enter {
                    let cutoff = nowMs - Self.unlockBrakeWindowMs
                    state.unlockActionTimesMs.removeAll { $0 < cutoff }
                    if state.unlockActionTimesMs.count >= Self.unlockBrakeLimit {
                        state.pendingAction = nil
                        outcome = .blocked(.unlockBrake)
                        return
                    }
                }
                let eventID = newEventID()
                state.pendingAction = BeaconPendingAction(
                    eventID: eventID, direction: direction, owner: currentIdentity,
                    eventDateMs: eventDateMs, createdAtMs: nowMs, phase: .pending
                )
                outcome = .dispatch(BeaconClaimedBoundary(
                    eventID: eventID, direction: direction, binding: binding,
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
            let first = await send(.enter, claim: claim, runtime: runtime, started: started)
            trace(first.attempt.diagnostic, source: source)
            switch settle(first, claim: claim) {
            case let .terminal(outcome):
                return await finish(outcome, first: first, claim: claim, runtime: runtime, deadlineMs: deadlineMs)
            case .pendingOnly:
                // Unlock shares the `locked` resource with an older in-flight operation.
                // One bounded readback + retry, symmetric with the exit lock path.
                if first.attempt == .busy, clock().gwmMilliseconds < deadlineMs - 500, !Task.isCancelled {
                    trace("lockDeferredRead", source: source)
                    do {
                        try await runtime.readStatusForDeferredLock(identity: claim.owner, deadlineMs: deadlineMs)
                    } catch { /* A failed readback falls through to the pending decision. */ }
                    if clock().gwmMilliseconds < deadlineMs - 500, !Task.isCancelled {
                        let second = await send(.enter, claim: claim, runtime: runtime, started: clock())
                        trace(second.attempt.diagnostic, source: source)
                        switch settle(second, claim: claim) {
                        case let .terminal(outcome):
                            return await finish(
                                outcome, first: second, claim: claim, runtime: runtime, deadlineMs: deadlineMs
                            )
                        case .pendingOnly:
                            break
                        }
                    }
                }
                trace("unlockPending", source: source)
                return .unlockPending
            }
        }
        let first = await send(.exit, claim: claim, runtime: runtime, started: started)
        if first.attempt != .busy {
            trace(first.attempt.diagnostic, source: source)
            switch settle(first, claim: claim) {
            case let .terminal(outcome):
                return await finish(outcome, first: first, claim: claim, runtime: runtime, deadlineMs: deadlineMs)
            case .pendingOnly:
                // Provably unsent (cancelled): pending was restored for a later bounded replay.
                return outcome(first.attempt)
            }
        }
        // A busy first attempt is provably unsent: keep the pending action replayable even
        // when the remaining budget leaves no room for the bounded readback/retry below.
        restorePendingIfMatching(claim.eventID)
        // The lock resource still has an unsettled operation. One bounded readback, then at most one retry.
        if clock().gwmMilliseconds < deadlineMs - 500, !Task.isCancelled {
            trace("lockDeferredRead", source: source)
            do {
                try await runtime.readStatusForDeferredLock(identity: claim.owner, deadlineMs: deadlineMs)
            } catch { /* A failed readback falls through to the deferred decision. */ }
            if clock().gwmMilliseconds < deadlineMs - 500, !Task.isCancelled {
                let second = await send(.exit, claim: claim, runtime: runtime, started: clock())
                trace(second.attempt.diagnostic, source: source)
                switch settle(second, claim: claim) {
                case let .terminal(outcome):
                    return await finish(outcome, first: second, claim: claim, runtime: runtime, deadlineMs: deadlineMs)
                case .pendingOnly:
                    break
                }
            }
        }
        trace("lockPending", source: source)
        return .lockPending
    }

    /// Replays the single pending action once, if it is still allowed, fresh and
    /// consistent with the currently observed CLMonitor presence.
    public func runPendingActionIfDue(
        runtime: VehicleRuntime, started: Date, deadlineMs: Int64,
        currentPresence: BeaconPresence?
    ) async -> BeaconDispatchOutcome? {
        guard let loaded = try? store.load(), loaded.enabled, let binding = loaded.binding,
              let pending = loaded.pendingAction else { return nil }
        let nowMs = clock().gwmMilliseconds
        let ownerMatches: Bool = {
            guard pending.owner.matches(binding.owner) else { return false }
            switch Result(catching: { try currentIdentity() }) {
            case let .success(identity?): return binding.matches(identity)
            case .success(nil): return false
            case .failure:
                // Session unreadable right now (e.g. protected-data window): keep pending for later.
                return true
            }
        }()
        switch BeaconPendingPolicy.decide(
            pending, nowMs: nowMs, ownerMatches: ownerMatches, expectedPresence: currentPresence
        ) {
        case .wait:
            return nil
        case let .drop(reason):
            clearPendingIfMatching(pending.eventID)
            trace(reason == .expired ? "pendingExpired" : "pendingDropped", source: "reconcile")
            return .lockDeferredDropped
        case .replay:
            guard clock().gwmMilliseconds < deadlineMs, !Task.isCancelled else {
                trace("deadline", source: "reconcile")
                return nil
            }
            let claim = BeaconClaimedBoundary(
                eventID: pending.eventID, direction: pending.direction, binding: binding,
                owner: pending.owner, eventDateMs: pending.eventDateMs
            )
            trace("pendingReplayed", source: "reconcile")
            let result = await send(pending.direction, claim: claim, runtime: runtime, started: started)
            trace(result.attempt.diagnostic, source: "reconcile")
            switch settle(result, claim: claim) {
            case let .terminal(outcome):
                return await finish(outcome, first: result, claim: claim, runtime: runtime, deadlineMs: deadlineMs)
            case .pendingOnly:
                return outcome(result.attempt)
            }
        }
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

    private struct SendResult: Sendable {
        let attempt: Attempt
        let entryID: String?
    }

    private enum Settlement {
        case terminal(BeaconDispatchOutcome)
        case pendingOnly
    }

    private func settle(_ result: SendResult, claim: BeaconClaimedBoundary) -> Settlement {
        switch result.attempt {
        case .accepted, .rejected, .unknown:
            clearPendingIfMatching(claim.eventID)
            return .terminal(outcome(result.attempt))
        case .busy, .cancelled:
            restorePendingIfMatching(claim.eventID)
            return .pendingOnly
        }
    }

    private func finish(
        _ outcome: BeaconDispatchOutcome, first: SendResult, claim: BeaconClaimedBoundary,
        runtime: VehicleRuntime, deadlineMs: Int64
    ) async -> BeaconDispatchOutcome {
        if claim.direction == .enter, first.attempt == .accepted || first.attempt == .rejected {
            recordUnlockAttempt()
        }
        if first.attempt == .accepted, let entryID = first.entryID {
            await confirmIfBudgetAllows(
                claim: claim, runtime: runtime, entryID: entryID, deadlineMs: deadlineMs
            )
        }
        return outcome
    }

    private func send(
        _ direction: BeaconDirection, claim: BeaconClaimedBoundary,
        runtime: VehicleRuntime, started: Date
    ) async -> SendResult {
        markSendingIfMatching(claim.eventID)
        do {
            let result = try await runtime.performBeacon(direction, binding: claim.binding, started: started)
            let attempt: Attempt
            switch result.status {
            case .accepted: attempt = .accepted
            case .rejected: attempt = .rejected
            case .unknown: attempt = .unknown
            case .busy: attempt = .busy
            case .cancelled: attempt = .cancelled
            }
            return SendResult(attempt: attempt, entryID: result.entryId)
        } catch {
            return SendResult(attempt: .cancelled, entryID: nil)
        }
    }

    /// After an accepted command, spend remaining background budget on one bounded
    /// confirmation read when the ledger says the readback is due in time.
    private func confirmIfBudgetAllows(
        claim: BeaconClaimedBoundary, runtime: VehicleRuntime, entryID: String, deadlineMs: Int64
    ) async {
        let source = claim.direction.rawValue
        let now = clock().gwmMilliseconds
        guard let due = runtime.beaconConfirmDueAtMs(identity: claim.owner, entryID: entryID),
              due + 2_000 <= deadlineMs, due > now - 1_000 else {
            trace("confirmSkipped", source: source)
            return
        }
        if due > now {
            await waitUntilDue(Int(due - now))
        }
        guard !Task.isCancelled, clock().gwmMilliseconds + 500 < deadlineMs else { return }
        do {
            try await runtime.readStatusForDeferredLock(identity: claim.owner, deadlineMs: deadlineMs)
            trace("confirmRead", source: source)
        } catch {
            trace("confirmReadFailed", source: source)
        }
    }

    private func markSendingIfMatching(_ eventID: UUID) {
        _ = try? store.update { state, _ in
            guard state.pendingAction?.eventID == eventID else { return }
            state.pendingAction?.phase = .sending
        }
    }

    private func clearPendingIfMatching(_ eventID: UUID) {
        _ = try? store.update { state, _ in
            guard state.pendingAction?.eventID == eventID else { return }
            state.pendingAction = nil
        }
    }

    private func restorePendingIfMatching(_ eventID: UUID) {
        _ = try? store.update { state, _ in
            guard state.pendingAction?.eventID == eventID else { return }
            state.pendingAction?.phase = .pending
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
}
