import Foundation
import GWMCore

/// Timing policy only. The shared ledger owns the last dispatch and the queue
/// reservations. A wakeup gives permission to check again, never to send directly.
struct CommandGate: Sendable {
    static let minimumSpacing: TimeInterval = 3
    let spacing: TimeInterval
    let sleep: @Sendable (TimeInterval) async throws -> Void

    init(
        spacing: TimeInterval = CommandGate.minimumSpacing,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    ) {
        self.spacing = spacing
        self.sleep = sleep
    }

    enum Turn {
        case wait(TimeInterval)
        case send(SessionHeaders)
        case cancelled
    }

    func reserve(
        _ operation: VehicleOperation, in store: CommandLedgerStore, clock: @Sendable () -> Date
    ) throws -> CommandOutcome.Status? {
        try store.update(identity: operation.identity, nowMs: clock().gwmMilliseconds) { ledger, session in
            let now = clock()
            guard !Task.isCancelled, operation.isCurrent(at: now) else { return .cancelled }
            let command = operation.command
            let id = operation.id.uuidString
            guard !ledger.entries.contains(where: { $0.id == id }) else { return .busy }
            // Engine commands have receipt-only outcomes. Serialize both directions until
            // settlement, independently of unrelated receipt-only commands such as find.
            if command == .startEngine || command == .stopEngine {
                guard !ledger.entries.contains(where: { $0.isEngineOperation && $0.isOpen }) else { return .busy }
            }
            for resource in command.blockingResources {
                if ledger.active(resource: resource, nowMs: now.gwmMilliseconds) != nil { return .busy }
            }
            guard VehicleActionPolicy.matches(operation, in: ledger, at: now) else { return .cancelled }
            _ = try session.controlHeaders(at: now)
            var entry = CommandLedgerEntry(
                id: id, resource: command.ledgerResource, command: command.rawValue,
                phase: .pending, target: command.observedTarget, createdAtMs: operation.createdAtMs
            )
            entry.identity = operation.identity
            entry.source = operation.source
            entry.baselineAtMs = ledger.observed?.sampleAtMs
            entry.deadlineMs = operation.deadlineMs
            ledger.entries.append(entry)
            return nil
        }
    }

    /// The only transition into sending. No preliminary check grants a later
    /// dispatch. The shared clock, baseline and send marker move together.
    func handoff(
        _ operation: VehicleOperation, in store: CommandLedgerStore, clock: @Sendable () -> Date
    ) throws -> Turn {
        try store.update(identity: operation.identity, nowMs: clock().gwmMilliseconds) { ledger, session in
            let now = clock()
            guard let index = ledger.entries.firstIndex(where: { $0.id == operation.id.uuidString }),
                  ledger.entries[index].phase == .pending, ledger.entries[index].isOpen,
                  ledger.entries[index].command == operation.command.rawValue,
                  ledger.entries[index].source == operation.source,
                  ledger.entries[index].resource == operation.command.ledgerResource,
                  ledger.entries[index].createdAtMs == operation.createdAtMs,
                  let deadline = ledger.entries[index].deadlineMs, deadline > now.gwmMilliseconds,
                  !Task.isCancelled, operation.isCurrent(at: now),
                  VehicleActionPolicy.matches(operation, in: ledger, at: now) else { return .cancelled }
            if let last = ledger.lastStartMs {
                guard last >= 0, last <= now.gwmMilliseconds else { return .cancelled }
                let elapsed = now.gwmMilliseconds - last
                let remaining = Int64((spacing * 1000).rounded()) - elapsed
                if remaining > 0 {
                    guard remaining < deadline - now.gwmMilliseconds else { return .cancelled }
                    return .wait(TimeInterval(remaining) / 1000)
                }
            }
            let headers = try session.controlHeaders(at: now)
            var entry = ledger.entries[index]
            entry.phase = .sending
            entry.sentAtMs = now.gwmMilliseconds
            entry.baselineAtMs = ledger.observed?.sampleAtMs ?? entry.baselineAtMs
            if entry.target != nil {
                entry.confirmDueAtMs = now.gwmMilliseconds + CommandReconciler.requestTimeoutMs + CommandReconciler.delayMs
            }
            ledger.entries[index] = entry
            ledger.lastStartMs = now.gwmMilliseconds
            return .send(headers)
        }
    }
}

extension SessionFile {
    func controlHeaders(at now: Date) throws -> SessionHeaders {
        guard let vin = vehicleIdentity?.vin, !securityToken.isEmpty,
              (accessTokenRemaining(now: now) ?? 0) > 0,
              (securityTokenRemaining(now: now) ?? 0) > 0,
              (accessRefreshBlockedUntilMs ?? 0) <= now.gwmMilliseconds,
              (securityRefreshBlockedUntilMs ?? 0) <= now.gwmMilliseconds else {
            throw VehicleServiceFailure.credentialUnavailable
        }
        return SessionHeaders(accessToken: accessToken, vin: vin, securityToken: securityToken)
    }
}
