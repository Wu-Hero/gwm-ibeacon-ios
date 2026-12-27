import Foundation

// MARK: - Fixed time anchor (D4: phone receipt time + same-boot uptime, never 1970)

public struct BoardTimeAnchor: Equatable, Sendable {
    public let bootId: String?
    public let boardUptimeMs: Int64
    public let phoneReceivedAtMs: Int64

    public init(bootId: String?, boardUptimeMs: Int64, phoneReceivedAtMs: Int64) {
        self.bootId = bootId
        self.boardUptimeMs = boardUptimeMs
        self.phoneReceivedAtMs = phoneReceivedAtMs
    }

    public var bootEpochMs: Double {
        Double(phoneReceivedAtMs) - Double(boardUptimeMs)
    }
}

public struct BoardTimeTracker: Equatable, Sendable {
    /// Fixed for one bootId: keeping the first anchor avoids drifting boot wall time on refresh.
    public private(set) var anchor: BoardTimeAnchor?
    public static let maxAnchorAgeMs: Int64 = 30 * 60 * 1000

    public init(anchor: BoardTimeAnchor? = nil) {
        self.anchor = anchor
    }

    public mutating func record(status: BoardStatus, receivedAtMs: Int64) {
        guard status.uptimeMs >= 0 else { return }
        if let current = anchor, current.bootId == status.bootId {
            // Uptime jumped backwards far beyond scheduling jitter -> timer wrap/reset or reboot without bootId change.
            if status.uptimeMs + 60_000 < current.boardUptimeMs {
                anchor = BoardTimeAnchor(bootId: status.bootId, boardUptimeMs: status.uptimeMs, phoneReceivedAtMs: receivedAtMs)
            }
            return
        }
        anchor = BoardTimeAnchor(bootId: status.bootId, boardUptimeMs: status.uptimeMs, phoneReceivedAtMs: receivedAtMs)
    }

    public mutating func reset() {
        anchor = nil
    }

    private static func anchorUsable(_ anchor: BoardTimeAnchor?, nowMs: Int64, pageBootId: String?) -> BoardTimeAnchor? {
        guard let anchor, anchor.boardUptimeMs >= 0, anchor.phoneReceivedAtMs > 1_577_836_800_000 else { return nil }
        let age = nowMs - anchor.phoneReceivedAtMs
        guard age >= -5_000, age <= maxAnchorAgeMs else { return nil }
        if let expected = anchor.bootId, let actual = pageBootId, expected != actual { return nil }
        if anchor.bootId != nil, pageBootId == nil { return nil }
        return anchor
    }

    public static func relativeText(atMs: Int64) -> String {
        "T+\(String(format: "%.1f", Double(max(0, atMs)) / 1000.0))s"
    }

    public static func timeText(atMs: Int64, anchor: BoardTimeAnchor?, nowMs: Int64, pageBootId: String? = nil) -> String {
        guard atMs >= 0 else { return relativeText(atMs: 0) }
        if let usable = anchorUsable(anchor, nowMs: nowMs, pageBootId: pageBootId),
           abs(Double(atMs) - Double(usable.boardUptimeMs)) <= 86_400_000 {
            let unixMs = Double(usable.phoneReceivedAtMs) + (Double(atMs) - Double(usable.boardUptimeMs))
            // Hard floor at 2020-01-01 and ceiling near phone now: 1970 / wrap values are never rendered as clock dates.
            if unixMs >= 1_577_836_800_000, unixMs <= Double(nowMs) + 60_000 {
                let date = Date(timeIntervalSince1970: unixMs / 1000.0)
                return date.formatted(date: .omitted, time: .standard)
            }
        }
        return relativeText(atMs: atMs)
    }

