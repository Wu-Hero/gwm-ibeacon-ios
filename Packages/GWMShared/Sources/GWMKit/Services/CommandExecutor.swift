import Foundation
import GWMCore

public struct CommandOutcome: Sendable, Equatable {
    public enum Status: String, Sendable, Equatable {
        /// Gateway accepted the command. Acceptance is not execution.
        case accepted
        case rejected
        /// Timeout, disconnect or 5xx: the gateway may or may not have the command.
        case unknown
        /// The same resource already has an unsettled command (§8.1).
        case busy
        case cancelled
    }

    public var status: Status
    public var code: String?
    public var message: String?
    public var entryId: String?

    public init(status: Status, code: String? = nil, message: String? = nil, entryId: String? = nil) {
        self.status = status
        self.code = code
        self.message = message
        self.entryId = entryId
    }
}

public enum CommandExecutionFailure: Error, Sendable, Equatable {
    case invalidVIN
}

/// Owns at most one dispatch per operation. A stored sending record can only
/// advance to a receipt or an observation. No restart path invokes this sender.
struct CommandExecutor: Sendable {
    let gateway: GatewayClient
    let gate: CommandGate
    let ledgerStore: CommandLedgerStore
    let clock: @Sendable () -> Date

    func execute(_ operation: VehicleOperation,
                 onAdmitted: (@Sendable () -> Void)? = nil) async throws -> CommandOutcome {
        guard let vin = operation.identity.vin, VehicleIdentity.normalizedVIN(vin) == vin else {
            throw CommandExecutionFailure.invalidVIN
        }
        let id = operation.id.uuidString
        if let status = try gate.reserve(operation, in: ledgerStore, clock: clock) {
            return CommandOutcome(status: status)
        }
        // The reservation is durable: render its target before waiting for the network.
        onAdmitted?()
        let request: GatewayRequest
        let headers: SessionHeaders
        let timeout: TimeInterval
        do {
            let sequence = CommandSequence.make(seed: id, digits: Int.random(in: 0..<10_000))
            request = try CommandEndpoint.sendCmd(vin: vin, command: operation.command, seqNo: sequence)
            admission: while true {
                try Task.checkCancellation()
                switch try gate.handoff(operation, in: ledgerStore, clock: clock) {
                case .cancelled: throw CancellationError()
                case let .wait(seconds): try await gate.sleep(seconds)
                case let .send(values):
                    headers = values
                    break admission
                }
            }
            try Task.checkCancellation()
            let instant = clock()
            guard operation.isCurrent(at: instant) else { throw CancellationError() }
            timeout = min(8, Double(operation.deadlineMs - instant.gwmMilliseconds) / 1_000)
        } catch {
            // A failed cleanup leaves a bounded reservation. Keep the original
            // pre-dispatch error and never allow another sender to take it over.
            let failure = error
            do {
                try cancelReservation(operation)
            } catch SessionIdentityFailure.stale {
                return CommandOutcome(status: .cancelled, entryId: id)
            } catch {
                ledgerStore.log(operation, event: .cancelWriteFailed, phase: .cancelled, nowMs: clock().gwmMilliseconds)
            }
            if failure is CancellationError { return CommandOutcome(status: .cancelled, entryId: id) }
            throw failure
        }

        let outcome: CommandOutcome
        do {
            let response = try await gateway.send(request, session: headers, timeout: timeout)
            if operation.isCurrent(at: clock()) {
                outcome = CommandOutcome(status: .accepted, code: response.code, message: response.message, entryId: id)
            } else {
                outcome = CommandOutcome(status: .unknown, entryId: id)
            }
        } catch let GatewayFailure.business(code, message) {
            outcome = CommandOutcome(status: .rejected, code: code, message: message, entryId: id)
        } catch {
            // Includes cancellation after handing the request off to transport.
            outcome = CommandOutcome(status: .unknown, entryId: id)
        }
        do {
            try record(outcome, for: operation)
            return outcome
        } catch {
            ledgerStore.log(operation, event: .receiptUnavailable, phase: .unknown, nowMs: clock().gwmMilliseconds)
            // The durable sending marker protects against redelivery even if the
            // receipt could not be committed or the account changed in flight.
            return CommandOutcome(status: .unknown, message: "receiptUnavailable", entryId: id)
        }
    }

    private func cancelReservation(_ operation: VehicleOperation) throws {
        let now = clock().gwmMilliseconds
        try ledgerStore.update(identity: operation.identity, nowMs: now) { ledger, _ in
            guard let index = ledger.entries.firstIndex(where: { $0.id == operation.id.uuidString }),
                  ledger.entries[index].isOpen else { return }
            ledger.entries[index].phase = .cancelled
            ledger.entries[index].confirmDueAtMs = nil
            ledger.entries[index].settledAtMs = now
        }
    }

    private func record(_ outcome: CommandOutcome, for operation: VehicleOperation) throws {
        let now = clock().gwmMilliseconds
        try ledgerStore.update(identity: operation.identity, nowMs: now) { ledger, _ in
            guard let index = ledger.entries.firstIndex(where: { $0.id == operation.id.uuidString }) else { return }
            var entry = ledger.entries[index]
            guard entry.isOpen, entry.sentAtMs != nil, entry.receiptAtMs == nil,
                  entry.phase == .sending || entry.phase == .unknown else { return }
            switch outcome.status {
            case .accepted: entry.phase = .accepted
            case .rejected: entry.phase = .rejected
            case .unknown: entry.phase = .unknown
            case .cancelled, .busy: return
            }
            entry.receiptAtMs = now
            // A set-point adjustment has no matching sensor. Keep an ambiguous
            // dispatch reserved until expiry, without scheduling a pointless GET.
            let receiptOnly = entry.target == nil && (entry.phase == .accepted || entry.resource == .stateless)
            if entry.phase == .rejected || receiptOnly {
                entry.settledAtMs = now
                entry.confirmDueAtMs = nil
            } else if entry.confirmDueAtMs != nil {
                entry.confirmDueAtMs = now + CommandReconciler.delayMs
            }
            ledger.entries[index] = entry
        }
    }
}
