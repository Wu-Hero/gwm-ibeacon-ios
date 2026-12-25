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

// MARK: - Field three-step verification (D1: same board, same boot, same phone, ordered from logSeq)

public struct BoardFieldVerification: Equatable, Sendable {
    public var boardId: String?
    public var bootId: String?
    public var targetDeviceId: String
    /// Exclusive lower bound: only log entries with seq > startSeqExclusive belong to this round.
    public var startSeqExclusive: UInt64
    public var lastSeenSeq: UInt64
    public var startedAtPhoneMs: Int64

    public var step1Seq: UInt64?
    public var step2Seq: UInt64?
    public var step3Seq: UInt64?
    public var interruptedReason: String?

    public init(
        boardId: String?, bootId: String?, targetDeviceId: String,
        startSeqExclusive: UInt64, startedAtPhoneMs: Int64
    ) {
        self.boardId = boardId
        self.bootId = bootId
        self.targetDeviceId = targetDeviceId
        self.startSeqExclusive = startSeqExclusive
        self.lastSeenSeq = startSeqExclusive
        self.startedAtPhoneMs = startedAtPhoneMs
    }

    public var step1Done: Bool { interruptedReason == nil && step1Seq != nil }
    public var step2Done: Bool { interruptedReason == nil && step1Seq != nil && step2Seq != nil }
    public var step3Done: Bool { interruptedReason == nil && step1Seq != nil && step2Seq != nil && step3Seq != nil }

    public static let stepTitles = [
        "第 1 步：靠近车辆，确认手机已连接",
        "第 2 步：走远，检查是否发出闭锁指令",
        "第 3 步：走近，检查是否发出解锁指令",
    ]

    public static let evidenceNotice = "仅统计本轮所选手机的记录。指令已发送不等于车门已锁好或已解锁，请现场核对。"

    public var progressText: String {
        if let interruptedReason { return "本轮验证已中断：\(interruptedReason)" }
        var done = 0
        if step1Done { done = 1 }
        if step2Done { done = 2 }
        if step3Done { done = 3 }
        return "本轮已完成 \(done)/3 步 · 手机尾号 \(targetDeviceId.suffix(4))"
    }

    public mutating func ingest(
        items: [BoardLogItem], pageGap: Bool, pageBootId: String?,
        currentBoardId: String?, currentBootId: String?
    ) {
        if interruptedReason != nil { return }
        if pageGap {
            interrupt("记录不完整，请重新开始验证")
            return
        }
        if let expectedBoard = boardId {
            guard let actualBoard = currentBoardId, actualBoard == expectedBoard else {
                interrupt("板标识缺失或已变化，请重新连接同一块板")
                return
            }
        }
        if let expectedBoot = bootId {
            guard pageBootId == expectedBoot else {
                interrupt("无法确认记录来自本次开机，请重新开始验证")
                return
            }
            if let currentBootId, currentBootId != expectedBoot {
                interrupt("板端开机标识已变化（板子已重启）")
                return
            }
        }

        // Dedupe ALL fetched items first so cross-phone sequence numbers still count for continuity.
        var unique: [UInt64: BoardLogItem] = [:]
        for item in items { unique[item.seq] = item }
        let sortedAll = unique.values.sorted { $0.seq < $1.seq }
        if sortedAll.isEmpty { return }

        // Coverage from lastSeenSeq + 1 through the newest fetched seq must be complete.
        guard let minAll = sortedAll.first?.seq, let maxAll = sortedAll.last?.seq else { return }
        if minAll > lastSeenSeq + 1 {
            interrupt("连接中断期间有记录缺失，请重新开始验证")
            return
        }
        for index in 1..<sortedAll.count where sortedAll[index].seq > sortedAll[index - 1].seq + 1 {
            interrupt("日志序号不连续，存在被覆盖或遗漏的记录")
            return
        }

        // Match only this phone's entries, in ascending seq order, strictly after startSeqExclusive / lastSeenSeq.
        let candidates = sortedAll.filter { $0.seq > lastSeenSeq && $0.deviceId == targetDeviceId }
        for item in candidates {
            if step1Seq == nil {
                if (item.kind == "ble" && item.result == "ready") || (item.kind == "prox" && item.result == "inside") {
                    step1Seq = item.seq
                }
            } else if let s1 = step1Seq, step2Seq == nil, item.seq > s1 {
                if item.kind == "cloud" && item.result == "lockSent" {
                    step2Seq = item.seq
                }
            } else if let s2 = step2Seq, step3Seq == nil, item.seq > s2 {
                if item.kind == "cloud" && item.result == "unlockSent" {
                    step3Seq = item.seq
                }
            }
        }
        lastSeenSeq = maxAll
    }

