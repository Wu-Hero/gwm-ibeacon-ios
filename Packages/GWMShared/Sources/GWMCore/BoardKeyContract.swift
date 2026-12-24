import CryptoKit
import Foundation
import Security

// MARK: - Contract models (管理 GATT 契约 v1, docs/gatt-contract.md)

public enum BoardHidMode: Int, CaseIterable, Codable, Sendable {
    case keyboard = 0
    case gamepad = 1
    case mouse = 2

    public var title: String {
        switch self {
        case .keyboard: return "键盘"
        case .gamepad: return "手柄"
        case .mouse: return "鼠标"
        }
    }
}

public struct BoardConfig: Codable, Equatable, Sendable {
    public var enterRssi: Int
    public var exitRssi: Int
    public var enterHoldS: Int
    public var exitHoldS: Int
    public var coolDownS: Int
    public var unlockWindowMax: Int
    public var hidMode: Int
    public var flowSoftBytes: Int
    public var flowHardBytes: Int

    public static let flowLimitCeilingBytes = 100 * 1024 * 1024

    public static let recommended = BoardConfig(
        enterRssi: -65, exitRssi: -71, enterHoldS: 3, exitHoldS: 5, coolDownS: 30,
        unlockWindowMax: 4, hidMode: BoardHidMode.gamepad.rawValue,
        flowSoftBytes: 60 * 1024 * 1024, flowHardBytes: 80 * 1024 * 1024
    )

    public init(
        enterRssi: Int, exitRssi: Int, enterHoldS: Int, exitHoldS: Int, coolDownS: Int,
        unlockWindowMax: Int, hidMode: Int, flowSoftBytes: Int, flowHardBytes: Int
    ) {
        self.enterRssi = enterRssi
        self.exitRssi = exitRssi
        self.enterHoldS = enterHoldS
        self.exitHoldS = exitHoldS
        self.coolDownS = coolDownS
        self.unlockWindowMax = unlockWindowMax
        self.hidMode = hidMode
        self.flowSoftBytes = flowSoftBytes
        self.flowHardBytes = flowHardBytes
    }

    public var hidTitle: String { BoardHidMode(rawValue: hidMode)?.title ?? "未知" }

    /// Returns a user-facing Chinese message when invalid, nil when valid.
    public func validationError() -> String? {
        if enterRssi < -120 || enterRssi > 0 { return "进入阈值应在 -120 到 0 dBm 之间。" }
        if exitRssi < -120 || exitRssi > 0 { return "离开阈值应在 -120 到 0 dBm 之间。" }
        if enterRssi <= exitRssi { return "进入阈值必须高于离开阈值（滞回）。" }
        if enterHoldS < 1 || enterHoldS > 60 { return "进入保持时间应在 1 到 60 秒之间。" }
        if exitHoldS < 1 || exitHoldS > 60 { return "离开保持时间应在 1 到 60 秒之间。" }
        if coolDownS < 0 || coolDownS > 600 { return "解锁冷却应在 0 到 600 秒之间。" }
        if unlockWindowMax < 1 || unlockWindowMax > 10 { return "解锁次数上限应在 1 到 10 次之间。" }
        if BoardHidMode(rawValue: hidMode) == nil { return "HID 类型无效。" }
        if flowSoftBytes <= 0 || flowHardBytes <= 0 { return "流量上限必须大于 0。" }
        if flowHardBytes <= flowSoftBytes { return "流量硬上限必须大于软上限。" }
        if flowHardBytes > Self.flowLimitCeilingBytes { return "流量硬上限不能超过 100 MB。" }
        return nil
    }
}

public struct BoardFlowStatus: Equatable, Sendable {
    public var todayBytes: Int
    public var windowBytes: Int
    public var softBytes: Int
    public var hardBytes: Int
    public var tripped: Bool

    public init(todayBytes: Int, windowBytes: Int, softBytes: Int, hardBytes: Int, tripped: Bool) {
        self.todayBytes = todayBytes
        self.windowBytes = windowBytes
        self.softBytes = softBytes
        self.hardBytes = hardBytes
        self.tripped = tripped
    }

    public static func megabytes(_ bytes: Int) -> String {
        String(format: "%.1f MB", Double(max(0, bytes)) / 1_048_576.0)
    }

    public var summary: String {
        "今日 \(Self.megabytes(todayBytes)) · 近 30 天 \(Self.megabytes(windowBytes)) / 硬上限 \(Self.megabytes(hardBytes))"
    }