    public func bootSummary(nowMs: Int64) -> String? {
        guard let usable = Self.anchorUsable(anchor, nowMs: nowMs, pageBootId: anchor?.bootId) else {
            return nil
        }
        let elapsed = max(0, nowMs - usable.phoneReceivedAtMs)
        let estimatedUptime = max(0, usable.boardUptimeMs) + elapsed
        let epoch = usable.bootEpochMs
        if epoch >= 1_577_836_800_000 {
            let bootDate = Date(timeIntervalSince1970: epoch / 1000.0).formatted(date: .abbreviated, time: .shortened)
            return "已运行 \(BoardStatus.runtimeText(uptimeMs: estimatedUptime)) · 约于 \(bootDate) 启动"
        }
        return "已运行约 \(BoardStatus.runtimeText(uptimeMs: estimatedUptime))"
    }
}

// MARK: - 200-entry RAM ring backward pagination (D5)

public struct BoardLogPager: Equatable, Sendable {
    public var items: [BoardLogItem] // ascending by seq, deduplicated
    public var oldestSeq: UInt64?
    public var snapshotSeq: UInt64?
    public var bootId: String?
    public var hasMore: Bool
    public var gap: Bool
    public var isLegacy: Bool
    public var lastError: String?
    public var bootChangedNotice: Bool

    public init() {
        items = []
        oldestSeq = nil
        snapshotSeq = nil
        bootId = nil
        hasMore = false
        gap = false
        isLegacy = false
        lastError = nil
        bootChangedNotice = false
    }

    public var nextBeforeSeq: UInt64? {
        // Next page beforeSeq = minimum seq of the current window (exclusive).
        items.map(\.seq).min()
    }

    public var summaryText: String {
        if isLegacy {
            return "旧固件仅提供最近 50 条记录，已加载 \(items.count) 条。"
        }
        var text = "已加载 \(items.count) 条"
        text += hasMore ? " · 还有更早记录" : " · 已到最早记录"
        if gap { text += " · 记录不完整" }
        if bootChangedNotice { text += " · 设备已重启，请刷新记录" }
        return text
    }

    public mutating func reset() {
        self = BoardLogPager()
    }

    public mutating func applyFirst(_ page: BoardLogPage) {
        reset()
        apply(page, replacing: true)
    }

    public mutating func applyLegacy(_ page: BoardLogPage) {
        reset()
        apply(BoardLogPage(items: page.items, nextSeq: page.nextSeq, isLegacy: true), replacing: true)
        isLegacy = true
        hasMore = false
    }

    public mutating func applyOlder(_ page: BoardLogPage) {
        apply(page, replacing: false)
    }

    private mutating func apply(_ page: BoardLogPage, replacing: Bool) {
        lastError = nil
        if !replacing {
            if let currentBoot = bootId {
                guard let pageBoot = page.bootId, pageBoot == currentBoot else {
                    bootChangedNotice = true
                    gap = true
                    hasMore = false
                    return
                }
            }
            if page.isLegacy {
                isLegacy = true
                hasMore = false
                return
            }
        }

        var merged = replacing ? [BoardLogItem]() : items
        var bySeq: [UInt64: BoardLogItem] = [:]
        for item in merged { bySeq[item.seq] = item }
        for item in page.items { bySeq[item.seq] = item }
        merged = bySeq.values.sorted { $0.seq < $1.seq }

        var hasHole = false
        if merged.count > 1 {
            for index in 1..<merged.count where merged[index].seq > merged[index - 1].seq + 1 {
                hasHole = true
                break
            }
        }

        items = merged
        oldestSeq = items.first?.seq ?? page.oldestSeq
        if replacing {
            snapshotSeq = page.snapshotSeq
            bootId = page.bootId
        } else if snapshotSeq == nil {
            snapshotSeq = page.snapshotSeq
        }
        gap = gap || page.gap || hasHole
        isLegacy = isLegacy || page.isLegacy
        hasMore = !isLegacy && page.hasMore && !page.items.isEmpty
    }
}

// MARK: - RSSI curve state (D2: prox.trace perMs=1000/0, healthy only after first valid sample)

