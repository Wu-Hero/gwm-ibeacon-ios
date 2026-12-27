import CoreFoundation
import CryptoKit
import Foundation
import Security

// MARK: - Contract models (管理 GATT 契约 v1, docs/gatt-contract.md)

public enum BoardDistance: String, CaseIterable, Codable, Comparable, Sendable, Hashable {
    case near, standard, far

    public var title: String {
        switch self {
        case .near: return "近"
        case .standard: return "标准"
        case .far: return "远"
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        switch lhs {
        case .near: return rhs != .near
        case .standard: return rhs == .far
        case .far: return false
        }
    }
}

public struct BoardConfig: Codable, Equatable, Sendable {
    public var unlockDistance: BoardDistance
    public var lockDistance: BoardDistance

    public init(unlockDistance: BoardDistance = .standard, lockDistance: BoardDistance = .standard) {
        self.unlockDistance = unlockDistance
        self.lockDistance = lockDistance
    }

    public var isValid: Bool { unlockDistance <= lockDistance }
}

/// Only the last authenticated phone's confirmed settings. No roster, credentials or vehicle identity.
public struct BoardHomeSnapshot: Codable, Equatable, Sendable {
    public let boardId: String
    public let phoneId: String
    public let autoEnabled: Bool
    public let distances: BoardConfig
    public let awaitingActivation: Bool
    public let receivedAtMs: Int64
    public var lastAction: BoardLastAction?
    public private(set) var actionTargetDigest: String?

    public init?(status: BoardStatus, receivedAtMs: Int64, actionTargetDigest: String? = nil) {
        guard status.hasCompletePolicy, status.storageState == .ok, let id = status.boardId,
              let phone = status.currentDevice, let saved = status.savedConfig else { return nil }
        boardId = id
        phoneId = phone.id
        autoEnabled = phone.autoEnabled
        distances = saved
        awaitingActivation = status.configRev != status.effectiveRev
        self.receivedAtMs = receivedAtMs
        // Only a board-confirmed match for the current target may keep an action tip.
        self.lastAction = status.targetMatch == .match && status.cloudProvisioned && actionTargetDigest != nil
            ? status.lastAction : nil
        self.actionTargetDigest = lastAction == nil ? nil : actionTargetDigest
    }

    /// Remove the old target's action tip without disturbing the confirmed switch/distances.
    public func clearingLastAction() -> BoardHomeSnapshot {
        var copy = self
        copy.lastAction = nil
        copy.actionTargetDigest = nil
        return copy
    }

    /// Same confirmed state (ignoring receipt time) for deciding whether a fresh status must be written.
    public func hasSameState(as other: BoardHomeSnapshot) -> Bool {
        boardId == other.boardId && phoneId == other.phoneId && autoEnabled == other.autoEnabled &&
            distances == other.distances && awaitingActivation == other.awaitingActivation &&
            lastAction == other.lastAction && actionTargetDigest == other.actionTargetDigest
    }
}

public struct BoardFlowStatus: Equatable, Sendable {
    public var todayBytes: Int
    public var windowBytes: Int
    public var softBytes: Int
    public var hardBytes: Int
    public var tripped: Bool
    public var sinceAckBytes: Int?
    public var softExceeded: Bool

    public init(
        todayBytes: Int, windowBytes: Int, softBytes: Int, hardBytes: Int, tripped: Bool,
        sinceAckBytes: Int? = nil, softExceeded: Bool = false
    ) {
        self.todayBytes = todayBytes
        self.windowBytes = windowBytes
        self.softBytes = softBytes
        self.hardBytes = hardBytes
        self.tripped = tripped
        self.sinceAckBytes = sinceAckBytes
        self.softExceeded = softExceeded
    }

    public static func megabytes(_ bytes: Int) -> String {
        String(format: "%.1f MB", Double(max(0, bytes)) / 1_048_576.0)
    }

    /// Bytes counted toward the trip circuit breaker (since last manual ack when reported).
    public var cycleBytes: Int { sinceAckBytes ?? windowBytes }
    public var remainingBytes: Int { max(0, hardBytes - cycleBytes) }

    public var summary: String {
        "近 30 天约 \(Self.megabytes(windowBytes)) · 本轮 \(Self.megabytes(cycleBytes)) / \(Self.megabytes(hardBytes))"
    }

    public var remainingSummary: String {
        "预计还可使用 \(Self.megabytes(remainingBytes))"
    }

    public var stateText: String {
        if tripped { return "已达上限，需手动解除限制。跨日不会自动恢复。" }
        if softExceeded { return "已达到提醒值，仍可使用。" }
        return "正常"
    }

    public var fractionUsed: Double {
        hardBytes > 0 ? min(1, max(0, Double(cycleBytes) / Double(hardBytes))) : 0
    }
}

public enum BoardDeviceLabel {
    public static let maxUTF8Bytes = 31

    public static func byteCount(_ value: String) -> Int { value.utf8.count }

    public static func validationError(for raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "名称不能为空。" }
        let bytes = byteCount(trimmed)
        if trimmed.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) {
            return "手机名称不能包含换行或控制字符。"
        }
        if bytes > maxUTF8Bytes {
            return "名称共 \(bytes) 字节，请缩短至 \(maxUTF8Bytes) 字节以内。"
        }
        return nil
    }

    /// Repairs an overlong existing label at a Character boundary for display/rename prefill.
    public static func repairedLabel(_ raw: String, fallbackID: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if validationError(for: trimmed) == nil { return trimmed }
        var result = ""
        for character in trimmed {
            let candidate = result + String(character)
            if candidate.utf8.count > maxUTF8Bytes { break }
            result = candidate
        }
        if !result.isEmpty { return result }
        return String(fallbackID.prefix(6))
    }
}

public struct BoardBoundDevice: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var label: String
    public var lastSeenMs: Int64?
    public var connected: Bool
    public var blocked: Bool
    public var enabled: Bool
    public var autoEnabled: Bool
    public var deviceRev: Int
    public var permissionsKnown: Bool

    public init(
        id: String, label: String, lastSeenMs: Int64? = nil, connected: Bool = false,
        blocked: Bool = false, enabled: Bool = true, autoEnabled: Bool = false,
        deviceRev: Int = 0, permissionsKnown: Bool = false
    ) {
        self.id = id
        self.label = label
        self.lastSeenMs = lastSeenMs
        self.connected = connected
        self.blocked = blocked
        self.enabled = enabled
        self.autoEnabled = autoEnabled
        self.deviceRev = deviceRev
        self.permissionsKnown = permissionsKnown && deviceRev > 0
    }

    public var stateText: String {
        if connected { return "已连接" }
        if blocked { return "暂时无法连接，请稍后重试" }
        if permissionsKnown && !enabled { return "已停用" }
        return lastSeenMs == nil ? "尚未连接" : "已绑定"
    }

    public var permissionSummary: String {
        guard permissionsKnown else { return "权限未知，请刷新" }
        if !enabled { return "已停用" }
        return autoEnabled ? "自动解闭锁已开启" : "自动解闭锁已关闭"
    }
}

