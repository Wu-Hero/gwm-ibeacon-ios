import Foundation
import GWMCore

/// A read-only result. History never supplies an operation for dispatch or recovery.
public struct OperationHistoryRecord: Identifiable, Equatable, Sendable {
    public let id: String
    public let command: VehicleCommand?
    public let source: CommandLedgerEntry.Source?
    public let phase: WidgetProjection.Phase
    public let createdAtMs: Int64
    public let sentAtMs: Int64?
    public let receiptAtMs: Int64?
    public let settledAtMs: Int64?

    fileprivate init(_ entry: CommandLedgerEntry) {
        id = entry.id
        command = VehicleCommand(rawValue: entry.command)
        source = entry.source
        phase = entry.phase
        createdAtMs = entry.createdAtMs
        sentAtMs = entry.sentAtMs
        receiptAtMs = entry.receiptAtMs
        settledAtMs = entry.settledAtMs
    }
}

public struct OperationHistoryPage: Equatable, Sendable {
    public let records: [OperationHistoryRecord]
    public let hasMore: Bool
}

/// The history lock lives in a separate directory. Writers run after the ledger
/// commit. A subsequent observation or query can recover a missed write.
struct OperationHistoryStore: Sendable {
    private struct Saved: Codable {
        let revision: Int
        let entry: CommandLedgerEntry
    }

    private struct Archive: Codable {
        let owner: String
        var records: [String: Saved] = [:]
        // Also reject late post-commit snapshots that predate a clear. A later
        // login can restart the ledger revision at zero for the same account.
        var clearedEpoch: String?
        var clearedThrough: Int?
        var cleared: Set<String> = []

        mutating func merge(_ ledger: CommandLedger, for identity: ProjectionIdentity) -> Bool {
            guard ledger.identity == identity else { return false }
            if let clearedThrough, ledger.version <= clearedThrough, let epoch = identity.identityEpoch,
               clearedEpoch == RequestSigner.sha256Hex(epoch) { return false }
            var changed = false
            for var entry in ledger.entries {
                guard entry.identity?.matches(identity) == true, !entry.id.isEmpty,
                      !cleared.contains(entry.id) else { continue }
                // No account, VIN, epoch, transport data or opaque legacy command text on disk.
                entry.identity = nil
                entry.command = VehicleCommand(rawValue: entry.command)?.rawValue ?? ""
                if let previous = records[entry.id],
                   previous.revision >= ledger.version || previous.entry == entry { continue }
                records[entry.id] = Saved(revision: ledger.version, entry: entry)
                changed = true
            }
            return changed
        }
    }

    private let files: AtomicJSONStore
    private let identity: ProjectionIdentity
    private let owner: String
    private var name: String { owner + ".json" }

    init(layout: StorageLayout, identity: ProjectionIdentity) throws {
        guard identity.matches(identity), let account = identity.ssoId, let vin = identity.vin else {
            throw SessionIdentityFailure.stale
        }
        files = AtomicJSONStore(layout: StorageLayout(root: layout.directory("history")))
        self.identity = identity
        // An epoch authorizes a read. It must not partition history on re-login.
        owner = RequestSigner.sha256Hex("\(account.utf8.count):\(account)\(vin)")
    }

    private func load() throws -> Archive {
        let archive = try files.load(Archive.self, from: name) ?? Archive(owner: owner)
        guard archive.owner == owner else { throw StorageError.corruptedFile(name) }
        return archive
    }

    func record(_ ledger: CommandLedger) throws {
        guard !ledger.entries.isEmpty, ledger.identity == identity else { return }
        try files.layout.ensureDirectory(files.layout.root)
        // Never delay a handoff behind a history browser or another process.
        let lock = try FileLock(url: files.layout.url(".store.lock"), nonBlocking: true)
        try withExtendedLifetime(lock) {
            var archive = try load()
            if archive.merge(ledger, for: identity) { try files.save(archive, to: name) }
        }
    }

    func page(
        retained: CommandLedger, nowMs: Int64, source: CommandLedgerEntry.Source?, phase: WidgetProjection.Phase?,
        before: OperationHistoryRecord?, limit: Int
    ) throws -> OperationHistoryPage {
        let archive = try files.transaction { _ in
            var archive = try load()
            if archive.merge(retained, for: identity) { try files.save(archive, to: name) }
            return archive
        }
        // Expire unfinished operations in a disposable copy, including those from a prior login.
        var snapshot = CommandLedger(identity: identity)
        snapshot.entries = archive.records.values.map { saved in
            var entry = saved.entry
            entry.identity = identity
            return entry
        }
        CommandReconciler.advance(&snapshot, nowMs: nowMs)
        let matches = snapshot.entries.filter { entry in
            if let source, entry.source != source { return false }
            if let phase, entry.phase != phase { return false }
            guard let before else { return true }
            return (entry.createdAtMs, entry.id) < (before.createdAtMs, before.id)
        }.sorted { ($0.createdAtMs, $0.id) > ($1.createdAtMs, $1.id) }
        let size = min(100, max(1, limit))
        return OperationHistoryPage(records: matches.prefix(size).map(OperationHistoryRecord.init),
                                    hasMore: matches.count > size)
    }

    func clear(retained: CommandLedger) throws {
        try files.transaction { _ in
            var archive = Archive(owner: owner)
            archive.clearedEpoch = identity.identityEpoch.map(RequestSigner.sha256Hex)
            archive.clearedThrough = retained.version
            archive.cleared = Set(retained.entries.map(\.id))
            try files.save(archive, to: name)
        }
    }
}
