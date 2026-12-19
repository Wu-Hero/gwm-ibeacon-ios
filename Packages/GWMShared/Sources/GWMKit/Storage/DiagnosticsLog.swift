import Foundation
import GWMCore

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
    public var operationID: UUID?
    public internal(set) var interface: DiagnosticInterface?
    public internal(set) var status: StatusDiagnostics?
    public internal(set) var requestedAtMs: Int64?

    public init(
        ts: Int64,
        kind: String,
        source: String? = nil,
        http: Int? = nil,
        code: String? = nil,
        latencyMs: Int? = nil,
        outcome: String,
        changed: Bool? = nil,
        version: Int? = nil,
        operationID: UUID? = nil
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
        self.operationID = operationID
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

public struct DiagnosticsReport: Sendable, Equatable {
    public let generatedAtMs: Int64
    public let attempts: Int
    public let failures: Int
    public let rateLimited: Int
    public let averageLatencyMs: Int?
    public let p95LatencyMs: Int?
    public let eventCount: Int
    public let recent: [DiagnosticEvent]
    public internal(set) var latestStatus: DiagnosticEvent?
}

private extension DiagnosticEvent {
    mutating func attach(_ report: StatusReport) {
        interface = report.interface
        status = report.details
        code = report.code
        http = report.http
        changed = report.details.hasNewSample
    }

    // Apply the same allowlist to old files, new writes, previews and exports.
    func sanitized(includeID: Bool) -> DiagnosticEvent {
        if kind == "network" {
            let status = http.flatMap { (100...599).contains($0) ? $0 : nil }
            let duration = latencyMs.flatMap { (0...86_400_000).contains($0) ? $0 : nil }
            var event = DiagnosticEvent(ts: ts, kind: "network", http: status, latencyMs: duration,
                                        outcome: status.map { (200..<300).contains($0) ? "ok" : "httpError" } ?? "transportError")
            if interface == .getLastStatus { event.interface = .getLastStatus }
            return event
        }
        if let status, kind == "status_poll" || kind == "readReturned" || kind == "readFailed" {
            let poll = kind == "status_poll"
            let trigger = source.flatMap { StatusTrigger(rawValue: $0)?.rawValue }
            let origin = source.flatMap { CommandLedgerEntry.Source(rawValue: $0)?.rawValue }
            let phase = WidgetProjection.Phase(rawValue: outcome)?.rawValue ?? "unknown"
            var event = DiagnosticEvent(
                ts: ts, kind: kind, source: poll ? trigger : origin,
                http: http.flatMap { (100...599).contains($0) ? $0 : nil }, code: StatusReport.validCode(code),
                outcome: poll ? status.outcome.rawValue : phase, changed: status.hasNewSample,
                operationID: !poll && includeID ? operationID : nil
            )
            event.interface = interface
            if let requestedAtMs, requestedAtMs > 0, requestedAtMs <= ts,
               ts - requestedAtMs <= 60_000 { event.requestedAtMs = requestedAtMs }
            let fields = status.present.map { present in StatusDiagnostics.Field.allCases.filter { present.contains($0) } }
            event.status = .init(outcome: status.outcome, platform: status.platform, age: status.age, present: fields)
            return event
        }
        if kind == "loginSign" {
            let status = http.flatMap { $0 == 200 ? $0 : nil }
            let skew = latencyMs.flatMap { (0...86_400).contains($0) ? $0 : nil }
            let digits = code.flatMap { value -> String? in
                (1...6).contains(value.count) && value.utf8.allSatisfy { (48...57).contains($0) }
                    ? value : nil
            }
            let attempts = version.flatMap { (0...64).contains($0) ? $0 : nil }
            let allowed = ["signGlitch", "signExhausted", "ok"]
            return DiagnosticEvent(
                ts: ts, kind: "loginSign", http: status, code: digits, latencyMs: skew,
                outcome: allowed.contains(outcome) ? outcome : "unknown", version: attempts
            )
        }
        if kind == "loginFormat" {
            let status = http.flatMap { $0 == 200 ? $0 : nil }
            let digits = code.flatMap { value -> String? in
                (1...6).contains(value.count) && value.utf8.allSatisfy { (48...57).contains($0) }
                    ? value : nil
            }
            let key = version.flatMap { (0...16).contains($0) ? $0 : nil }
            let allowed = ["ok", "nonEnvelope", "decryptFailed", "missingUserId", "missingSsoToken"]
            return DiagnosticEvent(
                ts: ts, kind: "loginFormat", http: status, code: digits,
                outcome: allowed.contains(outcome) ? outcome : "unknown", version: key
            )
        }
        if kind == "signKeys" {
            let digest = source.flatMap { value -> String? in
                value.count == 8
                    && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                    ? value : nil
            }
            let allowed = ["secret32", "secret36", "password"]
            return DiagnosticEvent(
                ts: ts, kind: "signKeys", source: digest,
                outcome: allowed.contains(outcome) ? outcome : "unknown"
            )
        }
        if kind == "beacon" {
            let sources = ["enter", "exit", "initial", "foreground", "reconcile"]
            let outcomes: Set<String> = [
                "processStart", "sessionCreated", "sessionInvalidated", "sessionFailed",
                "conditionAdded", "conditionPresent", "conditionRemoved", "conditionUnsupported",
                "persistenceUnavailable", "servicesSessionRequired", "insufficientlyInUse",
                "authorizationDenied", "alwaysAuthorizationDenied", "authorizationRestricted",
                "authorizationDeniedGlobally", "authorizationRequestInProgress", "adopted",
                "streamAdopted", "boundary", "duplicate", "stale", "conflict", "invalidDate", "unknownState",
                "clockRollback", "flap", "wake", "accepted", "rejected", "unknown", "busy", "cancelled",
                "noSession", "identityChanged", "protectedData", "accessProbeOK", "accessProbeDenied",
                "unlockBrake", "lockPending", "unlockPending",
                "lockDeferredRead", "lockDeferredResolved", "lockDeferredDropped",
                "pendingReplayed", "pendingExpired", "pendingDropped", "pendingBusy",
                "confirmRead", "confirmReadFailed", "confirmSkipped",
                "budgetUnavailable", "deadline", "osExpired", "permission", "disabled", "corrupted",
                "monitorFailed"
            ]
            return DiagnosticEvent(
                ts: ts, kind: "beacon",
                source: source.flatMap { sources.contains($0) ? $0 : nil },
                outcome: outcomes.contains(outcome) ? outcome : "unknown"
            )
        }
        if kind == "checkin" {
            let allowed = ["signed", "already", "failed", "skipped"]
            return DiagnosticEvent(ts: ts, kind: "checkin", outcome: allowed.contains(outcome) ? outcome : "unknown")
        }
        let label = CommandEvent(rawValue: kind)?.rawValue ?? (["read", "status_poll"].contains(kind) ? kind : "other")
        let origin = source.flatMap { CommandLedgerEntry.Source(rawValue: $0)?.rawValue }
        let result = WidgetProjection.Phase(rawValue: outcome)?.rawValue ?? (outcome == "ok" ? "ok" : "unknown")
        return DiagnosticEvent(ts: ts, kind: label, source: origin, outcome: result,
                               operationID: includeID && CommandEvent(rawValue: kind) != nil ? operationID : nil)
    }
}

/// Daily JSONL shared by the app and widget. All file operations use the
/// diagnostics lock, independently of the session and dispatch transaction.
public struct DiagnosticsLog: Sendable {
    public let directory: URL
    private let now: @Sendable () -> Date
    private var lockURL: URL { directory.appendingPathComponent(".diagnostics.lock") }
    private static let capacity = 20 * 1024 * 1024
    private static let day: TimeInterval = 86_400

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
        let instant = now()
        // Legacy events may carry relative counters. Structured reads, commands and
        // HTTP events always use wall-clock milliseconds.
        let dated = event.kind == "network" || event.status != nil || CommandEvent(rawValue: event.kind) != nil
        if dated, !(instant.addingTimeInterval(-Self.day).gwmMilliseconds...instant.gwmMilliseconds).contains(event.ts) {
            return
        }
        let date = dated ? Date(timeIntervalSince1970: Double(event.ts) / 1_000) : instant
        var line = try JSONEncoder().encode(event.sanitized(includeID: true))
        line.append(0x0A)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try withFileLock(lockURL) {
            // Sweep the partial UTC day periodically. On every write enforce the
            // byte limit and remove whole expired days using file metadata only.
            let last = try lockURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            let elapsed = instant.timeIntervalSince(last ?? .distantPast)
            let sweep = elapsed < 0 || elapsed >= 900
            try pruneLocked(instant, age: Self.day, capacity: Self.capacity - line.count, sweep: sweep)
            if sweep { try? FileManager.default.setAttributes([.modificationDate: instant], ofItemAtPath: lockURL.path) }
            let url = fileURL(for: date)
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forUpdating: url)
                defer { try? handle.close() }
                try repairTail(handle)
                try handle.write(contentsOf: line)
            } else {
                try replace(line, at: url)
            }
        }
    }

    /// Discard only bytes after the last newline if a writer died mid-record.
    private func repairTail(_ handle: FileHandle) throws {
        var end = try handle.seekToEnd()
        guard end > 0 else { return }
        try handle.seek(toOffset: end - 1)
        if try handle.read(upToCount: 1)?.first == 0x0A { return }
        while end > 0 {
            let length = min(end, 4096)
            end -= length
            try handle.seek(toOffset: end)
            let bytes = try handle.read(upToCount: Int(length)) ?? Data()
            if let last = bytes.lastIndex(of: 0x0A) {
                end += UInt64(last + 1)
                break
            }
        }
        try handle.truncate(atOffset: end)
        try handle.seek(toOffset: end)
    }

    private func replace(_ data: Data, at url: URL) throws {
        if data.isEmpty { try FileManager.default.removeItem(at: url); return }
        try AtomicJSONStore(layout: StorageLayout(root: directory)).writeProtected(data, to: url)
    }

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ).filter { $0.pathExtension == "jsonl" && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    public func prune(maxAge: TimeInterval = 24 * 3600, maxBytes: Int = 20 * 1024 * 1024) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try withFileLock(lockURL) {
            try pruneLocked(now(), age: min(Self.day, max(0, maxAge)), capacity: min(Self.capacity, max(0, maxBytes)), sweep: true)
        }
    }

    private func pruneLocked(_ instant: Date, age: TimeInterval, capacity: Int, sweep: Bool) throws {
        let cutoff = instant.addingTimeInterval(-age)
        let boundary = fileURL(for: cutoff).lastPathComponent
        var budget = capacity
        for url in try files() {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values.fileSize ?? 0
            if budget == 0 || url.lastPathComponent < boundary {
                try FileManager.default.removeItem(at: url)
                continue
            }
            // A restore or clock correction can leave old file metadata on fresh events.
            let partialDay = sweep && (url.lastPathComponent == boundary || (values.contentModificationDate ?? instant) < cutoff)
            if size <= budget && !partialDay { budget -= size; continue }
            // Free a little headroom when full to amortize compaction during polling.
            let keep = size > budget && capacity > 1024 * 1024 ? max(0, budget - 512 * 1024) : budget
            let data = try Self.tail(of: url, limit: keep)
            var trimmed = Data()
            let decoder = JSONDecoder()
            Self.forEachLine(in: data) { line in
                if partialDay {
                    guard let event = try? decoder.decode(DiagnosticEvent.self, from: line),
                          event.ts >= cutoff.gwmMilliseconds else { return }
                }
                trimmed.append(line)
                trimmed.append(0x0A)
            }
            if trimmed.count != size { try replace(trimmed, at: url) }
            budget -= trimmed.count
        }
    }

    private static func tail(of url: URL, limit: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let start = size > UInt64(limit) ? size - UInt64(limit) : 0
        try handle.seek(toOffset: start == 0 ? 0 : start - 1)
        let data = try handle.readToEnd() ?? Data()
        guard start > 0 else { return data }
        guard let first = data.firstIndex(of: 0x0A) else { return Data() }
        return Data(data.dropFirst(first + 1))
    }

    /// A corrupt file full of separators must not allocate an array of tiny slices.
    private static func forEachLine(in data: Data, _ visit: (Data) throws -> Void) rethrows {
        var start = data.startIndex
        while let end = data[start...].firstIndex(of: 0x0A) {
            if (1...1024).contains(end - start) { try visit(data[start..<end]) }
            start = end + 1
        }
    }

    private func forEachEvent(at instant: Date, _ visit: (DiagnosticEvent) throws -> Void) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        // Snapshot the bounded files under lock. Decode, sort and export after release.
        let snapshots = try withFileLock(lockURL) {
            var budget = Self.capacity
            var snapshots: [Data] = []
            for file in try files() where budget > 0 {
                let data = try Self.tail(of: file, limit: budget)
                budget -= data.count
                snapshots.append(data)
            }
            return snapshots
        }
        let window = instant.addingTimeInterval(-Self.day).gwmMilliseconds...instant.gwmMilliseconds
        let decoder = JSONDecoder()
        for snapshot in snapshots.reversed() {
            try Self.forEachLine(in: snapshot) { line in
                guard let event = try? decoder.decode(DiagnosticEvent.self, from: line), window.contains(event.ts) else { return }
                try Task.checkCancellation()
                try visit(event.sanitized(includeID: false))
            }
        }
    }

    func report() throws -> DiagnosticsReport {
        let instant = now()
        let cutoff = instant.addingTimeInterval(-3600).gwmMilliseconds
        var count = 0, attempts = 0, failures = 0, limited = 0
        var latencies: [Int] = []
        var recent: [DiagnosticEvent] = []
        var latestStatus: DiagnosticEvent?
        try forEachEvent(at: instant) { event in
            count += 1
            if event.status != nil, event.ts >= (latestStatus?.ts ?? .min) { latestStatus = event }
            recent.append(event)
            if recent.count == 200 {
                recent.sort { $0.ts < $1.ts }
                recent.removeFirst(100)
            }
            guard event.kind == "network", event.ts >= cutoff else { return }
            attempts += 1
            if event.outcome != "ok" { failures += 1 }
            if event.http == 429 { limited += 1 }
            if let time = event.latencyMs { latencies.append(time) }
        }
        latencies.sort()
        recent.sort { $0.ts < $1.ts }
        return DiagnosticsReport(
            generatedAtMs: instant.gwmMilliseconds, attempts: attempts, failures: failures, rateLimited: limited,
            averageLatencyMs: latencies.isEmpty ? nil : latencies.reduce(0, +) / latencies.count,
            p95LatencyMs: latencies.isEmpty ? nil : latencies[(latencies.count * 95 - 1) / 100],
            eventCount: count, recent: Array(recent.suffix(100).reversed()), latestStatus: latestStatus
        )
    }

    func export() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var result = Data()
        try forEachEvent(at: now()) { event in
            var line = try encoder.encode(event)
            line.append(0x0A)
            if result.count + line.count <= Self.capacity { result.append(line) }
        }
        return result
    }

    /// Track the current day's command counts by inode and complete-line offset.
    /// A regular status poll normally reads just its single new network line.
    actor Counter {
        private var file: URL?
        private var inode: UInt64?
        private var offset: UInt64 = 0
        private var counts: [String: Int] = [:]

        func count(in log: DiagnosticsLog, for ids: Set<String>, on date: Date) -> Int {
            guard !ids.isEmpty, FileManager.default.fileExists(atPath: log.directory.path) else { return 0 }
            let url = log.fileURL(for: date)
            do {
                let chunk = try withFileLock(log.lockURL) {
                    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                    let number = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
                    let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                    if url != file || inode != number || size < offset {
                        file = url
                        inode = number
                        offset = 0
                        counts.removeAll()
                    }
                    guard size > offset else { return Data() }
                    let limit = min(size - offset, UInt64(DiagnosticsLog.capacity))
                    let data = try DiagnosticsLog.tail(of: url, limit: Int(limit))
                    offset = size - UInt64(data.count) + UInt64((data.lastIndex(of: 0x0A) ?? -1) + 1)
                    return data
                }
                let decoder = JSONDecoder()
                DiagnosticsLog.forEachLine(in: chunk) { line in
                    if let event = try? decoder.decode(DiagnosticEvent.self, from: line), let id = event.operationID {
                        counts[id.uuidString, default: 0] += 1
                    }
                }
                return ids.reduce(0) { $0 + (counts[$1] ?? 0) }
            } catch { return 0 }
        }
    }
}