public struct BoardDevicePatch: Equatable, Sendable {
    public var id: String
    public var expectedDeviceRev: Int
    public var expectedCloudRev: Int
    public var label: String?
    public var enabled: Bool?
    public var autoEnabled: Bool?
    public var expectedVin: String?
    public var expectedAccountId: String?

    public init(
        id: String, expectedDeviceRev: Int, expectedCloudRev: Int,
        label: String? = nil, enabled: Bool? = nil, autoEnabled: Bool? = nil,
        expectedVin: String? = nil, expectedAccountId: String? = nil
    ) {
        self.id = id
        self.expectedDeviceRev = expectedDeviceRev
        self.expectedCloudRev = expectedCloudRev
        self.label = label
        self.enabled = enabled
        self.autoEnabled = autoEnabled
        self.expectedVin = expectedVin
        self.expectedAccountId = expectedAccountId
    }
}

public struct BoardLogItem: Equatable, Identifiable, Sendable {
    public let seq: UInt64
    public let atMs: Int64
    public let kind: String
    public let result: String
    public let bytes: Int
    public let flowTodayBytes: Int
    public let detail: String?
    /// Correlates an entry to devices[].id locally. Never included in exports.
    public let deviceId: String?

    public var id: UInt64 { seq }

    public init(
        seq: UInt64, atMs: Int64, kind: String, result: String, bytes: Int = 0,
        flowTodayBytes: Int = 0, detail: String? = nil, deviceId: String? = nil
    ) {
        self.seq = seq
        self.atMs = atMs
        self.kind = kind
        self.result = result
        self.bytes = bytes
        self.flowTodayBytes = flowTodayBytes
        self.detail = detail
        self.deviceId = deviceId
    }

    /// Restored flash summaries carry no time relative to the current boot.
    public var isHistory: Bool { kind == "history" }

    public var relativeTimeText: String {
        isHistory ? "历史摘要（本次启动前）" : BoardTimeTracker.relativeText(atMs: atMs)
    }

    /// Safe line: relative board time, never 1970, never detail or raw deviceId.
    public var exportLine: String {
        "#\(seq) | \(relativeTimeText) | \(kind) | \(result)\(bytes > 0 ? " | \(bytes)B" : "")"
    }

    public func displayLine(anchor: BoardTimeAnchor?, nowMs: Int64, pageBootId: String? = nil) -> String {
        if isHistory { return "#\(seq) · \(relativeTimeText) · \(result)" }
        let time = BoardTimeTracker.timeText(atMs: atMs, anchor: anchor, nowMs: nowMs, pageBootId: pageBootId)
        return "#\(seq) · \(time) · \(kind) · \(result)\(bytes > 0 ? " · \(bytes)B" : "")"
    }
}

public struct BoardLogPage: Equatable, Sendable {
    public let items: [BoardLogItem]
    public let nextSeq: UInt64
    public let oldestSeq: UInt64?
    public let snapshotSeq: UInt64?
    public let bootId: String?
    public let hasMore: Bool
    public let gap: Bool
    public let isLegacy: Bool

    public init(
        items: [BoardLogItem], nextSeq: UInt64, oldestSeq: UInt64? = nil,
        snapshotSeq: UInt64? = nil, bootId: String? = nil, hasMore: Bool = false,
        gap: Bool = false, isLegacy: Bool = false
    ) {
        self.items = items
        self.nextSeq = nextSeq
        self.oldestSeq = oldestSeq
        self.snapshotSeq = snapshotSeq
        self.bootId = bootId
        self.hasMore = hasMore
        self.gap = gap
        self.isLegacy = isLegacy
    }
}

public struct BoardPairWindow: Equatable, Sendable {
    public let remainingMs: Int
    public let expiresAtMs: Int64?
    public let receivedAtMs: Int64
    public let requestedSeconds: Int

    public init(remainingMs: Int, expiresAtMs: Int64?, receivedAtMs: Int64, requestedSeconds: Int) {
        self.remainingMs = max(0, remainingMs)
        self.expiresAtMs = expiresAtMs
        self.receivedAtMs = receivedAtMs
        self.requestedSeconds = requestedSeconds
    }
}

public enum BoardMaintenance: String, Equatable, Sendable {
    case normal, ota, reset, provision, boot, pair

    public var title: String {
        switch self {
        case .normal: return "正常"
        case .ota: return "固件升级维护"
        case .reset: return "恢复出厂"
        case .provision: return "配置写入"
        case .boot: return "启动自检"
        case .pair: return "添加手机交接"
        }
    }
}

public enum BoardStorageState: String, Equatable, Sendable {
    case ok, degraded
}

public enum BoardTargetMatch: String, Equatable, Sendable {
    case match, mismatch, unknown

    public var title: String {
        switch self {
        case .match: return "与当前会话车辆一致"
        case .mismatch: return "与当前会话车辆不一致"
        case .unknown: return "目标未知/待核对"
        }
    }
}

public enum BoardLastCommitResult: String, Codable, Equatable, Sendable {
    case committed, cleared
}

public struct BoardLastCommit: Codable, Equatable, Sendable {
    public let batchId: String
    public let result: BoardLastCommitResult
    public let rev: Int

    public init(batchId: String, result: BoardLastCommitResult, rev: Int) {
        self.batchId = batchId
        self.result = result
        self.rev = rev
    }
}

public enum BoardOtaState: String, Equatable, Sendable {
    case VALID, PENDING_VERIFY, UNKNOWN
}

public enum BoardLastOtaResult: String, Equatable, Sendable {
    case confirmed, rolledBack, pending, failed
}

public struct BoardLastOta: Equatable, Sendable {
    public let attemptId: String
    public let targetBuildId: String
    public let result: BoardLastOtaResult

    public init(attemptId: String, targetBuildId: String, result: BoardLastOtaResult) {
        self.attemptId = attemptId
        self.targetBuildId = targetBuildId
        self.result = result
    }
}

public struct BoardInstallProof: Equatable, Sendable {
    public let attemptId: String
    public let targetBuildId: String

    public init(attemptId: String, targetBuildId: String) {
        self.attemptId = attemptId
        self.targetBuildId = targetBuildId
    }
}

/// Only explicit firmware reports identify the mode. PDP connectivity is independent.
public enum BoardNetworkMode: String, Sendable {
    case resident
}