public enum BoardRssiCurveState: String, Equatable, Sendable {
    case idle
    case waiting
    case live
    case stopped
}

public struct BoardRssiCurveStatus: Equatable, Sendable {
    public let isHealthy: Bool
    public let label: String
    public let isSimulated: Bool
}

public enum BoardRssiCurveEvaluator {
    public static let stallThresholdMs: Int64 = 3_500

    public static func evaluate(
        state: BoardRssiCurveState, lastSampleAtPhoneMs: Int64?, nowMs: Int64,
        samples: [BoardRssiSample]
    ) -> BoardRssiCurveStatus {
        let simulated = samples.contains(where: \.simulated) || samples.last?.simulated == true
        switch state {
        case .idle:
            return BoardRssiCurveStatus(isHealthy: false, label: "尚未开始采集", isSimulated: false)
        case .stopped:
            return BoardRssiCurveStatus(isHealthy: false, label: "已停止采集", isSimulated: simulated)
        case .waiting:
            return BoardRssiCurveStatus(isHealthy: false, label: "等待首次信号…", isSimulated: false)
        case .live:
            guard let lastAt = lastSampleAtPhoneMs, nowMs - lastAt <= stallThresholdMs, nowMs >= lastAt else {
                return BoardRssiCurveStatus(isHealthy: false, label: "未收到新信号，请检查连接或重新开始采集", isSimulated: simulated)
            }
            return BoardRssiCurveStatus(isHealthy: true, label: simulated ? "采集中（含模拟信号）" : "正在采集", isSimulated: simulated)
        }
    }
}

// MARK: - Diagnostic package whitelist export (D6)

public struct BoardDiagnosticExportInput: Sendable {
    public var appVersion: String
    public var status: BoardStatus?
    public var devices: [BoardBoundDevice]
    public var samples: [BoardRssiSample]
    public var curveHealthy: Bool
    public var logs: [BoardLogItem]
    public var capturedAtMs: Int64?
    public var statusReadAtMs: Int64?
    public var pagerHasMore: Bool
    public var pagerGap: Bool
    public var pagerBootId: String?
    public var pagerOldestSeq: UInt64?
    public var pagerSnapshotSeq: UInt64?
    public var devicesLoaded: Bool

    public init(
        appVersion: String, status: BoardStatus?, devices: [BoardBoundDevice],
        samples: [BoardRssiSample], curveHealthy: Bool, logs: [BoardLogItem],
        capturedAtMs: Int64? = nil, statusReadAtMs: Int64? = nil,
        pagerHasMore: Bool = true, pagerGap: Bool = false, pagerBootId: String? = nil,
        pagerOldestSeq: UInt64? = nil, pagerSnapshotSeq: UInt64? = nil,
        devicesLoaded: Bool = false
    ) {
        self.appVersion = appVersion
        self.status = status
        self.devices = devices
        self.samples = samples
        self.curveHealthy = curveHealthy
        self.logs = logs
        self.capturedAtMs = capturedAtMs
        self.statusReadAtMs = statusReadAtMs
        self.pagerHasMore = pagerHasMore
        self.pagerGap = pagerGap
        self.pagerBootId = pagerBootId
        self.pagerOldestSeq = pagerOldestSeq
        self.pagerSnapshotSeq = pagerSnapshotSeq
        self.devicesLoaded = devicesLoaded
    }
}

