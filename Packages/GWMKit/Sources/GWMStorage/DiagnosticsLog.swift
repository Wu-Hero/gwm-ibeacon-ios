import Foundation

public struct DiagnosticEvent: Codable, Sendable, Equatable {
    public var ts: Int64
    public var kind: String
    public var source: String?
    public var http: Int?
    public var code: String?
    public var latencyMs: Int?
    public var outcome: String
    public var changed: Bool?
    public var version: Int?

    public init(
        ts: Int64,
        kind: String,
        source: String? = nil,
        http: Int? = nil,
        code: String? = nil,
        latencyMs: Int? = nil,
        outcome: String,
        changed: Bool? = nil,
        version: Int? = nil
    ) {
        self.ts = ts
        self.kind = kind
        self.source = source
        self.http = http
        self.code = code
        self.latencyMs = latencyMs
        self.outcome = outcome
        self.changed = changed
        self.version = version
    }
}

public enum DiagnosticsRedaction {
    public static func vin(_ vin: String?) -> String? {
        guard let vin, !vin.isEmpty else { return nil }
        let suffix = vin.suffix(6)
        return "******" + suffix
    }

    public static func phone(_ phone: String?) -> String? {
        guard let phone, phone.count >= 7 else { return nil }
        return phone.prefix(3) + "****" + phone.suffix(2)
    }
}

/// JSONL diagnostics shared by app and widget. Retention is one day; a daily
/// size cap prevents 1-second polling from growing without bound.
public struct DiagnosticsLog: Sendable {
    public let directory: URL
    private let now: @Sendable () -> Date

    public init(layout: StorageLayout, now: @escaping @Sendable () -> Date = { .now }) {
        self.directory = layout.directory("diagnostics")
        self.now = now
    }

    public func fileURL(for date: Date) -> URL {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let name = String(format: "%04d-%02d-%02d.jsonl", parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1)
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    public func append(_ event: DiagnosticEvent) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = fileURL(for: now())
        let line = try JSONEncoder().encode(event)
        var data = line
        data.append(0x0A)
        if FileManager.default.fileExists(atPath: url.path) {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            try data.write(to: url, options: [.atomic])
        }
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }

    public func prune(maxAge: TimeInterval = 24 * 3600, maxBytes: Int = 20 * 1024 * 1024) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let files = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ).filter { $0.pathExtension == "jsonl" }

        let cutoff = now().addingTimeInterval(-maxAge)
        var remaining: [(url: URL, modified: Date, size: Int)] = []
        for url in files {
            let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let modified = values.contentModificationDate ?? .distantPast
            let size = values.fileSize ?? 0
            if modified < cutoff {
                try? FileManager.default.removeItem(at: url)
            } else {
                remaining.append((url, modified, size))
            }
        }

        var total = remaining.reduce(0) { $0 + $1.size }
        for file in remaining.sorted(by: { $0.modified < $1.modified }) where total > maxBytes {
            try? FileManager.default.removeItem(at: file.url)
            total -= file.size
        }
    }
}