public enum BoardLastAction: String, Sendable, Codable {
    case unlockSent, lockSent, unlockFailed, lockFailed, unknown, notSent, cancelled

    public var summary: String {
        switch self {
        case .unlockSent: return "解锁请求已发送 · 车门状态未核实"
        case .lockSent: return "闭锁请求已发送 · 车门状态未核实"
        case .unlockFailed: return "解锁请求失败，请检查车门"
        case .lockFailed: return "闭锁请求失败，请检查车门"
        case .unknown: return "结果未知，请检查车门"
        case .notSent: return "未发送，请检查车门"
        case .cancelled: return "已取消，请检查车门"
        }
    }
}

/// Optional versioned board-local maintenance proof for safe manual exits.
/// Missing or malformed evidence is treated as unknown and never guessed.
public struct BoardMaintenanceEvidence: Equatable, Sendable {
    public let version: Int
    public let initComplete: Bool
    public let storageOk: Bool
    public let normal: Bool
    public let uploadActive: Bool
    public let rebootPending: Bool
    public let resetPending: Bool
    public let runningBuildValid: Bool
    public let selectedMatchesRunning: Bool
    public let runningBuildId: String?

    public init(version: Int, initComplete: Bool, storageOk: Bool, normal: Bool,
                uploadActive: Bool, rebootPending: Bool, resetPending: Bool,
                runningBuildValid: Bool, selectedMatchesRunning: Bool, runningBuildId: String? = nil) {
        self.version = version
        self.initComplete = initComplete
        self.storageOk = storageOk
        self.normal = normal
        self.uploadActive = uploadActive
        self.rebootPending = rebootPending
        self.resetPending = resetPending
        self.runningBuildValid = runningBuildValid
        self.selectedMatchesRunning = selectedMatchesRunning
        self.runningBuildId = runningBuildId
    }
}

public struct BoardStatus: Equatable, Sendable {
    public var firmwareVersion: String
    public var uptimeMs: Int64
    public var hidMode: Int
    public var slotDeviceId: String?
    public var blockedCount: Int
    public var cloudProvisioned: Bool
    public var accessTokenDays: Int?
    public var securityTokenDays: Int?
    public var flow: BoardFlowStatus?
    public var lastEvent: String?
    public var lastCommand: String?
    public var caps: Int?
    public var boardId: String?
    public var bootId: String?
    public var maintenance: BoardMaintenance?
    public var storageState: BoardStorageState?
    public var configRev: Int?
    public var effectiveRev: Int?
    public var cloudRev: Int?
    public var activeHidMode: Int?
    public var pendingRestart: Bool?
    public var lastCommit: BoardLastCommit?
    public var vehicleHint: String?
    public var targetMatch: BoardTargetMatch?
    public var controlReady: Bool?
    public var runningProject: String?
    public var runningBuildId: String?
    public var otaState: BoardOtaState?
    public var lastOta: BoardLastOta?
    public var pairRemainingMs: Int?
    public var logSeq: UInt64?
    public var savedConfig: BoardConfig?
    public var effectiveConfig: BoardConfig?
    public var currentDevice: BoardBoundDevice?
    public var initGeneration: Int?
    public var initComplete: Bool?
    public var installProof: BoardInstallProof?
    public var networkMode: BoardNetworkMode?
    public var pdpOnline: Bool?
    public var lastAction: BoardLastAction?
    public var cloudStateKnown: Bool
    public var maintenanceEvidence: BoardMaintenanceEvidence?

    public init(
        firmwareVersion: String, uptimeMs: Int64, hidMode: Int, slotDeviceId: String?,
        blockedCount: Int, cloudProvisioned: Bool, accessTokenDays: Int?,
        securityTokenDays: Int?, flow: BoardFlowStatus?, lastEvent: String?, lastCommand: String?,
        caps: Int? = nil, boardId: String? = nil, bootId: String? = nil,
        maintenance: BoardMaintenance? = nil, storageState: BoardStorageState? = nil,
        configRev: Int? = nil, effectiveRev: Int? = nil, cloudRev: Int? = nil,
        activeHidMode: Int? = nil, pendingRestart: Bool? = nil,
        lastCommit: BoardLastCommit? = nil, vehicleHint: String? = nil,
        targetMatch: BoardTargetMatch? = nil, controlReady: Bool? = nil,
        runningProject: String? = nil, runningBuildId: String? = nil,
        otaState: BoardOtaState? = nil, lastOta: BoardLastOta? = nil,
        pairRemainingMs: Int? = nil, logSeq: UInt64? = nil,
        savedConfig: BoardConfig? = nil, effectiveConfig: BoardConfig? = nil, currentDevice: BoardBoundDevice? = nil,
        initGeneration: Int? = nil, initComplete: Bool? = nil, installProof: BoardInstallProof? = nil,
        networkMode: BoardNetworkMode? = nil, pdpOnline: Bool? = nil,
        lastAction: BoardLastAction? = nil, cloudStateKnown: Bool = true,
        maintenanceEvidence: BoardMaintenanceEvidence? = nil
    ) {
        self.firmwareVersion = firmwareVersion
        self.uptimeMs = uptimeMs
        self.hidMode = hidMode
        self.slotDeviceId = slotDeviceId
        self.blockedCount = blockedCount
        self.cloudProvisioned = cloudProvisioned
        self.accessTokenDays = accessTokenDays
        self.securityTokenDays = securityTokenDays
        self.flow = flow
        self.lastEvent = lastEvent
        self.lastCommand = lastCommand
        self.caps = caps
        self.boardId = boardId
        self.bootId = bootId
        self.maintenance = maintenance
        self.storageState = storageState
        self.configRev = configRev
        self.effectiveRev = effectiveRev
        self.cloudRev = cloudRev
        self.activeHidMode = activeHidMode
        self.pendingRestart = pendingRestart
        self.lastCommit = lastCommit
        self.vehicleHint = vehicleHint
        self.targetMatch = targetMatch
        self.controlReady = controlReady
        self.runningProject = runningProject
        self.runningBuildId = runningBuildId
        self.otaState = otaState
        self.lastOta = lastOta
        self.pairRemainingMs = pairRemainingMs
        self.logSeq = logSeq
        self.savedConfig = savedConfig
        self.effectiveConfig = effectiveConfig
        self.currentDevice = currentDevice
        self.initGeneration = initGeneration
        self.initComplete = initComplete
        self.installProof = installProof
        self.networkMode = networkMode
        self.pdpOnline = pdpOnline
        self.lastAction = lastAction
        self.cloudStateKnown = cloudStateKnown
        self.maintenanceEvidence = maintenanceEvidence
    }

    public var isModernBoard: Bool { caps == 2 || caps == 3 }

    public var initialized: Bool { caps == 3 && initComplete == true && (initGeneration ?? 0) > 0 }