    public mutating func interrupt(_ reason: String) {
        if interruptedReason == nil { interruptedReason = reason }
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

// MARK: - Calibration math (pure, 1/3/5 m suggestion + optional pocket validation)

public enum BoardCalibrationMath {
    public static let stepTitles = ["1 米 手持/桌面", "3 米 手持", "5 米 手持", "1 米 口袋/遮挡（可选验证）"]

    public static func median(_ values: [Int]) -> Int? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 { return sorted[mid] }
        return (sorted[mid - 1] + sorted[mid]) / 2
    }

    public static func suggestion(m1: Int, m3: Int, m5: Int) -> (enter: Int, exit: Int) {
        var enter = (m1 + m3) / 2
        var exit = (m3 + m5) / 2
        enter = min(0, max(-120, enter))
        exit = min(0, max(-120, exit))
        if enter - exit < 6 { exit = enter - 6 }
        if exit < -120 {
            exit = -120
            if enter - exit < 6 { enter = -114 }
        }
        return (enter, exit)
    }

    public static func anomalyWarning(m1: Int?, m3: Int?, m5: Int?) -> String? {
        guard let m1, let m3, let m5 else { return nil }
        if m1 <= m5 || m3 > m1 + 3 {
            return "信号次序反常（1m=\(m1)、3m=\(m3)、5m=\(m5) dBm，理论上应随距离变弱）：请核对档位位置后重采。"
        }
        return nil
    }

    public static func pocketNotice(pocket: Int?, m1: Int?) -> String? {
        guard let pocket, let m1 else { return nil }
        if pocket > m1 + 2 {
            return "可选验证异常：口袋/遮挡档 RSSI（\(pocket)）强于 1 米开放档（\(m1)），建议确认口袋位置后重采该档（前三档建议不依赖本档）。"
        }
        return "口袋/遮挡可选验证已完成：RSSI \(pocket) dBm（相对 1 米衰减 \(m1 - pocket) dB）。"
    }
}

// MARK: - Modem / CEREG structured parser (D3: stat 1 and 5 strictly supported)

public enum BoardRegistrationState: Equatable, Sendable {
    case home
    case roaming
    case notRegistered(Int)
    case unknown
    case atTimeout

    public var code: String {
        switch self {
        case .home: return "home"
        case .roaming: return "roaming"
        case .notRegistered: return "notRegistered"
        case .unknown: return "unknown"
        case .atTimeout: return "atTimeout"
        }
    }

    public var title: String {
        switch self {
        case .home: return "本地驻网"
        case .roaming: return "漫游驻网"
        case .notRegistered: return "尚未接入移动网络"
        case .unknown: return "驻网状态未知"
        case .atTimeout: return "查询移动网络超时"
        }
    }
}

public enum BoardModemParser {
    public static func isTimeoutText(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("timeout") || lower.contains("timed out") || text.contains("超时")
    }

    public static func hasModemModel(_ text: String) -> Bool {
        text.uppercased().contains("ML307")
    }

    public static func isSIMReady(_ text: String) -> Bool {
        let upper = text.uppercased()
        let compact = String(upper.filter { !$0.isWhitespace })
        return compact.contains("+CPIN:READY")
    }

