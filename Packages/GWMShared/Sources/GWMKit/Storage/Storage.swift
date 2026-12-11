import Darwin
import Foundation

public enum StorageError: Error, Sendable, Equatable {
    case cannotCreateDirectory
    case missingContainer
    case corruptedFile(String)
}

/// Resolves the App Group container. Tests pass an explicit temporary root.
public struct StorageLayout: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public static func appGroup(_ identifier: String = "group.com.gwm.ibeacon") throws -> StorageLayout {
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) else {
            throw StorageError.missingContainer
        }
        return StorageLayout(root: url)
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
        } catch {
            throw StorageError.cannotCreateDirectory
        }
    }
}

/// Atomic JSON file writer. Each file carries its own schemaVersion in the
/// payload; callers own migration.
public struct AtomicJSONStore: Sendable {
    public let layout: StorageLayout

    public init(layout: StorageLayout) {
        self.layout = layout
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
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            guard !data.isEmpty else { return nil }
            return try Self.decoder().decode(T.self, from: data)
        } catch {
            throw StorageError.corruptedFile(name)
        }
    }

    public func save<T: Encodable>(_ value: T, to name: String) throws {
        let url = layout.url(name)
        try layout.ensureDirectory(layout.root)
        let data = try Self.encoder().encode(value)
        try data.write(to: url, options: [.atomic])
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(resourceValues)
    }

    public func remove(_ name: String) throws {
        let url = layout.url(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }
}

/// Cross-process advisory file lock backed by `flock`.
public final class FileLock: @unchecked Sendable {
    private var descriptor: Int32

    public init(url: URL, nonBlocking: Bool = false) throws {
        descriptor = Darwin.open(url.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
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