    /// Incomplete observations can be displayed but cannot be used as a write baseline.
    public var hasCompletePolicy: Bool {
        guard initialized, let boardId, !boardId.isEmpty, let bootId, !bootId.isEmpty,
              let phone = currentDevice, phone.id == slotDeviceId, !phone.id.isEmpty,
              phone.connected, phone.permissionsKnown, phone.deviceRev > 0,
              let savedConfig, savedConfig.isValid, let effectiveConfig, effectiveConfig.isValid,
              let configRev, configRev > 0, let effectiveRev, effectiveRev > 0, effectiveRev <= configRev,
              configRev != effectiveRev || savedConfig == effectiveConfig,
              cloudStateKnown, cloudRev != nil, controlReady != nil, targetMatch != nil,
              storageState != nil, maintenance != nil, flow != nil, pdpOnline != nil else { return false }
        return true
    }

    /// caps 2 supplies the verified OTA baseline independently of the caps 3 policy.
    public var hasUpgradeBaseline: Bool {
        (caps == 2 || hasCompletePolicy) && boardId?.isEmpty == false && bootId?.isEmpty == false
            && runningProject == "gwmkey_c3" && runningBuildId?.isEmpty == false
            && otaState == .VALID && storageState == .ok && maintenance == .normal
    }

    /// Evidence from this status response only. Zero means valid for less than a day.
    public var hasCurrentAuthorizations: Bool {
        guard let accessTokenDays, let securityTokenDays else { return false }
        return accessTokenDays >= 0 && securityTokenDays >= 0
    }

    public var tokenSummary: String {
        guard cloudProvisioned else { return "未写入云端凭据" }
        func summary(_ title: String, _ days: Int?) -> String {
            guard let days, days >= 0 else { return "\(title)有效期未知" }
            return days == 0 ? "\(title)剩余不足一天" : "\(title)剩余 \(days) 天"
        }
        return summary("登录授权", accessTokenDays) + " · " + summary("车控授权", securityTokenDays)
    }
}

// MARK: - JSON parsing helpers

public enum BoardJSON {
    public static func string(_ value: Any?) -> String? {
        value as? String
    }

    private static func isBooleanNumber(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    public static func strictBool(_ value: Any?) -> Bool? {
        if let number = value as? NSNumber, isBooleanNumber(number) {
            return number.boolValue
        }
        return nil
    }

    public static func int(_ value: Any?) -> Int? {
        guard let int64 = self.int64(value), let result = Int(exactly: int64) else { return nil }
        return result
    }

    public static func int64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber {
            if isBooleanNumber(number) { return nil }
            let double = number.doubleValue
            guard double.isFinite, double.rounded() == double,
                  abs(double) <= 9_007_199_254_740_992 else { return nil }
            return number.int64Value
        }
        if let string = value as? String, !string.isEmpty { return Int64(string) }
        return nil
    }

    public static func bool(_ value: Any?) -> Bool? { strictBool(value) }

    public static func dict(_ value: Any?) -> [String: Any]? { value as? [String: Any] }
    public static func array(_ value: Any?) -> [Any]? { value as? [Any] }

    private static func joined(_ dict: [String: Any]?, fallback: Any?) -> String? {
        if let dict {
            let parts = [string(dict["type"] ?? dict["cmd"]), string(dict["result"])].compactMap { $0 }.filter { !$0.isEmpty }
            if !parts.isEmpty { return parts.joined(separator: " · ") }
        }
        return string(fallback)
    }

    private static func uint64(_ value: Any?) -> UInt64? {
        guard let raw = int64(value), raw >= 0 else { return nil }
        return UInt64(raw)
    }

    /// Unlike legacy counters, revisions used for writes cannot be numeric strings or booleans.
    public static func revision(_ value: Any?) -> Int? {
        guard value is NSNumber, let number = int(value), number >= 0 else { return nil }
        return number
    }

    private static func tokenDays(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, !isBooleanNumber(number),
              "cCsSiIlLqQ".contains(String(cString: number.objCType)),
              let days = Int(number.stringValue), days >= 0 else { return nil }
        return days
    }

    private static func normalizedBuildId(_ value: Any?) -> String? {
        guard let raw = string(value), BoardKeyAuth.isHex(raw, count: 64) else { return nil }
        return raw.lowercased()
    }

