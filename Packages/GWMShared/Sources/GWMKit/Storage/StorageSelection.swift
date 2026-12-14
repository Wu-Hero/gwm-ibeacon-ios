import Foundation
import GWMCore

/// Only the host may select a private store. A file error in a valid group
/// must never turn into a second, apparently empty account.
enum StorageSelection {
    static let pending = ".transfer-in-progress.json"
    private static let retired = ".transfer-verified.json"
    static let installation = "installation.json"
    private static let auxiliary = ["artwork", "history"]

    static func resolve(
        _ role: AppBootstrap.Role, group: String, protectedDataAvailable: Bool,
        privateRoot: URL, onTransfer: (() -> Void)? = nil,
        resolveGroup: (String) throws -> StorageLayout = StorageLayout.appGroup
    ) throws -> StorageLayout {
        guard protectedDataAvailable else { throw StorageError.protectedData }
        let shared: StorageLayout
        do {
            shared = try resolveGroup(group)
        } catch let failure as SharedContainer.Failure {
            // The widget can only report; the host keeps working from its private store.
            guard role == .app else { throw failure }
            return try fallback(reason: failure.reason, report: failure.report, privateRoot: privateRoot)
        } catch let error as StorageError where role == .app && [.missingContainer, .noCommonGroup].contains(error) {
            return try fallback(reason: error, report: nil, privateRoot: privateRoot)
        }
        guard !shared.isStandalone else { throw StorageError.missingContainer }
        if role == .app {
            let local = StorageLayout(root: privateRoot, isStandalone: true)
            if try transfer(from: AtomicJSONStore(layout: local), to: AtomicJSONStore(layout: shared)) {
                onTransfer?()
            }
        }
        return shared
    }

    /// An isolated store is only usable while no handover marker survives from an earlier attempt.
    private static func fallback(reason: StorageError, report: ContainerReport?,
                                 privateRoot: URL) throws -> StorageLayout {
        let local = StorageLayout(root: privateRoot,
                                  location: reason == .noCommonGroup ? .noCommonGroup : .standalone,
                                  report: report)
        try AtomicJSONStore(layout: local).exclusively { files in
            guard try files.load(Bool.self, from: retired) == nil,
                  try files.load(Bool.self, from: pending) == nil else {
                throw StorageError.migrationRequired
            }
        }
        return local
    }

    private struct Archive: Equatable {
        let installationID: String?
        let session: SessionFile?
        let state: CommandLedger?

        init(_ files: AtomicJSONStore) throws {
            installationID = try files.load(String.self, from: installation)
            session = try files.session()
            state = try files.load(CommandLedger.self, from: CommandLedgerStore.fileName)
        }

        func check() throws {
            guard let installationID, !installationID.isEmpty,
                  session.map({ $0.schemaVersion == 1 && $0.deviceId == installationID &&
                      !$0.identityEpoch.isEmpty && $0.sessionRevision >= 0 && $0.updatedAtMs >= 0 &&
                      ($0.status == .signedOut ? !$0.isActive && $0.vin == nil && $0.accessToken.isEmpty :
                       $0.isActive && $0.ssoId?.isEmpty == false && ($0.vin == nil || $0.vehicleIdentity != nil))
                  }) ?? true else { throw BootstrapFailure.corrupt }
            guard let state else { return }
            guard state.identity == nil || state.identity == session?.vehicleIdentity,
                  state.entries.allSatisfy({ entry in
                      guard entry.identity == state.identity, let deadline = entry.deadlineMs,
                            entry.createdAtMs >= 0, deadline >= entry.createdAtMs,
                            deadline - entry.createdAtMs <= VehicleOperation.lifetimeMs else { return false }
                      if let sent = entry.sentAtMs, sent < entry.createdAtMs || sent > deadline { return false }
                      return true
                  }) else { throw BootstrapFailure.corrupt }
        }
    }

    /// Private lock, then shared lock. Both stores are fenced while copying.
    /// Publishing the session last also protects readers of the older format.
    @discardableResult
    static func transfer(from source: AtomicJSONStore, to target: AtomicJSONStore) throws -> Bool {
        guard source.layout.root.standardizedFileURL != target.layout.root.standardizedFileURL else {
            throw BootstrapFailure.corrupt
        }
        return try source.exclusively { local in
            try target.exclusively { shared in
                if try local.load(Bool.self, from: retired) == true {
                    try finish(local, shared)
                    return true
                }
                let original = try Archive(local)
                let inProgress = try shared.load(Bool.self, from: pending) != nil
                if original.installationID == nil && original.session == nil && original.state == nil {
                    guard !inProgress, try local.load(Bool.self, from: pending) == nil else {
                        throw StorageError.migrationRequired
                    }
                    return false
                }
                if !inProgress { try shared.save(true, to: pending) }
                try local.save(true, to: pending)
                try original.check()
                let destination = try Archive(shared)
                guard try shared.load(CommandLedger.self, from: CommandLedgerStore.legacyName) == nil,
                      try local.load(CommandLedger.self, from: CommandLedgerStore.legacyName) == nil,
                      destination.session == nil || destination.session == original.session,
                      destination.installationID == nil || destination.installationID == original.installationID,
                      destination.state == nil || destination.state == original.state else { throw BootstrapFailure.corrupt }

                for name in auxiliary { try copyDirectory(name, from: local, to: shared) }
                try shared.remove(WidgetReadReceipt.file)
                if let id = original.installationID { try shared.save(id, to: installation) }
                if let state = original.state { try shared.save(state, to: CommandLedgerStore.fileName) }
                if let session = original.session { try shared.save(session, to: SessionStore.fileName) }
                guard try Archive(shared) == original else { throw BootstrapFailure.corrupt }
                try shared.remove(ProjectionStore.fileName)
                try local.save(true, to: retired)
                try finish(local, shared)
                return true
            }
        }
    }

    private static func finish(_ local: AtomicJSONStore, _ shared: AtomicJSONStore) throws {
        // Keep the verified marker until private cleanup has fully succeeded.
        for name in [SessionStore.fileName, CommandLedgerStore.fileName, ProjectionStore.fileName,
                     installation, LoginAttempt.file] + auxiliary { try local.remove(name) }
        try local.remove(pending)
        try shared.remove(pending)
        try local.remove(retired)
    }

    private static func copyDirectory(_ name: String, from local: AtomicJSONStore, to shared: AtomicJSONStore) throws {
        let src = local.layout.directory(name)
        let children: [URL]
        do {
            children = try FileManager.default.contentsOfDirectory(at: src, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
        } catch CocoaError.fileReadNoSuchFile { return }
        try shared.layout.ensureDirectory(shared.layout.directory(name))
        for child in children {
            let type = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
            guard type.isSymbolicLink != true else { throw BootstrapFailure.corrupt }
            let path = name + "/" + child.lastPathComponent
            if type.isDirectory == true {
                try copyDirectory(path, from: local, to: shared)
            } else if type.isRegularFile == true {
                let data = try Data(contentsOf: child)
                let dest = shared.layout.url(path)
                do {
                    guard try Data(contentsOf: dest) == data else { throw BootstrapFailure.corrupt }
                } catch CocoaError.fileReadNoSuchFile {
                    try shared.writeProtected(data, to: dest)
                    guard try Data(contentsOf: dest) == data else { throw BootstrapFailure.corrupt }
                }
            }
        }
    }
}