    public var fractionUsed: Double {
        hardBytes > 0 ? min(1, max(0, Double(windowBytes) / Double(hardBytes))) : 0
    }
}

public struct BoardBoundDevice: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var label: String
    public var lastSeenMs: Int64?
    public var connected: Bool
    public var blocked: Bool
    public var enabled: Bool
    public var allowUnlock: Bool
    public var allowLock: Bool
    public var calibrated: Bool
    public var enterRssi: Int?
    public var exitRssi: Int?

    public init(
        id: String, label: String, lastSeenMs: Int64? = nil, connected: Bool = false,
        blocked: Bool = false, enabled: Bool = true, allowUnlock: Bool = true, allowLock: Bool = true,
        calibrated: Bool = false, enterRssi: Int? = nil, exitRssi: Int? = nil
    ) {
        self.id = id
        self.label = label
        self.lastSeenMs = lastSeenMs
        self.connected = connected
        self.blocked = blocked
        self.enabled = enabled
        self.allowUnlock = allowUnlock
        self.allowLock = allowLock
        self.calibrated = calibrated
        self.enterRssi = enterRssi
        self.exitRssi = exitRssi
    }

    public var calibrationSummary: String {
        guard calibrated, let enterRssi, let exitRssi else { return "未单独标定（使用全局阈值）" }
        return "已标定：进入 \(enterRssi) dBm / 离开 \(exitRssi) dBm"
    }

    public var stateText: String {
        if connected { return "当前占用连接槽" }
        if blocked { return "刚被拒绝，短时拉黑中" }
        if !enabled { return "已停用" }
        return lastSeenMs == nil ? "尚未连接" : "已绑定"
    }
}

public struct BoardDevicePatch: Equatable, Sendable {
    public var id: String
    public var label: String?
    public var enabled: Bool?
    public var allowUnlock: Bool?
    public var allowLock: Bool?

    public init(id: String, label: String? = nil, enabled: Bool? = nil, allowUnlock: Bool? = nil, allowLock: Bool? = nil) {
        self.id = id
        self.label = label
        self.enabled = enabled
        self.allowUnlock = allowUnlock
        self.allowLock = allowLock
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

    public var id: UInt64 { seq }

    public init(
        seq: UInt64, atMs: Int64, kind: String, result: String, bytes: Int = 0,
        flowTodayBytes: Int = 0, detail: String? = nil
    ) {
        self.seq = seq
        self.atMs = atMs
        self.kind = kind
        self.result = result
        self.bytes = bytes
        self.flowTodayBytes = flowTodayBytes
        self.detail = detail
    }

    /// Export text deliberately excludes tokens and full VIN.
    public var exportLine: String {
        let time = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(atMs) / 1000))
        var parts = ["#\(seq)", time, kind, result]
        if bytes > 0 { parts.append("\(bytes)B") }
        if let detail, !detail.isEmpty { parts.append(detail) }
        return parts.joined(separator: " | ")
    }
}

public struct BoardLogPage: Equatable, Sendable {
    public let items: [BoardLogItem]
    public let nextSeq: UInt64

    public init(items: [BoardLogItem], nextSeq: UInt64) {
        self.items = items
        self.nextSeq = nextSeq
    }
}

public struct BoardTokenExpiry: Equatable, Sendable {
    public let accessExpiresAtMs: Int64?
    public let securityExpiresAtMs: Int64?

    public init(accessExpiresAtMs: Int64?, securityExpiresAtMs: Int64?) {
        self.accessExpiresAtMs = accessExpiresAtMs
        self.securityExpiresAtMs = securityExpiresAtMs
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

    public init(
        firmwareVersion: String, uptimeMs: Int64, hidMode: Int, slotDeviceId: String?,
        blockedCount: Int, cloudProvisioned: Bool, accessTokenDays: Int?,
        securityTokenDays: Int?, flow: BoardFlowStatus?, lastEvent: String?, lastCommand: String?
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
    }

    public var hidTitle: String { BoardHidMode(rawValue: hidMode)?.title ?? "未知" }

    public var tokenSummary: String {
        guard cloudProvisioned else { return "未写入云端凭据" }
        let access = accessTokenDays.map { "access \($0) 天" } ?? "access 未知"
        let security = securityTokenDays.map { "security \($0) 天" } ?? "security 未知"
        return "\(access) · \(security)"
    }
}

// MARK: - JSON parsing helpers

public enum BoardJSON {
    public static func string(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        return nil
    }

