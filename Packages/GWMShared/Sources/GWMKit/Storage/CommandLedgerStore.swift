import Foundation
import GWMCore

/// The shared source of truth. Projection files are replaceable caches.
public struct CommandLedger: Codable, Sendable, Equatable {
    public var schemaVersion = 3
    public var identity: ProjectionIdentity?
    public var version = 0
    public var lastStartMs: Int64?
    public var entries: [CommandLedgerEntry] = []
    var observed: WidgetProjection?
    var snapshot: VehicleSnapshot?
    /// Fixed WGS-84 reference for the saved address, or the pending lookup area.
    var addressAnchor: AddressAnchor?
    var summary: VehicleSummary?
    var refreshFailed: Bool?
    var lastRead: StatusReadLease?
    /// Recorded on acquisition of the shared GET lease, including failed or interrupted attempts.
    var lastStatusAttemptAtMs: Int64?
    var lastStatusOutcome: StatusDiagnostics.Outcome?
    var lastStatusResultID: UUID?
    var lastWidgetActions: [String: String]?

    init(identity: ProjectionIdentity? = nil, lastStartMs: Int64? = nil) {
        self.identity = identity
        self.lastStartMs = lastStartMs
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, identity, version, lastStartMs, entries, observed
        case lastStatusAttemptAtMs, lastStatusOutcome, lastStatusResultID
        case snapshot, addressAnchor, summary, refreshFailed, lastRead, lastWidgetActions
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try values.decode(Int.self, forKey: .schemaVersion)
        guard (1...3).contains(schema) else { throw StorageError.corruptedFile(CommandLedgerStore.fileName) }
        // v1 had neither a verified owner nor a dispatch clock.
        guard schema >= 2 else { return }
        version = try values.decode(Int.self, forKey: .version)
        identity = try values.decodeIfPresent(ProjectionIdentity.self, forKey: .identity)
        lastStartMs = try values.decodeIfPresent(Int64.self, forKey: .lastStartMs)
        entries = try values.decode([CommandLedgerEntry].self, forKey: .entries)
        observed = try values.decodeIfPresent(WidgetProjection.self, forKey: .observed)
        snapshot = try values.decodeIfPresent(VehicleSnapshot.self, forKey: .snapshot)
        addressAnchor = try values.decodeIfPresent(AddressAnchor.self, forKey: .addressAnchor)
        summary = try values.decodeIfPresent(VehicleSummary.self, forKey: .summary)
        refreshFailed = try values.decodeIfPresent(Bool.self, forKey: .refreshFailed)
        lastStatusAttemptAtMs = try values.decodeIfPresent(Int64.self, forKey: .lastStatusAttemptAtMs)
        lastStatusOutcome = try values.decodeIfPresent(StatusDiagnostics.Outcome.self, forKey: .lastStatusOutcome)
        lastStatusResultID = try values.decodeIfPresent(UUID.self, forKey: .lastStatusResultID)
        lastRead = try values.decodeIfPresent(StatusReadLease.self, forKey: .lastRead)
        lastWidgetActions = try values.decodeIfPresent([String: String].self, forKey: .lastWidgetActions)
        // After logout the only retained value may be the global send time.
        guard version >= 0, version < Int.max, (lastStartMs ?? 0) >= 0,
              identity != nil || (entries.isEmpty && observed == nil && snapshot == nil && addressAnchor == nil && summary == nil
                  && lastRead == nil && lastWidgetActions == nil && lastStatusAttemptAtMs == nil
                  && lastStatusOutcome == nil && lastStatusResultID == nil),
              summary == nil || summary?.vin == identity?.vin,
              observed == nil || observed?.identity == identity else {
            throw StorageError.corruptedFile(CommandLedgerStore.fileName)
        }
    }

    func active(resource: CommandLedgerEntry.Resource, nowMs: Int64) -> CommandLedgerEntry? {
        entries.last { $0.resource == resource && $0.isOpen && ($0.deadlineMs ?? 0) > nowMs }
    }

    var acceptedEngine: CommandLedgerEntry? {
        entries.last { $0.isEngineOperation && $0.phase == .accepted && $0.source == .app && $0.identity == identity }
    }

    mutating func trim(nowMs: Int64) {
        let cutoff = entries.count - 50
        guard cutoff > 0 else { return }
        // Also keep recent tombstones until their originating operation can no longer be admitted.
        let keepEngine = acceptedEngine.flatMap { entry in
            entry.engineTarget(at: nowMs) == nil ? nil : entry.id
        }
        entries = entries.enumerated().compactMap { index, entry in
            index >= cutoff || entry.id == keepEngine || entry.isOpen || (entry.deadlineMs ?? 0) > nowMs ? entry : nil
        }
    }
}

extension CommandLedgerEntry {
    var isEngineOperation: Bool {
        command == VehicleCommand.startEngine.rawValue || command == VehicleCommand.stopEngine.rawValue
    }

