import Foundation
import GWMCore

extension AtomicJSONStore {
    func requireCurrent(_ identity: ProjectionIdentity) throws {
        try transaction { files in
            guard try files.session()?.vehicleIdentity?.matches(identity) == true else {
                throw SessionIdentityFailure.stale
            }
        }
    }
}

extension VehicleRuntime {
    private func retainedHistory(for identity: ProjectionIdentity) throws -> CommandLedger {
        try Task.checkCancellation()
        return try observations.store.db.transaction { files in
            guard role == .app, try files.session()?.vehicleIdentity?.matches(identity) == true else {
                throw SessionIdentityFailure.stale
            }
            return try files.ledger(for: identity, includeUndated: true)
        }
    }

    public func history(
        for identity: ProjectionIdentity, source: CommandLedgerEntry.Source? = nil,
        phase: WidgetProjection.Phase? = nil, before: OperationHistoryRecord? = nil, limit: Int = 30
    ) async throws -> OperationHistoryPage {
        let retained = try retainedHistory(for: identity)
        let db = observations.store.db
        let history = try OperationHistoryStore(layout: db.layout, identity: identity)
        let page = try history.page(retained: retained, nowMs: clock().gwmMilliseconds, source: source,
                                    phase: phase, before: before, limit: limit)
        try Task.checkCancellation()
        try db.requireCurrent(identity)
        return page
    }

    public func clearHistory(for identity: ProjectionIdentity) async throws {
        let retained = try retainedHistory(for: identity)
        let history = try OperationHistoryStore(layout: observations.store.db.layout, identity: identity)
        try history.clear(retained: retained)
    }

    private func readDiagnostics<T>(for identity: ProjectionIdentity, _ read: (DiagnosticsLog) throws -> T) throws -> T {
        guard role == .app else { throw SessionIdentityFailure.stale }
        let db = observations.store.db
        try Task.checkCancellation()
        try db.requireCurrent(identity)
        let result = try read(DiagnosticsLog(layout: db.layout, now: clock))
        try Task.checkCancellation()
        try db.requireCurrent(identity)
        return result
    }

    public func diagnostics(for identity: ProjectionIdentity) async throws -> DiagnosticsReport {
        try readDiagnostics(for: identity) { try $0.report() }
    }

    /// Fresh, re-encoded JSON lines. Never offer a live shared file to the exporter.
    public func exportDiagnostics(for identity: ProjectionIdentity) async throws -> Data {
        try readDiagnostics(for: identity) { try $0.export() }
    }
}
