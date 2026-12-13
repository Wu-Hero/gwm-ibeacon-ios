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
    case storage(String)
}

/// Sends one command exactly once. It paces through `CommandGate`, records the
/// attempt in the ledger *before* the request leaves, and never retries: an
/// unknown result stays unknown and is settled by the next real status read.
public struct CommandExecutor: Sendable {
    private let gateway: GatewayClient
    private let gate: CommandGate
    private let ledgerStore: CommandLedgerStore
    private let clock: @Sendable () -> Date
    private let nextSequence: @Sendable () -> String
    private let requestTimeout: TimeInterval

    public init(
        gateway: GatewayClient,
        gate: CommandGate,
        ledgerStore: CommandLedgerStore,
        clock: @escaping @Sendable () -> Date = { Date() },
        requestTimeout: TimeInterval = 8,
        sequence: @escaping @Sendable () -> String = {
            CommandSequence.make(seed: UUID().uuidString, digits: Int.random(in: 0..<10_000))
        }
    ) {
        self.gateway = gateway
        self.gate = gate
        self.ledgerStore = ledgerStore
        self.clock = clock
        self.requestTimeout = requestTimeout
        self.nextSequence = sequence
    }

    public func execute(
        _ command: VehicleCommand,
        vin rawVIN: String,
        session: SessionHeaders,
        timeout: TimeInterval? = nil
    ) async throws -> CommandOutcome {
        guard let vin = VehicleIdentity.normalizedVIN(rawVIN) else {
            throw CommandExecutionFailure.invalidVIN
        }
        let now = clock()
        let entryId = UUID().uuidString
        let ledger: CommandLedger
        do {
            ledger = try ledgerStore.load()
        } catch {
            throw CommandExecutionFailure.storage("ledger-load")
        }
        if command.deduplicatesWhilePending,
           ledger.active(resource: command.ledgerResource, now: now) != nil {
            return CommandOutcome(status: .busy, entryId: nil)
        }

        await gate.waitForTurn()

        var entry = CommandLedgerEntry(
            id: entryId,
            resource: command.ledgerResource,
            command: command.rawValue,
            phase: .pending,
            createdAtMs: Self.milliseconds(now)
        )
        try persist(entry)

        let request: GatewayRequest
        do {
            request = try CommandEndpoint.sendCmd(vin: vin, command: command, seqNo: nextSequence())
        } catch {
            entry.phase = .unknown
            entry.settledAtMs = Self.milliseconds(clock())
            try persist(entry)
            return CommandOutcome(status: .unknown, entryId: entryId)
        }

        let limit = min(requestTimeout, timeout ?? requestTimeout)
        do {
            let response = try await gateway.send(request, session: session, timeout: limit)
            entry.phase = .accepted
            entry.settledAtMs = Self.milliseconds(clock())
            try persist(entry)
            return CommandOutcome(
                status: .accepted,
                code: response.code,
                message: response.message,
                entryId: entryId
            )
        } catch let failure as GatewayFailure {
            switch failure {
            case let .business(code, message):
                entry.phase = .rejected
                entry.settledAtMs = Self.milliseconds(clock())
                try persist(entry)
                return CommandOutcome(
                    status: .rejected,
                    code: code,
                    message: message,
                    entryId: entryId
                )
            case .transport, .httpStatus, .invalidEnvelope, .invalidURL, .invalidBodyEncoding:
                entry.phase = .unknown
                entry.settledAtMs = Self.milliseconds(clock())
                try persist(entry)
                return CommandOutcome(
                    status: .unknown,
                    message: Self.describe(failure),
                    entryId: entryId
                )
            }
        }
    }

    private func persist(_ entry: CommandLedgerEntry) throws {
        do {
            var ledger = try ledgerStore.load()
            if let index = ledger.entries.firstIndex(where: { $0.id == entry.id }) {
                ledger.entries[index] = entry
            } else {
                ledger.entries.append(entry)
            }
            try ledgerStore.save(ledger)
        } catch {
            throw CommandExecutionFailure.storage("ledger-save")
        }
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func describe(_ failure: GatewayFailure) -> String {
        switch failure {
        case .transport: "transport"
        case let .httpStatus(status): "httpStatus(\(status))"
        case .invalidEnvelope: "invalidEnvelope"
        case .invalidURL: "invalidURL"
        case .invalidBodyEncoding: "invalidBodyEncoding"
        case let .business(code, _): "business(\(code))"
        }
    }
}