    public static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    public static func int64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber { return number.int64Value }
        if let string = value as? String { return Int64(string) }
        return nil
    }

    public static func bool(_ value: Any?) -> Bool? {
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.boolValue }
        return nil
    }

    public static func dict(_ value: Any?) -> [String: Any]? { value as? [String: Any] }
    public static func array(_ value: Any?) -> [Any]? { value as? [Any] }

    private static func joined(_ dict: [String: Any]?, fallback: Any?) -> String? {
        if let dict {
            let parts = [string(dict["type"]) ?? string(dict["cmd"]), string(dict["result"])].compactMap { $0 }.filter { !$0.isEmpty }
            if !parts.isEmpty { return parts.joined(separator: " · ") }
        }
        return string(fallback)
    }

    public static func status(_ data: Any?) -> BoardStatus? {
        guard let d = dict(data) ?? dict(dict(data)?["data"]) else { return nil }
        let tokens = dict(d["tokens"])
        let flow = dict(d["flow"]).map {
            BoardFlowStatus(
                todayBytes: int($0["today"]) ?? 0, windowBytes: int($0["windowTotal"]) ?? 0,
                softBytes: int($0["soft"]) ?? 0, hardBytes: int($0["hard"]) ?? 0,
                tripped: bool($0["tripped"]) ?? false
            )
        }
        return BoardStatus(
            firmwareVersion: string(d["fwVersion"]) ?? "未知",
            uptimeMs: int64(d["uptimeMs"]) ?? 0,
            hidMode: int(d["hidMode"]) ?? 0,
            slotDeviceId: string(d["slotDeviceId"]) ?? string(d["connectedPhone"]),
            blockedCount: array(d["blockedDevices"])?.count ?? int(d["blockedCount"]) ?? 0,
            cloudProvisioned: bool(d["cloudProvisioned"]) ?? false,
            accessTokenDays: int(tokens?["accessDays"]),
            securityTokenDays: int(tokens?["securityDays"]),
            flow: flow,
            lastEvent: joined(dict(d["lastEvent"]), fallback: d["lastEvent"]),
            lastCommand: joined(dict(d["lastCommand"]), fallback: d["lastCommand"])
        )
    }

    public static func config(_ data: Any?) -> BoardConfig? {
        guard let d = dict(data) else { return nil }
        guard let enter = int(d["enterRssi"]), let exit = int(d["exitRssi"]),
              let enterHold = int(d["enterHoldS"]), let exitHold = int(d["exitHoldS"]),
              let coolDown = int(d["coolDownS"]), let unlockMax = int(d["unlockWindowMax"]),
              let hid = int(d["hidMode"]),
              let soft = int(d["flowSoft"] ?? d["flowSoftBytes"]),
              let hard = int(d["flowHard"] ?? d["flowHardBytes"]) else { return nil }
        return BoardConfig(
            enterRssi: enter, exitRssi: exit, enterHoldS: enterHold, exitHoldS: exitHold,
            coolDownS: coolDown, unlockWindowMax: unlockMax, hidMode: hid, flowSoftBytes: soft, flowHardBytes: hard
        )
    }

    public static func device(_ value: Any?) -> BoardBoundDevice? {
        guard let d = dict(value), let id = string(d["id"]) else { return nil }
        return BoardBoundDevice(
            id: id,
            label: string(d["label"]) ?? String(id.prefix(6)),
            lastSeenMs: int64(d["lastSeenMs"]),
            connected: bool(d["connected"]) ?? false,
            blocked: bool(d["blocked"]) ?? false,
            enabled: bool(d["enabled"]) ?? true,
            allowUnlock: bool(d["allowUnlock"]) ?? true,
            allowLock: bool(d["allowLock"]) ?? true,
            calibrated: bool(d["calibrated"]) ?? false,
            enterRssi: int(d["enterRssi"]),
            exitRssi: int(d["exitRssi"])
        )
    }

    public static func devices(_ data: Any?) -> [BoardBoundDevice]? {
        guard let list = array(data) ?? array(dict(data)?["items"]) else { return nil }
        return list.compactMap { device($0) }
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
        let items: [BoardLogItem] = list.compactMap { raw in
            guard let item = dict(raw), let seq = int64(item["seq"]) else { return nil }
            return BoardLogItem(
                seq: UInt64(max(0, seq)),
                atMs: int64(item["atMs"]) ?? 0,
                kind: string(item["kind"]) ?? "log",
                result: string(item["result"]) ?? "",
                bytes: int(item["bytes"]) ?? 0,
                flowTodayBytes: int(item["flowToday"]) ?? 0,
                detail: string(item["detail"])
            )
        }
        return BoardLogPage(items: items, nextSeq: UInt64(max(0, int64(d["nextSeq"]) ?? 0)))
    }

    public static func tokenExpiry(_ data: Any?) -> BoardTokenExpiry {
        guard let d = dict(data) else { return BoardTokenExpiry(accessExpiresAtMs: nil, securityExpiresAtMs: nil) }
        return BoardTokenExpiry(
            accessExpiresAtMs: int64(d["accessTokenExpiresAtMs"]),
            securityExpiresAtMs: int64(d["securityTokenExpiresAtMs"])
        )
    }
}

