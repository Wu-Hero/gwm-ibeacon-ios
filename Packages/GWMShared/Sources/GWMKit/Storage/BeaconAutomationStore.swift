import Foundation
import GWMCore

public struct BeaconDeferredLock: Codable, Sendable, Equatable {
    public var owner: ProjectionIdentity
    public var createdAtMs: Int64

    public init(owner: ProjectionIdentity, createdAtMs: Int64) {
        self.owner = owner
        self.createdAtMs = createdAtMs
    }
}

/// Durable beacon automation settings and boundary state. Kept apart from the command ledger.
public struct BeaconAutomationState: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var enabled: Bool
    public var binding: BeaconBinding?
    public var boundary: BeaconBoundaryState
    public var unlockActionTimesMs: [Int64]
    public var deferredLock: BeaconDeferredLock?
    /// Generalized replacement for `deferredLock` (both directions). Kept optional for v1 compatibility.
    public var pendingAction: BeaconPendingAction?

    public init(
        schemaVersion: Int = BeaconAutomationState.currentSchemaVersion,
        enabled: Bool = false,
        binding: BeaconBinding? = nil,
        boundary: BeaconBoundaryState = BeaconBoundaryState(),
        unlockActionTimesMs: [Int64] = [],
        deferredLock: BeaconDeferredLock? = nil,
        pendingAction: BeaconPendingAction? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.enabled = enabled
        self.binding = binding
        self.boundary = boundary
        self.unlockActionTimesMs = unlockActionTimesMs
        self.deferredLock = deferredLock
        self.pendingAction = pendingAction
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, enabled, binding, boundary, unlockActionTimesMs, deferredLock, pendingAction
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        guard schema == Self.currentSchemaVersion else {
            throw StorageError.corruptedFile(BeaconAutomationStore.fileName)
        }
        schemaVersion = schema
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        binding = try values.decodeIfPresent(BeaconBinding.self, forKey: .binding)
        boundary = try values.decodeIfPresent(BeaconBoundaryState.self, forKey: .boundary) ?? BeaconBoundaryState()
        unlockActionTimesMs = try values.decodeIfPresent([Int64].self, forKey: .unlockActionTimesMs) ?? []
        deferredLock = try values.decodeIfPresent(BeaconDeferredLock.self, forKey: .deferredLock)
        pendingAction = try values.decodeIfPresent(BeaconPendingAction.self, forKey: .pendingAction)
    }

    /// Folds the legacy exit-only deferred lock into the generalized pending action on read.
    /// The derived eventID is deterministic so CAS operations across loads still match
    /// when the legacy file has not been rewritten yet.
    public mutating func normalizeLegacyPending() {
        if pendingAction == nil, let legacy = deferredLock {
            let half = String(format: "%016llx", UInt64(bitPattern: legacy.createdAtMs))
            let hex = half + half
            let first = hex.prefix(8)
            let rest1 = hex.dropFirst(8)
            let second = rest1.prefix(4)
            let rest2 = rest1.dropFirst(4)
            let third = rest2.prefix(4)
            let rest3 = rest2.dropFirst(4)
            let fourth = rest3.prefix(4)
            let fifth = rest3.dropFirst(4)
            let id = UUID(uuidString: "\(first)-\(second)-\(third)-\(fourth)-\(fifth)") ?? UUID()
            pendingAction = BeaconPendingAction(
                eventID: id, direction: .exit, owner: legacy.owner,
                eventDateMs: legacy.createdAtMs, createdAtMs: legacy.createdAtMs,
                phase: .pending
            )
        }
        deferredLock = nil
    }
}

public struct BeaconAutomationStore: Sendable {
    public static let fileName = "beacon-automation.json"
    let db: AtomicJSONStore

    public init(layout: StorageLayout) {
        db = AtomicJSONStore(layout: layout)
    }

    struct LoadResult: Sendable {
        let state: BeaconAutomationState
        let corrupted: Bool
    }

    func loadResult() throws -> LoadResult {
        try db.transaction { files in
            do {
                var state = try files.load(BeaconAutomationState.self, from: Self.fileName) ?? BeaconAutomationState()
                state.normalizeLegacyPending()
                return LoadResult(state: state, corrupted: false)
            } catch StorageError.corruptedFile {
                // Fail closed to the disabled baseline. The command ledger is never touched here.
                return LoadResult(state: BeaconAutomationState(), corrupted: true)
            }
        }
    }

    public func load() throws -> BeaconAutomationState {
        try loadResult().state
    }

    /// One transaction reads the session identity and the current state, applies `body`
    /// and persists the result under the shared file lock.
    @discardableResult
    func update<T>(
        _ body: (inout BeaconAutomationState, ProjectionIdentity?) throws -> T
    ) throws -> (value: T, corrupted: Bool) {
        var result: T?
        var corrupted = false
        try db.transaction { files in
            let session = try files.session()
            let loaded: LoadResult
            do {
                var state = try files.load(BeaconAutomationState.self, from: Self.fileName) ?? BeaconAutomationState()
                state.normalizeLegacyPending()
                loaded = LoadResult(state: state, corrupted: false)
            } catch StorageError.corruptedFile {
                loaded = LoadResult(state: BeaconAutomationState(), corrupted: true)
            }
            corrupted = loaded.corrupted
            var state = loaded.state
            let value = try body(&state, session?.vehicleIdentity)
            state.schemaVersion = BeaconAutomationState.currentSchemaVersion
            try files.save(state, to: Self.fileName)
            result = value
        }
        guard let result else { throw StorageError.corruptedFile(Self.fileName) }
        return (value: result, corrupted: corrupted)
    }

    /// Rewrite the default disabled state after a corrupted file was detected.
    func resetCorrupted() {
        _ = try? update { state, _ in state = BeaconAutomationState() }
    }
}