    func engineTarget(at nowMs: Int64) -> WidgetProjection.EngineTarget? {
        guard let receiptAtMs, let sentAtMs, sentAtMs <= receiptAtMs else { return nil }
        let target = WidgetProjection.EngineTarget(running: command == VehicleCommand.startEngine.rawValue,
                                                   acceptedAtMs: receiptAtMs)
        return target.valid(at: nowMs) ? target : nil
    }
}

extension AtomicJSONStore {
    func ledger(for identity: ProjectionIdentity, includeUndated: Bool = false) throws -> CommandLedger {
        if try load(CommandLedger.self, from: CommandLedgerStore.legacyName) != nil {
            throw StorageError.migrationRequired
        }
        let saved = try load(CommandLedger.self, from: CommandLedgerStore.fileName)
        guard var current = saved, current.identity?.matches(identity) == true else {
            return CommandLedger(identity: identity, lastStartMs: saved?.lastStartMs)
        }
        current.entries.removeAll {
            $0.identity?.matches(identity) != true || (!includeUndated && $0.deadlineMs == nil)
        }
        if current.observed?.identity.matches(identity) != true { current.observed = nil }
        return current
    }
}

public struct CommandLedgerStore: Sendable {
    public static let fileName = "vehicle-state.json"
    static let legacyName = "command-ledger.json"
    let db: AtomicJSONStore

    init(db: AtomicJSONStore) { self.db = db }

    public init(layout: StorageLayout) { db = AtomicJSONStore(layout: layout) }

    public func load() throws -> CommandLedger {
        try db.transaction { files in
            guard let identity = try files.session()?.vehicleIdentity else { return CommandLedger() }
            return try files.ledger(for: identity)
        }
    }

    /// All writers mutate the latest record under one lock. No caller can replace a
    /// complete ledger from an earlier read. Authoritative writes precede cache writes.
    @discardableResult
    func update<T>(
        identity: ProjectionIdentity, nowMs: Int64,
        _ body: (inout CommandLedger, SessionFile) throws -> T
    ) throws -> T {
        try updateAndProject(identity: identity, nowMs: nowMs, body).0
    }

    func projection(identity: ProjectionIdentity, nowMs: Int64) throws -> WidgetProjection? {
        try updateAndProject(identity: identity, nowMs: nowMs) { _, _ in () }.1
    }

    func updateAndProject<T>(
        identity: ProjectionIdentity, nowMs: Int64,
        _ body: (inout CommandLedger, SessionFile) throws -> T
    ) throws -> (T, WidgetProjection?) {
        var events: [(CommandLedgerEntry, CommandEvent)] = []
        var history: CommandLedger?
        let committed = try db.transaction { files -> (T, WidgetProjection?) in
            guard let session = try files.session(), session.vehicleIdentity?.matches(identity) == true else {
                throw SessionIdentityFailure.stale
            }
            var ledger = try files.ledger(for: identity, includeUndated: true)
            // Undated records can still have an owner. Keep them out of all control paths.
            let legacy = ledger.entries.filter { $0.deadlineMs == nil }
            if !legacy.isEmpty { ledger.entries.removeAll { $0.deadlineMs == nil } }
            let before = ledger
            CommandReconciler.advance(&ledger, nowMs: nowMs)
            let result = try body(&ledger, session)
            if before != ledger {
                for entry in ledger.entries {
                    let previous = before.entries.first { $0.id == entry.id }
                    guard previous != entry else { continue }
                    if previous == nil { events.append((entry, .admitted)) }
                    if previous?.sentAtMs == nil, entry.sentAtMs != nil { events.append((entry, .dispatch)) }
                    if previous?.receiptAtMs == nil, entry.receiptAtMs != nil { events.append((entry, .receipt)) }
                    if previous?.settledAtMs == nil, entry.settledAtMs != nil { events.append((entry, .finished)) }
                }
                ledger.version += 1
                // Capture the final result even for entries about to leave the send window.
                let untrimmed = ledger
                ledger.trim(nowMs: nowMs)
                if before.entries != untrimmed.entries || ledger.entries.count != untrimmed.entries.count || !legacy.isEmpty {
                    history = untrimmed
                    if !legacy.isEmpty { history?.entries.append(contentsOf: legacy) }
                }
                try files.save(ledger, to: Self.fileName)
            }
            let projection = ProjectionBuilder.build(ledger, nowMs: nowMs)
            if let projection {
                // A cache write is recoverable. Never fail a durable dispatch because of it.
                let cached = try? files.load(WidgetProjection.self, from: ProjectionStore.fileName)
                if cached?.identity != identity || cached?.version != projection.version {
                    try? files.save(projection, to: ProjectionStore.fileName)
                }
            }
            return (result, projection)
        }
        if let history {
            try? OperationHistoryStore(layout: db.layout, identity: identity).record(history)
        }
        for (entry, event) in events { log(entry, event: event, nowMs: nowMs) }
        return committed
    }
}