// MARK: - Calibration

public struct BoardCalSample: Equatable, Sendable {
    public let active: Bool
    public let rssi: Int?

    public init(active: Bool, rssi: Int? = nil) {
        self.active = active
        self.rssi = rssi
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

    public init(code: BoardKeyErrorCode, message: String? = nil) {
        self.code = code
        self.message = message ?? BoardKeyError.defaultMessage(code)
    }

    public var errorDescription: String? { message }

    public static func defaultMessage(_ code: BoardKeyErrorCode) -> String {
        switch code {
        case .authRequired: return "管理鉴权未通过：请重新连接板子；如已重装 App，请在板子上电 5 分钟内重新绑定管理密钥。"
        case .busy: return "板子正忙，请稍后再试。"
        case .invalid: return "请求参数无效。"
        case .notProvisioned: return "板子尚未写入云端凭据。"
        case .cloudOffline: return "板子当前无法连接云端（4G 无网或请求失败）。"
        case .storage: return "板子存储读写失败。"
        case .unsupported: return "当前固件不支持该操作。"
        case .quotaExceeded: return "本月 4G 流量已达硬上限，板子已停发云指令。可在设置里确认继续或调高上限。"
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
        let required = ["vin", "phone", "ssoId", "deviceId", "ssoToken", "accessToken", "securityToken", "secPwdEnc"]
        let missing = required.filter { (fields[$0] ?? "").isEmpty }
        guard missing.isEmpty else {
            return .failure(BoardKeyError(
                code: .notProvisioned,
                message: "当前会话缺少云端凭据字段（\(missing.joined(separator: "、"))），请先在 App 完成登录并取得车控授权。"
            ))
        }
        if let expires = session.accessTokenExpiresAt { fields["accessExpMs"] = String(expires * 1000) }
        if let expires = session.securityTokenExpiresAt { fields["securityExpMs"] = String(expires * 1000) }
        return .success(BoardCloudProvision(fields: fields))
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
    public let type: String?      // proximity: unlock|lock; device: connected|blocked|bonded|unbinded
    public let result: String?    // proximity: accepted|rejected|busy|quotaExceeded|unknown
    public let id: String?        // device: peer id hash
    public let atMs: Int64?       // board uptime ms
    public let tripped: Bool?     // quota
    public let total: Int64?      // quota
    public let state: String?     // rssiTrace: IDLE|OUTSIDE|INSIDE
    public let med: Int?
    public let avg1s: Int?
    public let med3s: Int?
    public let samples: Int?
    public let enter: Int?
    public let exit: Int?
    public let sim: Bool?
}

/// Batch 4: one point of the live RSSI curve (from rssiTrace event pushes).
public struct BoardRssiSample: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let atMs: Int64        // phone clock when the push arrived
    public let med: Int           // sliding-window median RSSI (dBm)
    public let state: String?     // IDLE|OUTSIDE|INSIDE
    public let enter: Int?
    public let exit: Int?
    public let simulated: Bool    // prox.sim injection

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

    /// Maps an rssiTrace event push; nil for other events or when no median is present.
    public init?(event: BoardEvent, atMs: Int64) {
        guard event.kind == .rssiTrace, let med = event.med else { return nil }
        self.init(atMs: atMs, med: med, state: event.state,
                  enter: event.enter, exit: event.exit, simulated: event.sim == true)
    }
}

public extension BoardStatus {
    /// Batch 4: board boot wall-time estimate. uptimeMs is the board's monotonic
    /// runtime; anchoring it to the phone clock is an estimate (board time may drift).
    func bootSummary(nowMs: Int64) -> String? {
        guard uptimeMs > 0 else { return nil }
        let bootDate = Date(timeIntervalSince1970: Double(max(0, nowMs - uptimeMs)) / 1000)
        let totalMinutes = Int(uptimeMs / 60_000)
        let runText = totalMinutes >= 60 ? "\(totalMinutes / 60) 小时 \(totalMinutes % 60) 分" : "\(totalMinutes) 分钟"
        return "已运行 \(runText) · 约于 \(bootDate.formatted(date: .abbreviated, time: .shortened)) 启动"
    }
}

/// Batch 4: UI filter buckets for the board log page.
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
        case "cloud": return .cloud
        case "mgmt", "ota", "cfg": return .management
        case "prox": return .proximity
        default: return .other
        }
    }
}