    /// Strictly handles +CEREG: <stat> and +CEREG: <n>,<stat>... for stat 1 (home) and 5 (roaming).
    public static func parseCEREG(_ text: String) -> BoardRegistrationState {
        var lastLine: String?
        for line in text.components(separatedBy: .newlines) where line.contains("+CEREG:") {
            lastLine = line
        }
        guard let line = lastLine, let colon = line.range(of: "+CEREG:")?.upperBound else {
            return isTimeoutText(text) ? .atTimeout : .unknown
        }
        let rest = String(line[colon...]).trimmingCharacters(in: .whitespaces)
        let tokens = rest.split(separator: ",", omittingEmptySubsequences: false).map {
            String($0).trimmingCharacters(in: .whitespaces)
        }
        guard !tokens.isEmpty else { return .unknown }
        // With <n>,<stat> there are >= 2 comma-separated fields and tokens[1] is the registration status.
        let statToken = tokens.count >= 2 ? tokens[1] : tokens[0]
        guard !statToken.isEmpty, statToken.allSatisfy({ $0.isASCII && $0.isNumber }), let stat = Int(statToken) else {
            return .unknown
        }
        switch stat {
        case 1: return .home
        case 5: return .roaming
        case 4: return .unknown
        case 0, 2, 3: return .notRegistered(stat)
        default: return stat >= 0 && stat <= 20 ? .notRegistered(stat) : .unknown
        }
    }
}

// MARK: - Self-check result model (whitelist-safe codes/levels separated from display detail)

public enum BoardSelfCheckLevel: String, Equatable, Sendable {
    case pass, warn, fail
}

public struct BoardSelfCheckItem: Identifiable, Equatable, Sendable {
    public let id: Int
    public let code: String
    public let title: String
    public let level: BoardSelfCheckLevel
    public let detail: String

    public init(id: Int, code: String, title: String, level: BoardSelfCheckLevel, detail: String) {
        self.id = id
        self.code = code
        self.title = title
        self.level = level
        self.detail = detail
    }

    public var passed: Bool { level == .pass }
}

public struct BoardSelfCheckReport: Equatable, Sendable {
    public var items: [BoardSelfCheckItem]
    public var registrationCode: String?
    public var simReady: Bool?

    public init(items: [BoardSelfCheckItem], registrationCode: String? = nil, simReady: Bool? = nil) {
        self.items = items
        self.registrationCode = registrationCode
        self.simReady = simReady
    }

    public var allPassed: Bool {
        !items.isEmpty && items.allSatisfy { $0.level == .pass }
    }

    public var summaryText: String {
        let passCount = items.filter { $0.level == .pass }.count
        let warnCount = items.filter { $0.level == .warn }.count
        let failCount = items.filter { $0.level == .fail }.count
        let head = allPassed ? "只读自检全部通过（模块在线/自检通过不等于车控可用）" : "只读自检未全部通过"
        return "\(head)：\(passCount) 项通过、\(warnCount) 项需注意、\(failCount) 项未通过。"
    }
}

// MARK: - Diagnostic package whitelist export (D6)

public struct BoardDiagnosticExportInput: Sendable {
    public var appVersion: String
    public var status: BoardStatus?
    public var devices: [BoardBoundDevice]
    public var fieldVerify: BoardFieldVerification?
    public var samples: [BoardRssiSample]
    public var curveHealthy: Bool
    public var selfCheck: BoardSelfCheckReport?
    public var logs: [BoardLogItem]

