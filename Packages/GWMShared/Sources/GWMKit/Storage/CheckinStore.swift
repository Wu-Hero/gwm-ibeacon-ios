import Foundation
import GWMCore

/// Durable daily check-in state in its own file. Only the preference and progress live
/// here; credentials are read from the session at request time and never copied in.
public struct CheckinStore: Sendable {
    public static let fileName = "checkin.json"
    let db: AtomicJSONStore

    public init(layout: StorageLayout) {
        db = AtomicJSONStore(layout: layout)
    }

    public func load() throws -> CheckinState {
        try db.transaction { files in
            Self.read(files)
        }
    }

    /// Progress and preference share one transaction so a switch change can never be
    /// overwritten by a check-in result that was computed from an older state.
    @discardableResult
    func update<T>(_ body: (inout CheckinState) throws -> T) throws -> T {
        var result: T?
        try db.transaction { files in
            var state = Self.read(files)
            result = try body(&state)
            state.schemaVersion = CheckinState.currentSchemaVersion
            try files.save(state, to: Self.fileName)
        }
        guard let result else { throw StorageError.corruptedFile(Self.fileName) }
        return result
    }

    public func clear() throws {
        try db.transaction { files in
            try files.remove(Self.fileName)
        }
    }

    private static func read(_ files: AtomicJSONStore) -> CheckinState {
        do {
            guard let state = try files.load(CheckinState.self, from: Self.fileName),
                  state.schemaVersion == CheckinState.currentSchemaVersion else { return CheckinState() }
            return state
        } catch {
            // A missing, unreadable or unknown-schema file reads as the resting state.
            return CheckinState()
        }
    }
}
