import Darwin
import Foundation

public enum StorageError: Error, Sendable, Equatable {
    case cannotCreateDirectory
    case missingContainer
    case noCommonGroup
    case protectedData
    case migrationRequired
    case corruptedFile(String)
}

/// Resolves the App Group container. Tests pass an explicit temporary root.
public struct StorageLayout: Sendable {
    public let root: URL
    enum Location: Sendable { case shared, standalone, noCommonGroup }
    let location: Location
    let packageDate: Date?
    public var isStandalone: Bool { location != .shared }

    public init(root: URL, isStandalone: Bool = false) {
        self.init(root: root, location: isStandalone ? .standalone : .shared)
    }

    init(root: URL, location: Location, packageDate: Date? = nil) {
        self.root = root
        self.location = location
        self.packageDate = packageDate
    }

    public static func appGroup(_ identifier: String = "group.com.gwm.ibeacon") throws -> StorageLayout {
        try SharedContainer.resolve(configured: identifier, main: .main)
    }

    public func url(_ name: String) -> URL {
        root.appendingPathComponent(name, isDirectory: false)
    }

    public func directory(_ name: String) -> URL {
        root.appendingPathComponent(name, isDirectory: true)
    }

    public func ensureDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw StorageError.cannotCreateDirectory }
            return
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch let error as CocoaError where [.fileReadNoPermission, .fileWriteNoPermission].contains(error.code) {
            throw StorageError.protectedData
        } catch {
            throw StorageError.cannotCreateDirectory
        }
    }
}

/// Atomic JSON file writer. Each file carries its own schemaVersion in the
/// payload; callers own migration.
public struct AtomicJSONStore: Sendable {
    public let layout: StorageLayout
    private let beforeWrite: (@Sendable (String) throws -> Void)?

    public init(layout: StorageLayout) {
        self.layout = layout
        self.beforeWrite = nil
    }

    init(layout: StorageLayout, beforeWrite: @escaping @Sendable (String) throws -> Void) {
        self.layout = layout
        self.beforeWrite = beforeWrite
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        JSONDecoder()
    }

    public func load<T: Decodable>(_ type: T.Type, from name: String) throws -> T? {
        let url = layout.url(name)
        // fileExists can return false when protected files are unreadable.
        do {
            let data = try Data(contentsOf: url)
            guard !data.isEmpty else { throw StorageError.corruptedFile(name) }
            return try Self.decoder().decode(T.self, from: data)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch CocoaError.fileReadNoPermission {
            throw StorageError.protectedData
        } catch {
            throw StorageError.corruptedFile(name)
        }
    }

    public func save<T: Encodable>(_ value: T, to name: String) throws {
        let url = layout.url(name)
        try layout.ensureDirectory(layout.root)
        let data = try Self.encoder().encode(value)
        try beforeWrite?(name)
        try writeProtected(data, to: url)
    }

    func writeProtected(_ data: Data, to url: URL) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(resourceValues)
    }

    public func remove(_ name: String) throws {
        let url = layout.url(name)
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }
}

extension AtomicJSONStore {
    /// The closure uses only unlocked primitives. Never call a public store or await here.
    func transaction<T>(_ body: (AtomicJSONStore) throws -> T) throws -> T {
        try exclusively { files in
            guard try files.load(Bool.self, from: StorageSelection.pending) == nil else {
                throw StorageError.migrationRequired
            }
            return try body(files)
        }
    }

    /// Only the startup migration can enter a store with a pending handover.
    func exclusively<T>(_ body: (AtomicJSONStore) throws -> T) throws -> T {
        try layout.ensureDirectory(layout.root)
        return try withFileLock(layout.url(".store.lock")) { try body(self) }
    }
}

extension Date {
    var gwmMilliseconds: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
}

/// Cross-process advisory file lock backed by `flock`.
public final class FileLock: @unchecked Sendable {
    private var descriptor: Int32

    public init(url: URL, nonBlocking: Bool = false) throws {
        descriptor = Darwin.open(url.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var status: Int32
        repeat {
            status = flock(descriptor, LOCK_EX | (nonBlocking ? LOCK_NB : 0))
        } while status != 0 && errno == EINTR
        guard status == 0 else {
            let code = errno
            Darwin.close(descriptor)
            descriptor = -1
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    deinit {
        if descriptor >= 0 {
            flock(descriptor, LOCK_UN)
            Darwin.close(descriptor)
        }
    }
}

public func withFileLock<T>(_ url: URL, _ body: () throws -> T) throws -> T {
    let lock = try FileLock(url: url)
    return try withExtendedLifetime(lock) { try body() }
}

/// A successful provider read acknowledges the two timestamps captured at boot.
/// Replacing the package or installation file invalidates a previous read. No
/// bundle/group, device, account or vehicle identifier is written to this file.
struct WidgetReadReceipt: Codable, Equatable, Sendable {
    static let file = ".widget-read.json"
    let packageDate: Date?
    let installedAt: Date

    init(_ files: AtomicJSONStore) throws {
        let url = files.layout.url(StorageSelection.installation)
        let attributes = try url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
        guard attributes.isRegularFile == true, let date = attributes.contentModificationDate else {
            throw StorageError.migrationRequired
        }
        installedAt = date
        packageDate = files.layout.packageDate
    }

    func isRecorded(in files: AtomicJSONStore) throws -> Bool {
        do {
            return try files.load(Self.self, from: Self.file) == self
        } catch StorageError.corruptedFile {
            return false
        }
    }
}