public extension Array where Element == BoardLogItem {
    /// Latest entry matching the predicate; log pages are stored oldest-first (seq ascending).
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

    /// HMAC-SHA256(adminKey, nonce || "gwmk1"), lower-case hex (contract §2).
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

// MARK: - Firmware image validation / OTA planning (matches board partitions.csv)

public struct BoardFirmwareImage: Equatable, Sendable {
    public let data: Data
    public let version: String
    public let sha256Hex: String

    public static let chunkSize = 180
    public static let maxImageBytes = 0x180000

    public init(data: Data, version: String, sha256Hex: String) {
        self.data = data
        self.version = version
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
        case rebooting
        case done(String)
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
        case .uploading, .verifying, .rebooting: return true
        default: return false
        }
    }

    public var statusText: String {
        switch phase {
        case .idle: return "等待选择固件"
        case .uploading: return "正在上传 \(Int((fraction * 100).rounded()))%"
        case .verifying: return "正在校验固件…"
        case .rebooting: return "板子重启中…"
        case .done(let version): return "已更新到 \(version)"
        case .failed(let message): return "更新失败：\(message)"
        }
    }

    public var progressValue: Double? {
        switch phase {
        case .uploading: return fraction
        case .verifying, .rebooting: return 1
        default: return nil
        }
    }
}

public enum BoardFirmwareOta {
    /// IEEE CRC-32, same polynomial/initial value as the board's gw_crc32.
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

    public static func validate(data: Data, version: String) -> Result<BoardFirmwareImage, BoardKeyError> {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(BoardKeyError(code: .invalid, message: "请填写固件版本号（例如 4.0.20）。"))
        }
        guard trimmed.utf8.count <= 32 else {
            return .failure(BoardKeyError(code: .invalid, message: "固件版本号不能超过 32 个字符。"))
        }
        guard !data.isEmpty else {
            return .failure(BoardKeyError(code: .otaBadImage, message: "所选固件文件为空。"))
        }
        guard data.count <= BoardFirmwareImage.maxImageBytes else {
            return .failure(BoardKeyError(code: .otaBadImage, message: "固件大小 \(BoardFlowStatus.megabytes(data.count)) 超过板端 OTA 分区上限（1.5 MB）。"))
        }
        let start = data.startIndex
        guard data.count >= 24, data[start] == 0xE9 else {
            return .failure(BoardKeyError(code: .otaBadImage, message: "所选文件不是 ESP32 应用镜像（缺少 0xE9 镜像头）。"))
        }
        let chipID = UInt16(data[start + 12]) | (UInt16(data[start + 13]) << 8)
        guard chipID == 5 else {
            return .failure(BoardKeyError(code: .otaBadImage, message: "所选固件不是 ESP32-C3 镜像（芯片标识 \(chipID)）。"))
        }
        return .success(BoardFirmwareImage(data: data, version: trimmed, sha256Hex: sha256Hex(data)))
    }

    public static func chunks(for image: BoardFirmwareImage) -> [BoardOtaChunk] {
        var result: [BoardOtaChunk] = []
        let total = image.data.count
        let start = image.data.startIndex
        var offset = 0
        while offset < total {
            let length = min(BoardFirmwareImage.chunkSize, total - offset)
            let payload = image.data.subdata(in: (start + offset)..<(start + offset + length))
            result.append(BoardOtaChunk(offset: offset, payload: payload))
            offset += length
        }
        return result
    }

    /// Little-endian frame matching components/gatt_frames: offset u32, len u16, crc32 u32, payload.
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