public enum BoardDiagnosticExport {
    private static let allowedKinds: Set<String> = [
        "ble", "prox", "cloud", "history", "mgmt", "cfg", "ota", "flow", "sys", "log", "device", "button", "prov", "modem", "net",
    ]
    private static let allowedResults: Set<String> = [
        "ready", "inside", "outside", "enter", "exit", "lockSent", "unlockSent", "lockFailed", "unlockFailed",
        "accepted", "rejected", "busy", "unknown", "quotaExceeded", "committed", "cleared", "pairOpen", "pairStop",
        "bootWindow", "fieldSet", "saved", "restored", "begin", "abort", "confirmed", "pairEnd", "released",
        "approach", "departure", "intent", "attempt", "wait", "submitted", "backoff", "finished", "suppressed",
        "rolledBack", "pending", "failed", "connected", "disconnected", "bonded", "unbinded", "blocked", "kick",
        "notSent", "cancelled", "pairAdd", "forget", "ok", "error",
        "authInitFail", "authTimeout", "bondDeleteFail", "clockCheck", "clockJump", "clockSynced", "clockWait",
        "authReady", "accessFail", "securityFail",
        "renewed", "renewFail", "aborted", "tripped", "authRecover",
    ]

    private static func medianRssi(_ samples: [BoardRssiSample]) -> Int? {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.map(\.med).sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 { return sorted[mid] }
        return (sorted[mid - 1] + sorted[mid]) / 2
    }