    public static func status(_ data: Any?) -> BoardStatus? {
        guard let root = dict(data) else { return nil }
        let d = dict(root["data"]) ?? root
        let tokens = dict(d["tokens"])
        let flow = dict(d["flow"]).flatMap { f -> BoardFlowStatus? in
            guard let tripped = strictBool(f["tripped"]) else { return nil }
            let soft = int(f["soft"]) ?? 0
            let window = int(f["windowTotal"]) ?? 0
            return BoardFlowStatus(
                todayBytes: int(f["today"]) ?? 0,
                windowBytes: window,
                softBytes: soft,
                hardBytes: int(f["hard"]) ?? 0,
                tripped: tripped,
                sinceAckBytes: int(f["sinceAck"]),
                softExceeded: bool(f["softExceeded"]) ?? (soft > 0 && window >= soft)
            )
        }
        let lastCommit: BoardLastCommit? = {
            guard let c = dict(d["lastCommit"]),
                  let batchId = string(c["batchId"]), !batchId.isEmpty,
                  let resultRaw = string(c["result"]),
                  let result = BoardLastCommitResult(rawValue: resultRaw),
                  let rev = revision(c["rev"]) else { return nil }
            return BoardLastCommit(batchId: batchId, result: result, rev: rev)
        }()
        // A malformed receipt is not evidence that there was no receipt.
        if let raw = d["lastCommit"], !(raw is NSNull), lastCommit == nil { return nil }
        let lastOta: BoardLastOta? = {
            guard let o = dict(d["lastOta"]),
                  let attemptId = string(o["attemptId"]), !attemptId.isEmpty,
                  let target = normalizedBuildId(o["targetBuildId"]),
                  let resultRaw = string(o["result"]),
                  let result = BoardLastOtaResult(rawValue: resultRaw) else { return nil }
            return BoardLastOta(attemptId: attemptId, targetBuildId: target, result: result)
        }()
        let caps = revision(d["caps"])
        let supportsDistances = caps == 3
        let slot = string(d["slotDeviceId"])
        let current = supportsDistances ? device(d["currentDevice"]) : nil
        let generation: Int? = supportsDistances ? revision(d["initGeneration"]).flatMap { $0 > 0 ? $0 : nil } : nil
        let proof: BoardInstallProof? = {
            guard supportsDistances, let fields = dict(d["installProof"]), fields.count == 2,
                  let attempt = string(fields["attemptId"]), !attempt.isEmpty,
                  let target = normalizedBuildId(fields["targetBuildId"]) else { return nil }
            return BoardInstallProof(attemptId: attempt, targetBuildId: target)
        }()
        let maintenance = string(d["maintenance"]).flatMap(BoardMaintenance.init(rawValue:))
        let storageState = string(d["storageState"]).flatMap(BoardStorageState.init(rawValue:))
        let evidence: BoardMaintenanceEvidence? = {
            guard supportsDistances, let e = dict(d["maintenanceEvidence"]),
                  let version = revision(e["version"]), version >= 1,
                  let initComplete = strictBool(e["initComplete"]),
                  let storageOk = strictBool(e["storageOk"]),
                  let normal = strictBool(e["normal"]),
                  let uploadActive = strictBool(e["uploadActive"]),
                  let rebootPending = strictBool(e["rebootPending"]),
                  let resetPending = strictBool(e["resetPending"]),
                  let runningBuildValid = strictBool(e["runningBuildValid"]),
                  let selectedMatchesRunning = strictBool(e["selectedMatchesRunning"]) else { return nil }
            let build: String?
            if let raw = e["runningBuildId"], !(raw is NSNull) {
                guard let normalized = normalizedBuildId(raw) else { return nil }
                build = normalized
            } else { build = nil }
            return BoardMaintenanceEvidence(version: version, initComplete: initComplete, storageOk: storageOk,
                normal: normal, uploadActive: uploadActive, rebootPending: rebootPending,
                resetPending: resetPending, runningBuildValid: runningBuildValid,
                selectedMatchesRunning: selectedMatchesRunning, runningBuildId: build)
        }()
        return BoardStatus(
            firmwareVersion: string(d["fwVersion"]) ?? "未知",
            uptimeMs: int64(d["uptimeMs"]) ?? 0,
            hidMode: int(d["hidMode"]) ?? 0,
            slotDeviceId: slot ?? string(d["connectedPhone"]),
            blockedCount: array(d["blockedDevices"])?.count ?? int(d["blockedCount"]) ?? 0,
            cloudProvisioned: bool(d["cloudProvisioned"]) ?? false,
            accessTokenDays: tokenDays(tokens?["accessDays"]),
            securityTokenDays: tokenDays(tokens?["securityDays"]),
            flow: flow,
            lastEvent: joined(dict(d["lastEvent"]), fallback: d["lastEvent"]),
            lastCommand: joined(dict(d["lastCommand"]), fallback: d["lastCommand"]),
            caps: caps,
            boardId: string(d["boardId"]),
            bootId: string(d["bootId"]),
            maintenance: maintenance,
            storageState: storageState,
            configRev: supportsDistances ? revision(d["configRev"]) : int(d["configRev"]),
            effectiveRev: supportsDistances ? revision(d["effectiveRev"]) : int(d["effectiveRev"]),
            cloudRev: supportsDistances ? revision(d["cloudRev"]) : int(d["cloudRev"]),
            activeHidMode: int(d["activeHidMode"]),
            pendingRestart: bool(d["pendingRestart"]),
            lastCommit: lastCommit,
            vehicleHint: string(d["vehicleHint"]),
            targetMatch: string(d["targetMatch"]).flatMap(BoardTargetMatch.init(rawValue:)),
            controlReady: bool(d["controlReady"]),
            runningProject: string(d["runningProject"]),
            runningBuildId: normalizedBuildId(d["runningBuildId"]),
            otaState: string(d["otaState"]).flatMap(BoardOtaState.init(rawValue:)),
            lastOta: lastOta,
            pairRemainingMs: int(d["pairRemainingMs"]),
            logSeq: uint64(d["logSeq"]),
            savedConfig: supportsDistances ? distances(d["unlockDistance"], d["lockDistance"]) : nil,
            effectiveConfig: supportsDistances ? distances(d["effectiveUnlockDistance"], d["effectiveLockDistance"]) : nil,
            currentDevice: current?.id == slot ? current : nil,
            initGeneration: generation, initComplete: supportsDistances ? strictBool(d["initComplete"]) : nil,
            installProof: proof,
            networkMode: supportsDistances ? string(d["networkMode"]).flatMap(BoardNetworkMode.init(rawValue:)) : nil,
            pdpOnline: supportsDistances ? strictBool(d["pdpOnline"]) : nil,
            lastAction: supportsDistances ? string(d["lastAction"]).flatMap(BoardLastAction.init(rawValue:)) : nil,
            cloudStateKnown: strictBool(d["cloudProvisioned"]) != nil,
            maintenanceEvidence: evidence
        )
    }

    private static func distances(_ unlock: Any?, _ lock: Any?) -> BoardConfig? {
        guard let unlock = string(unlock).flatMap(BoardDistance.init(rawValue:)),
              let lock = string(lock).flatMap(BoardDistance.init(rawValue:)) else { return nil }
        let config = BoardConfig(unlockDistance: unlock, lockDistance: lock)
        return config.isValid ? config : nil
    }

    public static func config(_ data: Any?) -> BoardConfig? {
        guard let d = dict(data), d.count == 3, revision(d["configRev"]) != nil else { return nil }
        return distances(d["unlockDistance"], d["lockDistance"])
    }

    public static func device(_ value: Any?) -> BoardBoundDevice? {
        guard let d = dict(value), let id = string(d["id"]),
              !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let label = string(d["label"])
        let connected = strictBool(d["connected"])
        let blocked = strictBool(d["blocked"])
        let enabled = strictBool(d["enabled"])
        let autoEnabled = strictBool(d["autoEnabled"])
        let deviceRev = revision(d["deviceRev"]) ?? 0
        // Legacy and mixed records remain readable, never editable or implicitly authorized.
        let fields: Set<String> = ["id", "label", "lastSeenMs", "connected", "blocked", "enabled", "autoEnabled", "deviceRev"]
        let known = label != nil && connected != nil && blocked != nil && enabled != nil && autoEnabled != nil
            && deviceRev > 0 && fields.isSuperset(of: d.keys)
        return BoardBoundDevice(
            id: id, label: label ?? String(id.prefix(6)), lastSeenMs: int64(d["lastSeenMs"]),
            connected: connected ?? false, blocked: blocked ?? false, enabled: enabled ?? false,
            autoEnabled: autoEnabled ?? false, deviceRev: deviceRev, permissionsKnown: known
        )
    }

    public static func devices(_ data: Any?) -> [BoardBoundDevice]? {
        guard let list = array(data) ?? array(dict(data)?["items"]) else { return nil }
        var result: [BoardBoundDevice] = []
        for raw in list {
            guard let parsed = device(raw), !result.contains(where: { $0.id == parsed.id }) else { return nil }
            result.append(parsed)
        }
        return result
    }

