import Foundation
import GWMCore

struct LoginAttempt: Codable, Equatable, Sendable {
    static let file = ".login-attempt.json"
    let id: UUID
    let epoch: String?
    let revision: Int?
}

extension AtomicJSONStore {
    func session() throws -> SessionFile? {
        try load(SessionFile.self, from: SessionStore.fileName)
    }

    /// Called with the shared lock held. Only identity transitions may rotate the epoch.
    func commit(_ updated: SessionFile, replacing previous: SessionFile?, rotate: Bool) throws -> Bool {
        let current = try session()
        guard current?.identityEpoch == previous?.identityEpoch,
              current?.sessionRevision == previous?.sessionRevision,
              updated.sessionRevision == (current?.sessionRevision ?? 0) + 1,
              !updated.identityEpoch.isEmpty,
              (updated.identityEpoch != current?.identityEpoch) == rotate else { return false }
        if !rotate {
            guard updated.status == current?.status, updated.ssoId == current?.ssoId,
                  updated.vin == current?.vin else { return false }
        }
        try save(updated, to: SessionStore.fileName)
        if rotate {
            // The session is authoritative even if cleanup fails. Keep the global send clock.
            try? remove(ProjectionStore.fileName)
            try? remove(LoginAttempt.file)
            try? remove(RenewalKind.access.file)
            try? remove(RenewalKind.security.file)
            if let prior = try? load(CommandLedger.self, from: CommandLedgerStore.fileName) {
                if let last = prior.lastStartMs {
                    let cleared = CommandLedger(identity: updated.vehicleIdentity, lastStartMs: last)
                    try? save(cleared, to: CommandLedgerStore.fileName)
                } else {
                    try? remove(CommandLedgerStore.fileName)
                }
            }
        }
        return true
    }
}

public struct SessionStore: Sendable {
    public static let fileName = "session.json"
    let db: AtomicJSONStore

    init(db: AtomicJSONStore) { self.db = db }

    public init(layout: StorageLayout) {
        db = AtomicJSONStore(layout: layout)
    }

    public func load() throws -> SessionFile? {
        try db.transaction { try $0.session() }
    }

    func beginLogin() throws -> LoginAttempt {
        try db.transaction { files in
            try Task.checkCancellation()
            let previous = try files.session()
            let attempt = LoginAttempt(id: UUID(), epoch: previous?.identityEpoch, revision: previous?.sessionRevision)
            try files.save(attempt, to: LoginAttempt.file)
            return attempt
        }
    }

    func finishLogin(_ attempt: LoginAttempt) throws {
        try db.transaction { files in
            if try files.load(LoginAttempt.self, from: LoginAttempt.file) == attempt {
                try files.remove(LoginAttempt.file)
            }
        }
    }
}

public struct ProjectionStore: Sendable {
    public static let fileName = "widget-projection.json"
    let db: AtomicJSONStore

    public init(layout: StorageLayout) {
        db = AtomicJSONStore(layout: layout)
    }

    public func load(now: Date = .now) throws -> WidgetProjection? {
        guard let identity = try db.transaction({ try $0.session()?.vehicleIdentity }) else { return nil }
        return try CommandLedgerStore(db: db).projection(identity: identity, nowMs: now.gwmMilliseconds)
    }
}
