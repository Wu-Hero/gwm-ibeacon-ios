import Foundation
import GWMCore

public struct SessionStore: Sendable {
    public static let fileName = "session.json"
    private let store: AtomicJSONStore
    private let lockURL: URL

    public init(layout: StorageLayout) {
        self.store = AtomicJSONStore(layout: layout)
        self.lockURL = layout.url(".store.lock")
    }

    public func load() throws -> SessionFile? {
        try withFileLock(lockURL) {
            try store.load(SessionFile.self, from: Self.fileName)
        }
    }

    public func save(_ session: SessionFile) throws {
        try withFileLock(lockURL) {
            try store.save(session, to: Self.fileName)
        }
    }

    /// Conditional commit for refresh paths: the writer must present the
    /// generation and revision it read, and may not switch identity. Returns
    /// `false` (stale) instead of overwriting a newer session.
    @discardableResult
    public func save(
        _ session: SessionFile,
        expectedEpoch: String?,
        expectedRevision: Int?
    ) throws -> Bool {
        try withFileLock(lockURL) {
            if let existing = try store.load(SessionFile.self, from: Self.fileName) {
                if let expectedEpoch, existing.identityEpoch != expectedEpoch { return false }
                if let expectedRevision, existing.sessionRevision != expectedRevision { return false }
                if existing.identityEpoch != session.identityEpoch { return false }
            } else if expectedEpoch != nil || expectedRevision != nil {
                return false
            }
            try store.save(session, to: Self.fileName)
            return true
        }
    }

    public func clear() throws {
        try withFileLock(lockURL) {
            try store.remove(Self.fileName)
        }
    }
}

public struct ProjectionStore: Sendable {
    public static let fileName = "widget-projection.json"
    private let store: AtomicJSONStore
    private let lockURL: URL

    public init(layout: StorageLayout) {
        self.store = AtomicJSONStore(layout: layout)
        self.lockURL = layout.url(".store.lock")
    }

    public func load() throws -> WidgetProjection? {
        try withFileLock(lockURL) {
            try store.load(WidgetProjection.self, from: Self.fileName)
        }
    }

    /// Rejects stale writers: same identity required and version must increase.
    @discardableResult
    public func save(_ projection: WidgetProjection, expectedIdentity: ProjectionIdentity? = nil) throws -> Bool {
        try withFileLock(lockURL) {
            if let expectedIdentity, !projection.identity.matches(expectedIdentity) { return false }
            if let existing = try store.load(WidgetProjection.self, from: Self.fileName) {
                if existing.version >= projection.version { return false }
                if let expectedIdentity, !existing.identity.matches(expectedIdentity) { return false }
            }
            try store.save(projection, to: Self.fileName)
            return true
        }
    }

    public func clear() throws {
        try withFileLock(lockURL) {
            try store.remove(Self.fileName)
        }
    }
}

public struct CommandLedger: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var entries: [CommandLedgerEntry]

    public init(schemaVersion: Int = 1, entries: [CommandLedgerEntry] = []) {
        self.schemaVersion = schemaVersion
        self.entries = entries
    }

    public func active(resource: CommandLedgerEntry.Resource, now: Date = .now) -> CommandLedgerEntry? {
        entries.first {
            $0.resource == resource &&
            ($0.phase == .pending || $0.phase == .accepted) &&
            now.timeIntervalSince1970 * 1000 - Double($0.createdAtMs) < 60_000
        }
    }
}

public struct CommandLedgerStore: Sendable {
    public static let fileName = "command-ledger.json"
    private let store: AtomicJSONStore
    private let lockURL: URL

    public init(layout: StorageLayout) {
        self.store = AtomicJSONStore(layout: layout)
        self.lockURL = layout.url(".store.lock")
    }

    public func load() throws -> CommandLedger {
        try withFileLock(lockURL) {
            try store.load(CommandLedger.self, from: Self.fileName) ?? CommandLedger()
        }
    }

    public func save(_ ledger: CommandLedger) throws {
        var trimmed = ledger
        trimmed.entries = Array(trimmed.entries.suffix(50))
        try withFileLock(lockURL) {
            try store.save(trimmed, to: Self.fileName)
        }
    }

    public func clear() throws {
        try withFileLock(lockURL) {
            try store.remove(Self.fileName)
        }
    }
}