    /// Parses a board-initiated event push. Events are discriminated by the
    /// "event" key (a device event's "id" is a peer-id hash, NOT a request id).
    public static func event(_ value: Any?) -> BoardEvent? {
        guard let d = dict(value),
              let kindRaw = string(d["event"]),
              let kind = BoardEvent.Kind(rawValue: kindRaw) else { return nil }
        return BoardEvent(
            kind: kind,
            type: string(d["type"]),
            result: string(d["result"]),
            id: string(d["id"]),
            atMs: int64(d["atMs"]),
            tripped: bool(d["tripped"]),
            total: int64(d["total"]),
            state: string(d["state"]),
            med: int(d["med"]),
            avg1s: int(d["avg1s"]),
            med3s: int(d["med3s"]),
            samples: int(d["samples"]),
            enter: int(d["enter"]),
            exit: int(d["exit"]),
            sim: bool(d["sim"])
        )
    }

    public static func logs(_ data: Any?) -> BoardLogPage? {
        guard let d = dict(data), let list = array(d["items"]) else { return nil }
        var items: [BoardLogItem] = []
        var seen = Set<UInt64>()
        var parseAnomaly = false
        for raw in list {
            guard let item = dict(raw), let seq = uint64(item["seq"]) else {
                parseAnomaly = true
                continue
            }
            if !seen.insert(seq).inserted {
                parseAnomaly = true
                continue
            }
            items.append(BoardLogItem(
                seq: seq,
                atMs: int64(item["atMs"]) ?? 0,
                kind: string(item["kind"]) ?? "log",
                result: string(item["result"]) ?? "",
                bytes: int(item["bytes"]) ?? 0,
                flowTodayBytes: int(item["flowToday"]) ?? 0,
                detail: string(item["detail"]),
                deviceId: string(item["deviceId"])
            ))
        }
        items.sort { $0.seq < $1.seq }
        let isLegacy = d["hasMore"] == nil && d["oldestSeq"] == nil && d["snapshotSeq"] == nil
        let fallbackNext = (items.map(\.seq).max() ?? 0) + 1
        let nextSeq = uint64(d["nextSeq"]) ?? fallbackNext
        let oldest = uint64(d["oldestSeq"]) ?? items.map(\.seq).min()
        return BoardLogPage(
            items: items,
            nextSeq: nextSeq,
            oldestSeq: oldest,
            snapshotSeq: uint64(d["snapshotSeq"]),
            bootId: string(d["bootId"]),
            hasMore: bool(d["hasMore"]) ?? false,
            gap: (bool(d["gap"]) ?? false) || parseAnomaly,
            isLegacy: isLegacy
        )
    }
}

// MARK: - Errors

public enum BoardKeyErrorCode: String, Sendable, Equatable {
    case authRequired, busy, invalid, notProvisioned, cloudOffline, storage, unsupported
    case quotaExceeded, otaInProgress, otaBadImage
    case transport, notBound, cancelled, timeout
}

public struct BoardKeyError: Error, Equatable, Sendable, LocalizedError {
    public let code: BoardKeyErrorCode
    public let message: String
    /// True only when the board explicitly replied with envelope ok=false (vs local transport/protocol failure).
    public let isBoardErrorReply: Bool

    public init(code: BoardKeyErrorCode, message: String? = nil, isBoardErrorReply: Bool = false) {
        self.code = code
        self.message = message ?? BoardKeyError.defaultMessage(code)
        self.isBoardErrorReply = isBoardErrorReply
    }

    public var errorDescription: String? { message }

    public static func defaultMessage(_ code: BoardKeyErrorCode) -> String {
        switch code {
        case .authRequired: return "管理鉴权未通过：请重新连接板子；如已重装 App，请在上电 5 分钟管理窗口内或按 BOOT 短按后的管理恢复窗口内重新绑定管理密钥。"
        case .busy: return "板子正忙，请稍后再试。"
        case .invalid: return "请求参数无效。"
        case .notProvisioned: return "板子尚未写入云端凭据。"
        case .cloudOffline: return "板子当前无法连接云端（4G 无网或请求失败）。"
        case .storage: return "板子存储读写失败。"
        case .unsupported: return "当前固件不支持该操作（旧固件仅支持只读查看与迁移指引）。"
        case .quotaExceeded: return "估算 4G 流量已达硬上限。请核对运营商余量后，在“网络与流量”解除停用。"
        case .otaInProgress: return "固件更新进行中，请稍候。"
        case .otaBadImage: return "固件校验失败，板子保持原固件。"
        case .transport: return "与板子的蓝牙通信失败，请靠近后重试。"
        case .notBound: return "尚未绑定这块板子。"
        case .cancelled: return "操作已取消。"
        case .timeout: return "等待板子响应超时。"
        }
    }
}

// MARK: - Provisioning (App session -> board)

public struct BoardCloudProvision: Equatable, Sendable {
    public static let requiredFieldNames = [
        "vin", "phone", "ssoId", "deviceId", "ssoToken", "accessToken", "securityToken", "secPwdEnc",
    ]
    public static let fieldOrder = requiredFieldNames + ["accessExpMs", "securityExpMs"]

    public let fields: [String: String]

    public init(fields: [String: String]) { self.fields = fields }

    /// Only the active session's credentials are passed straight through; the App keeps no copy on the board's behalf.
    public static func make(session: SessionFile?, controlCredential: String?) -> Result<BoardCloudProvision, BoardKeyError> {
        guard let session, session.status == .active else {
            return .failure(BoardKeyError(code: .notProvisioned, message: "当前未登录，无法写入云端凭据。"))
        }
        func clean(_ value: String?) -> String {
            (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var fields: [String: String] = [
            "vin": clean(session.vin),
            "phone": clean(session.phone),
            "ssoId": clean(session.ssoId),
            "deviceId": clean(session.deviceId),
            "ssoToken": clean(session.ssoToken),
            "accessToken": clean(session.accessToken),
            "securityToken": clean(session.securityToken),
            "secPwdEnc": clean(controlCredential),
        ]
        let missing = requiredFieldNames.filter { (fields[$0] ?? "").isEmpty }
        guard missing.isEmpty else {
            return .failure(BoardKeyError(
                code: .notProvisioned,
                message: "当前会话缺少云端凭据字段（\(missing.joined(separator: "、"))），请先在 App 完成登录并取得车控授权。"
            ))
        }
        if let expires = session.accessTokenExpiresAt, expires > 0 {
            fields["accessExpMs"] = String(expires * 1000)
        }
        if let expires = session.securityTokenExpiresAt, expires > 0 {
            fields["securityExpMs"] = String(expires * 1000)
        }
        return .success(BoardCloudProvision(fields: fields))
    }

    /// Local structural check before starting any board write.
    public func structuralError() -> String? {
        for name in Self.requiredFieldNames {
            guard let value = fields[name], !value.isEmpty else {
                return "缺少必填字段 \(name)，已拒绝开始批次写入。"
            }
        }
        for name in ["accessExpMs", "securityExpMs"] {
            if let raw = fields[name] {
                guard let ms = Int64(raw), ms > 0, raw.allSatisfy({ $0.isNumber }) else {
                    return "到期字段 \(name) 不是有效的毫秒时间。"
                }
            }
        }
        return nil
    }
}

// MARK: - Board-initiated events (notify ...0004)

public struct BoardEvent: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case proximity = "proximity"
        case device = "device"
        case quota = "quota"
        case rssiTrace = "rssiTrace"
    }