enum CommandEvent: String {
    case admitted, dispatch, receipt, receiptUnavailable, cancelWriteFailed
    case readStarted, readFailed, readReturned, finished
}

extension CommandLedgerStore {
    /// Restrict diagnostic values to a UUID and closed enums. Never copy payloads,
    /// vehicle identity, credentials, transport errors or server descriptions.
    func log(_ entry: CommandLedgerEntry, event: CommandEvent, nowMs: Int64, status: StatusReport? = nil,
             requestedAtMs: Int64? = nil) {
        guard let id = UUID(uuidString: entry.id), let source = entry.source else { return }
        log(id: id, source: source, event: event, phase: entry.phase, nowMs: nowMs,
            status: status, requestedAtMs: requestedAtMs)
    }

    func log(_ report: StatusReport, trigger: StatusTrigger, nowMs: Int64, requestedAtMs: Int64? = nil) {
        let log = DiagnosticsLog(layout: db.layout, now: { Date(timeIntervalSince1970: Double(nowMs) / 1000) })
        var event = DiagnosticEvent(ts: nowMs, kind: "status_poll", source: trigger.rawValue,
                                    outcome: report.details.outcome.rawValue)
        event.attach(report)
        event.requestedAtMs = requestedAtMs
        try? log.append(event)
    }

    func log(_ operation: VehicleOperation, event: CommandEvent, phase: WidgetProjection.Phase, nowMs: Int64) {
        log(id: operation.id, source: operation.source, event: event, phase: phase, nowMs: nowMs)
    }

    private func log(
        id: UUID, source: CommandLedgerEntry.Source, event: CommandEvent,
        phase: WidgetProjection.Phase, nowMs: Int64, status: StatusReport? = nil, requestedAtMs: Int64? = nil
    ) {
        let log = DiagnosticsLog(layout: db.layout, now: { Date(timeIntervalSince1970: Double(nowMs) / 1000) })
        var record = DiagnosticEvent(ts: nowMs, kind: event.rawValue, source: source.rawValue,
                                     outcome: phase.rawValue, operationID: id)
        if let status {
            record.attach(status)
            record.requestedAtMs = requestedAtMs
        }
        try? log.append(record)
    }
}