    /// Semantic version only: v?digits(.digits){1,3} with optional lowercase suffix; rejects VIN/UUID/token shapes.
    static func safeVersion(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 32 else { return "unknown" }
        let core: String
        if value.first == "v" { core = String(value.dropFirst()) } else { core = value }
        guard let first = core.first, first.isASCII, first.isNumber else { return "unknown" }
        let parts = core.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return "unknown" }
        for (index, part) in parts.enumerated() {
            guard !part.isEmpty else { return "unknown" }
            if index < parts.count - 1 {
                guard part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return "unknown" }
            } else {
                guard part.first?.isNumber == true else { return "unknown" }
                guard part.allSatisfy({ ($0.isASCII && ($0.isNumber || $0.isLowercase)) || $0 == "-" }) else { return "unknown" }
            }
        }
        return value
    }

    static func safeKind(_ raw: String) -> String {
        allowedKinds.contains(raw) ? raw : "other"
    }

    static func safeResult(_ raw: String) -> String {
        allowedResults.contains(raw) ? raw : "other"
    }
    private static let timingReasons: Set<String> = [
        "serial", "ready", "start", "retry", "spacing", "uart", "uncertain", "expired", "stale",
        "superseded", "notReady", "notPresent", "notSent", "cancelled", "accepted", "rejected", "unknown",
        "signal", "linkLost", "nearLost", "sampleAge", "gapPending", "held",
        "handover", "merged", "maintenance", "skip", "already",
        "noStatus", "readReply", "renewUnknown", "noCode", "httpStatus", "authExpired",
    ]
    private static let resetReasons: Set<String> = [
        "init", "gap", "invalid", "ready", "apply", "leave", "owner", "submit", "unknown",
    ]

    private enum RenewalFailure: String { case renewUnknown, notSent, rejected }

    /// Export only fixed reasons and bounded timing tuples, never raw details.
    private static func addStructuredDetail(_ item: BoardLogItem, to row: inout [String: Any]) {
        guard let detail = item.detail, detail.utf8.count < 112 else { return }
        if item.kind == "net", item.result == "accessFail" || item.result == "securityFail" {
            if let reason = RenewalFailure(rawValue: detail) { row["reason"] = reason.rawValue }
            return
        }
        let parts = detail.split(separator: " ")
        func milliseconds(_ field: Substring) -> Int? {
            guard field.first == "+", let n = Int(field.dropFirst()), (0...300_000).contains(n) else { return nil }
            return n
        }
        if item.kind == "prox", item.result == "approach" || item.result == "departure",
           parts.count >= 2, parts[0] == "signal" || parts[0] == "disconnect", let ms = milliseconds(parts[1]) {
            row["reason"] = String(parts[0])
            row["evidenceMs"] = ms
            for part in parts.dropFirst(2) {
                let pair = part.split(separator: "=", maxSplits: 1)
                guard pair.count == 2 else { continue }
                let key = String(pair[0]), value = String(pair[1])
                if key == "w", resetReasons.contains(value) { row["windowReset"] = value }
                else if key == "n", let n = Int(value), (0...30).contains(n) { row["samples"] = n }
                else if key == "r", let r = Int(value), (-120...127).contains(r) { row["lastRssi"] = r }
                else if key == "med", let m = Int(value), (-120...127).contains(m) { row["medianRssi"] = m }
                else if key == "sum", let sum = Int(value), (-3900...3900).contains(sum) { row["windowSum"] = sum }
            }
        } else if item.kind == "prox", item.result == "suppressed", parts.count == 2,
                  parts[0] == "flow" || parts[0] == "control" || parts[0] == "gate" {
            row["reason"] = String(parts[0])
            row["direction"] = parts[1] == "unlock" ? "unlock" : "lock"
        } else if item.kind == "flow", item.result == "tripped",
                  ["unlock", "lock", "renewal", "other"].contains(String(detail)) {
            row["reason"] = String(detail)
        } else if item.kind == "ble", item.result == "released" || item.result == "disconnected",
                  ["natural", "security", "handleGone", "explicit", "revoked", "maintenance", "unattributed"].contains(String(detail)) {
            row["reason"] = String(detail)
        } else if item.kind == "net", allowedResults.contains(item.result), parts.count == 4,
                  let round = UInt32(parts[0]), round > 0, parts[1] == "U" || parts[1] == "L",
                  let ms = milliseconds(parts[2]), timingReasons.contains(String(parts[3])) {
            row["round"] = Int(round)
            row["direction"] = parts[1] == "U" ? "unlock" : "lock"
            row["elapsedMs"] = ms
            row["reason"] = String(parts[3])
        }
    }


    public static func makeJSONObject(input: BoardDiagnosticExportInput) -> [String: Any] {
        var aliasByRawId: [String: String] = [:]
        var nextAlias = 1
        func alias(for id: String?) -> String? {
            guard let id, !id.isEmpty else { return nil }
            if let existing = aliasByRawId[id] { return existing }
            let created = "P\(nextAlias)"
            nextAlias += 1
            aliasByRawId[id] = created
            return created
        }

        var root: [String: Any] = [
            "schemaVersion": 1,
            "appVersion": safeVersion(input.appVersion),
        ]
        var meta: [String: Any] = [
            "logsLoaded": input.logs.count,
            "hasMore": input.pagerHasMore,
            "gap": input.pagerGap,
            "devicesLoaded": input.devicesLoaded,
            "devicesUnreadMeansUnknown": !input.devicesLoaded,
        ]
        if let captured = input.capturedAtMs { meta["capturedAtMs"] = captured }
        if let read = input.statusReadAtMs {
            meta["statusReadAtMs"] = read
            if let captured = input.capturedAtMs { meta["statusAgeMs"] = max(0, captured - read) }
        }
        if let boot = input.pagerBootId, BoardKeyAuth.isHex(boot, count: 16) { meta["sessionBoot"] = boot.lowercased() }
        if let seq = input.pagerOldestSeq { meta["oldestSeq"] = seq }
        if let seq = input.pagerSnapshotSeq { meta["snapshotSeq"] = seq }
        meta["completeCoverage"] = !input.pagerHasMore && !input.pagerGap && input.pagerBootId != nil
        root["exportInfo"] = meta

        if let s = input.status {
            var statusDict: [String: Any] = [
                "firmwareVersion": safeVersion(s.firmwareVersion),
                "cloudProvisioned": s.cloudProvisioned,
                "activeHidMode": s.activeHidMode ?? s.hidMode,
            ]
            if let caps = s.caps { statusDict["caps"] = caps }
            if let maintenance = s.maintenance { statusDict["maintenance"] = maintenance.rawValue }
            if let storage = s.storageState { statusDict["storageState"] = storage.rawValue }
            if let configRev = s.configRev { statusDict["configRev"] = configRev }
            if let effectiveRev = s.effectiveRev { statusDict["effectiveRev"] = effectiveRev }
            if let cloudRev = s.cloudRev { statusDict["cloudRev"] = cloudRev }
            if let saved = s.savedConfig {
                statusDict["unlockDistance"] = saved.unlockDistance.rawValue
                statusDict["lockDistance"] = saved.lockDistance.rawValue
            }
            if let effective = s.effectiveConfig {
                statusDict["effectiveUnlockDistance"] = effective.unlockDistance.rawValue
                statusDict["effectiveLockDistance"] = effective.lockDistance.rawValue
            }
            if let pending = s.pendingRestart { statusDict["pendingRestart"] = pending }
            if let controlReady = s.controlReady { statusDict["controlReady"] = controlReady }
            if let match = s.targetMatch { statusDict["targetMatch"] = match.rawValue }
            if let project = s.runningProject { statusDict["runningProject"] = project == "gwmkey_c3" ? project : "other" }
            if let build = s.runningBuildId, BoardKeyAuth.isHex(build, count: 64) { statusDict["runningBuildId"] = build.lowercased() }
            if let otaState = s.otaState { statusDict["otaState"] = otaState.rawValue }
            if let action = s.lastAction { statusDict["lastAction"] = action.rawValue }
            if let mode = s.networkMode { statusDict["networkMode"] = mode.rawValue }
            if let online = s.pdpOnline { statusDict["pdpOnline"] = online }
            root["status"] = statusDict
            if let flow = s.flow {
                root["flowEstimate"] = [
                    "window30dBytes": max(0, flow.windowBytes),
                    "cycleBytes": max(0, flow.cycleBytes),
                    "softBytes": max(0, flow.softBytes),
                    "hardBytes": max(0, flow.hardBytes),
                    "softExceeded": flow.softExceeded,
                    "tripped": flow.tripped,
                ]
            }
        }

        // Anonymous device list: alias + switches only, never raw id / label / lastSeenMs.
        var deviceRows: [[String: Any]] = []
        for device in input.devices {
            let deviceAlias = alias(for: device.id) ?? "P0"
            var row: [String: Any] = [
                "alias": deviceAlias,
                "connected": device.connected,
            ]
            if device.permissionsKnown {
                row["enabled"] = device.enabled
                row["autoEnabled"] = device.autoEnabled
            } else {
                row["permissionsKnown"] = false
            }
            deviceRows.append(row)
        }
        root["devices"] = ["count": input.devices.count, "items": deviceRows]

        var sampleInfo: [String: Any] = [
            "count": input.samples.count,
            "simulatedCount": input.samples.filter(\.simulated).count,
            "liveHealthy": input.curveHealthy,
        ]
        if let median = medianRssi(input.samples) { sampleInfo["medianRssi"] = median }
        root["samples"] = sampleInfo

        let sortedLogs = input.logs.sorted { $0.seq < $1.seq }
        var logRows: [[String: Any]] = []
        for item in sortedLogs {
            var row: [String: Any] = [
                "seq": item.seq,
                "kind": safeKind(item.kind),
                "result": safeResult(item.result),
                "bytes": max(0, item.bytes),
            ]
            if !item.isHistory {
                row["tPlusSeconds"] = (Double(max(0, item.atMs)) / 1000.0 * 10).rounded() / 10
            }
            if let deviceAlias = alias(for: item.deviceId) { row["deviceAlias"] = deviceAlias }
            addStructuredDetail(item, to: &row)
            logRows.append(row)
        }
        root["logs"] = logRows
        return root
    }

    public static func makeJSON(input: BoardDiagnosticExportInput) -> String {
        let object = makeJSONObject(input: input)
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted]),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"schemaVersion\":1,\"error\":\"encode-failed\"}"
        }
        return text
    }
}