    public let kind: Kind
    public let type: String?
    public let result: String?
    public let id: String?
    public let atMs: Int64?
    public let tripped: Bool?
    public let total: Int64?
    public let state: String?
    public let med: Int?
    public let avg1s: Int?
    public let med3s: Int?
    public let samples: Int?
    public let enter: Int?
    public let exit: Int?
    public let sim: Bool?
}

public struct BoardRssiSample: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let atMs: Int64
    public let med: Int
    public let state: String?
    public let enter: Int?
    public let exit: Int?
    public let simulated: Bool

    public init(id: UUID = UUID(), atMs: Int64, med: Int, state: String? = nil,
                enter: Int? = nil, exit: Int? = nil, simulated: Bool = false) {
        self.id = id
        self.atMs = atMs
        self.med = med
        self.state = state
        self.enter = enter
        self.exit = exit
        self.simulated = simulated
    }

    public init?(event: BoardEvent, atMs: Int64) {
        guard event.kind == .rssiTrace, let med = event.med else { return nil }
        self.init(atMs: atMs, med: med, state: event.state,
                  enter: event.enter, exit: event.exit, simulated: event.sim == true)
    }
}

public extension BoardStatus {
    /// Runtime duration text from uptime snapshot (does not fabricate a drifting wall clock boot time).
    func bootSummary(nowMs: Int64) -> String? {
        _ = nowMs
        guard uptimeMs >= 1000 else { return nil }
        return "已运行 \(Self.runtimeText(uptimeMs: uptimeMs))"
    }

    static func runtimeText(uptimeMs: Int64) -> String {
        let totalMinutes = Int(max(0, uptimeMs) / 60_000)
        return totalMinutes >= 60 ? "\(totalMinutes / 60) 小时 \(totalMinutes % 60) 分" : "\(max(0, totalMinutes)) 分钟"
    }
}

public enum BoardLogCategory: String, CaseIterable, Sendable {
    case all, cloud, management, proximity, other

    public var title: String {
        switch self {
        case .all: return "全部"
        case .cloud: return "云端/车控"
        case .management: return "管理"
        case .proximity: return "接近"
        case .other: return "其他"
        }
    }
}

public extension BoardLogItem {
    var displayCategory: BoardLogCategory {
        switch kind {
        case "cloud", "history": return .cloud
        case "mgmt", "ota", "cfg": return .management
        case "prox", "ble": return .proximity
        default: return .other
        }
    }
}

public extension Array where Element == BoardLogItem {
    func latestLog(where predicate: (BoardLogItem) -> Bool) -> BoardLogItem? {
        reversed().first(where: predicate)
    }
}

// MARK: - Admin key auth

public enum BoardKeyAuth {
    public static let authSuffix = "gwmk1"

    public static func isHex(_ value: String, count: Int) -> Bool {
        guard value.utf8.count == count else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102) || (byte >= 65 && byte <= 70)
        }
    }

    public static func data(hex: String) -> Data? {
        guard hex.utf8.count % 2 == 0, isHex(hex, count: hex.utf8.count) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.utf8.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }

    public static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    public static func authenticationMAC(adminKeyHex: String, nonceHex: String) -> String? {
        guard isHex(adminKeyHex, count: 64), isHex(nonceHex, count: 32),
              let key = data(hex: adminKeyHex), let nonce = data(hex: nonceHex) else { return nil }
        var message = nonce
        message.append(Data(authSuffix.utf8))
        let code = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key))
        return hexString(Data(code))
    }

    public static func generateAdminKeyHex() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255, using: &generator) }
        }
        return hexString(Data(bytes))
    }
}

// MARK: - Firmware image validation / OTA planning (ESP32-C3 esp_app_desc_t)

public struct BoardFirmwareImage: Equatable, Sendable {
    public let data: Data
    /// Version string from esp_app_desc_t (file offset 48), never user-typed.
    public let version: String
    /// project_name from esp_app_desc_t (file offset 80), expected gwmkey_c3.
    public let project: String
    /// Lowercase 64-hex app_elf_sha256 (raw 32 bytes at file offset 176). Distinct from whole-.bin sha256Hex.
    public let buildId: String
    /// SHA-256 of the whole .bin file, used only for transport integrity verification.
    public let sha256Hex: String

    public static let chunkSize = 180
    public static let maxImageBytes = 0x180000

    public init(data: Data, version: String, project: String, buildId: String, sha256Hex: String) {
        self.data = data
        self.version = version
        self.project = project
        self.buildId = buildId
        self.sha256Hex = sha256Hex
    }
}

public struct BoardOtaChunk: Equatable, Sendable {
    public let offset: Int
    public let payload: Data

    public init(offset: Int, payload: Data) {
        self.offset = offset
        self.payload = payload
    }
}

public struct BoardOtaProgress: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case uploading
        case verifying
        /// ota.end accepted (or its reply lost) — board switching/rebooting, nothing verified yet.
        case waitingRestart
        case checking
        case done(String)
        case rolledBack(String)
        case pendingVerification(String)
        case manualVerification(String)
        case failed(String)
    }

    public var phase: Phase
    public var sentBytes: Int
    public var totalBytes: Int

    public init(phase: Phase = .idle, sentBytes: Int = 0, totalBytes: Int = 0) {
        self.phase = phase
        self.sentBytes = sentBytes
        self.totalBytes = totalBytes
    }

    public var fraction: Double {
        totalBytes > 0 ? min(1, max(0, Double(sentBytes) / Double(totalBytes))) : 0
    }

    public var isActive: Bool {
        switch phase {
        case .uploading, .verifying, .waitingRestart, .checking: return true
        case .idle, .done, .rolledBack, .pendingVerification, .manualVerification, .failed: return false
        }
    }

    public var canCancelTransfer: Bool {
        if case .uploading = phase { return true }
        return false
    }

    public var statusText: String {
        switch phase {
        case .idle: return "尚未开始更新"
        case .uploading: return "正在上传 \(Int((fraction * 100).rounded()))%"
        case .verifying: return "正在校验固件…"
        case .waitingRestart: return "正在等待设备重启，升级结果待确认"
        case .checking: return "正在重新连接并核对固件…"
        case .done(let version): return "已确认升级到 \(version)"
        case .rolledBack(let detail): return "已确认回滚：\(detail)"
        case .pendingVerification(let detail): return "升级结果待核实：\(detail)"
        case .manualVerification(let detail): return "升级结果待人工核实：\(detail)"
        case .failed(let message): return "更新失败：\(message)"
        }
    }

    public var progressValue: Double? {
        switch phase {
        case .uploading: return fraction
        case .verifying, .waitingRestart, .checking: return 1
        default: return nil
        }
    }
}