    public init(
        appVersion: String, status: BoardStatus?, devices: [BoardBoundDevice],
        fieldVerify: BoardFieldVerification?, samples: [BoardRssiSample],
        curveHealthy: Bool, selfCheck: BoardSelfCheckReport?, logs: [BoardLogItem]
    ) {
        self.appVersion = appVersion
        self.status = status
        self.devices = devices
        self.fieldVerify = fieldVerify
        self.samples = samples
        self.curveHealthy = curveHealthy
        self.selfCheck = selfCheck
        self.logs = logs
    }
}

public enum BoardDiagnosticExport {
    private static let allowedKinds: Set<String> = [
        "ble", "prox", "cloud", "mgmt", "cfg", "ota", "flow", "cal", "sys", "log", "device", "button", "prov", "modem",
    ]
    private static let allowedResults: Set<String> = [
        "ready", "inside", "outside", "enter", "exit", "lockSent", "unlockSent", "lockFailed", "unlockFailed",
        "accepted", "rejected", "busy", "unknown", "quotaExceeded", "committed", "cleared", "pairOpen", "pairStop",
        "bootWindow", "fieldSet", "saved", "restored", "mirrorRestored", "migrated", "begin", "abort", "confirmed",
        "rolledBack", "pending", "failed", "connected", "disconnected", "bonded", "unbinded", "blocked", "kick",
        "forget", "ok", "error", "calStart", "calEnd",
    ]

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
            if let source = s.thresholdSource { statusDict["thresholdSource"] = source.rawValue }
            if let thresholds = s.effectiveThresholds {
                statusDict["effectiveThresholds"] = ["enterRssi": thresholds.enterRssi, "exitRssi": thresholds.exitRssi]
            }
            if let pending = s.pendingRestart { statusDict["pendingRestart"] = pending }
            if let controlReady = s.controlReady { statusDict["controlReady"] = controlReady }
            if let match = s.targetMatch { statusDict["targetMatch"] = match.rawValue }
            if let project = s.runningProject { statusDict["runningProject"] = project == "gwmkey_c3" ? project : "other" }
            if let build = s.runningBuildId, BoardKeyAuth.isHex(build, count: 64) { statusDict["runningBuildId"] = build.lowercased() }
            if let otaState = s.otaState { statusDict["otaState"] = otaState.rawValue }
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
                "calibrated": device.calibrated,
            ]
            if device.permissionsKnown {
                row["enabled"] = device.enabled
                row["allowUnlock"] = device.allowUnlock
                row["allowLock"] = device.allowLock
            } else {
                row["permissionsKnown"] = false
            }
            deviceRows.append(row)
        }
        var deviceSummary: [String: Any] = ["count": input.devices.count, "items": deviceRows]
        if let targetAlias = alias(for: input.fieldVerify?.targetDeviceId) { deviceSummary["roundTargetAlias"] = targetAlias }
        root["devices"] = deviceSummary

        if let round = input.fieldVerify {
            root["round"] = [
                "targetAlias": alias(for: round.targetDeviceId) ?? "unknown",
                "startSeq": round.startSeqExclusive,
                "lastSeenSeq": round.lastSeenSeq,
                "step1": round.step1Done,
                "step2": round.step2Done,
                "step3": round.step3Done,
                "interrupted": round.interruptedReason != nil,
                "cloudAcceptedOnly": true,
            ]
        }

        let meds = BoardCalibrationMath.median(input.samples.map(\.med))
        var sampleInfo: [String: Any] = [
            "count": input.samples.count,
            "simulatedCount": input.samples.filter(\.simulated).count,
            "liveHealthy": input.curveHealthy,
        ]
        if let meds { sampleInfo["medianRssi"] = meds }
        if let last = input.samples.last {
            if let enter = last.enter { sampleInfo["enterRssi"] = enter }
            if let exit = last.exit { sampleInfo["exitRssi"] = exit }
        }
        root["samples"] = sampleInfo

        if let check = input.selfCheck {
            var rows: [[String: Any]] = []
            for item in check.items {
                // Export stable code + level only; free-form detail strings are never exported.
                rows.append(["code": item.code, "level": item.level.rawValue])
            }
            var checkDict: [String: Any] = ["allPassed": check.allPassed, "items": rows]
            if let registration = check.registrationCode { checkDict["registration"] = registration }
            if let sim = check.simReady { checkDict["simReady"] = sim }
            root["selfCheck"] = checkDict
        }

        let sortedLogs = input.logs.sorted { $0.seq < $1.seq }
        var logRows: [[String: Any]] = []
        for item in sortedLogs {
            var row: [String: Any] = [
                "seq": item.seq,
                "tPlusSeconds": (Double(max(0, item.atMs)) / 1000.0 * 10).rounded() / 10,
                "kind": safeKind(item.kind),
                "result": safeResult(item.result),
                "bytes": max(0, item.bytes),
            ]
            if let deviceAlias = alias(for: item.deviceId) { row["deviceAlias"] = deviceAlias }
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