public enum BoardFirmwareOta {
    public static let descriptorMagicOffset = 32
    public static let descriptorMagic: UInt32 = 0xabcd5432
    public static let versionOffset = 48
    public static let projectOffset = 80
    public static let elfShaOffset = 176
    public static let fieldLength = 32

    public static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffff_ffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xedb8_8320 : crc >> 1
            }
        }
        return ~crc
    }

    public static func sha256Hex(_ data: Data) -> String {
        BoardKeyAuth.hexString(Data(SHA256.hash(data: data)))
    }

    /// Length-safe byte slice; returns nil if offset/count are out of bounds before indexing.
    public static func slice(_ data: Data, offset: Int, count: Int) -> Data? {
        guard offset >= 0, count >= 0, offset <= data.count, count <= data.count - offset else { return nil }
        let start = data.startIndex + offset
        return data.subdata(in: start..<(start + count))
    }

    public static func leUInt32(_ data: Data, offset: Int) -> UInt32? {
        guard let bytes = slice(data, offset: offset, count: 4), bytes.count == 4 else { return nil }
        let values = Array(bytes)
        return UInt32(values[0]) | (UInt32(values[1]) << 8) | (UInt32(values[2]) << 16) | (UInt32(values[3]) << 24)
    }

    public static func leUInt16(_ data: Data, offset: Int) -> UInt16? {
        guard let bytes = slice(data, offset: offset, count: 2), bytes.count == 2 else { return nil }
        let values = Array(bytes)
        return UInt16(values[0]) | (UInt16(values[1]) << 8)
    }

    private static func fixedCString(_ bytes: Data?) -> String? {
        guard let bytes, bytes.count == fieldLength else { return nil }
        let raw = Array(bytes)
        let end = raw.firstIndex(of: 0) ?? raw.count
        guard let text = String(bytes: raw[0..<end], encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Validates the binary and extracts version/project/app_elf_sha256 from esp_app_desc_t.
    /// Checks every byte range length before reading; whole-bin sha256 is transport-only.
    public static func validate(data: Data) -> Result<BoardFirmwareImage, BoardKeyError> {
        guard !data.isEmpty else {
            return .failure(BoardKeyError(code: .otaBadImage, message: "所选固件文件为空。"))
        }
        guard data.count <= BoardFirmwareImage.maxImageBytes else {
            return .failure(BoardKeyError(code: .otaBadImage, message: "固件大小 \(BoardFlowStatus.megabytes(data.count)) 超过 OTA 分区上限（1.5 MiB）。"))
        }
        guard let magicByte = slice(data, offset: 0, count: 1)?.first, magicByte == 0xE9,
              let chipID = leUInt16(data, offset: 12) else {
            return .failure(BoardKeyError(code: .otaBadImage, message: "所选文件不是完整的 ESP32 应用镜像（镜像头长度不足或缺少 0xE9）。"))
        }
        guard chipID == 5 else {
            return .failure(BoardKeyError(code: .otaBadImage, message: "所选固件不是 ESP32-C3 镜像（芯片标识 \(chipID)）。"))
        }
        guard data.count >= descriptorMagicOffset + 4,
              let descMagic = leUInt32(data, offset: descriptorMagicOffset), descMagic == descriptorMagic else {
            return .failure(BoardKeyError(code: .otaBadImage, message: "镜像缺少有效的 ESP-IDF 应用描述符（offset 32 magic 校验失败或长度不足）。"))
        }
        guard data.count >= elfShaOffset + fieldLength else {
            return .failure(BoardKeyError(code: .otaBadImage, message: "应用描述符长度不足，无法读取版本、项目与构建哈希。"))
        }
        guard let version = fixedCString(slice(data, offset: versionOffset, count: fieldLength)) else {
            return .failure(BoardKeyError(code: .otaBadImage, message: "镜像描述符 version 为空或不是合法 UTF-8。"))
        }
        guard let project = fixedCString(slice(data, offset: projectOffset, count: fieldLength)) else {
            return .failure(BoardKeyError(code: .otaBadImage, message: "镜像描述符 project_name 为空或不是合法 UTF-8。"))
        }
        guard let elfBytes = slice(data, offset: elfShaOffset, count: fieldLength), elfBytes.count == 32 else {
            return .failure(BoardKeyError(code: .otaBadImage, message: "无法读取 app_elf_sha256（需要 32 字节）。"))
        }
        let buildId = BoardKeyAuth.hexString(elfBytes)
        guard buildId.count == 64, !buildId.allSatisfy({ $0 == "0" }) else {
            return .failure(BoardKeyError(code: .otaBadImage, message: "app_elf_sha256 为空值，不能作为目标构建标识。"))
        }
        return .success(BoardFirmwareImage(
            data: data, version: version, project: project, buildId: buildId, sha256Hex: sha256Hex(data)
        ))
    }

    public static func chunks(for image: BoardFirmwareImage, payloadSize: Int = BoardFirmwareImage.chunkSize) -> [BoardOtaChunk] {
        guard payloadSize > 0 else { return [] }
        var result: [BoardOtaChunk] = []
        let total = image.data.count
        var offset = 0
        while offset < total {
            let length = min(payloadSize, total - offset)
            if let payload = slice(image.data, offset: offset, count: length) {
                result.append(BoardOtaChunk(offset: offset, payload: payload))
            }
            offset += length
        }
        return result
    }

    /// Little-endian frame: offset u32, len u16, crc32 u32, payload (10-byte header + payload).
    public static func frame(offset: Int, payload: Data) -> Data {
        var frame = Data()
        appendLE(UInt32(max(0, offset)), to: &frame, bytes: 4)
        appendLE(UInt32(payload.count), to: &frame, bytes: 2)
        appendLE(crc32(payload), to: &frame, bytes: 4)
        frame.append(payload)
        return frame
    }

    private static func appendLE(_ value: UInt32, to data: inout Data, bytes: Int) {
        for shift in 0..<bytes {
            data.append(UInt8((value >> (UInt32(shift) * 8)) & 0xff))
        }
    }
}
