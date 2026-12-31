import Foundation
import GWMCore

// MARK: - Local binding record (board-key.json, same store/file protection as SessionFile)

public struct BoardInstallAck: Codable, Equatable, Sendable {
    public let attemptId: String
    public let initGeneration: Int

    public init(attemptId: String, initGeneration: Int) {
        self.attemptId = attemptId
        self.initGeneration = initGeneration
    }
}

/// A readback fence, never a replayable command. Older bindings have no fence.
public struct BoardPendingPolicy: Codable, Equatable, Sendable {
    public enum Scope: String, Codable, Sendable { case distance, phone, roster, forget, quota }
    public let id: UUID
    public let scope: Scope
    public let boardId: String
    public let generation: Int
    public let phoneId: String
    public let deviceId: String?
    public let revision: Int?
    public let cloudRev: Int

    public init?(scope: Scope, before: BoardStatus, deviceId: String?, revision: Int?) {
        guard before.hasCompletePolicy, let board = before.boardId, let phone = before.slotDeviceId,
              let generation = before.initGeneration, let cloud = before.cloudRev else { return nil }
        self.id = UUID()
        self.scope = scope
        self.boardId = board
        self.generation = generation
        self.phoneId = phone
        self.deviceId = deviceId
        self.revision = revision
        self.cloudRev = cloud
    }

    public var requiresList: Bool { scope == .roster || scope == .forget }

    public func canResolve(with read: BoardStatus, list: [BoardBoundDevice]?) -> Bool {
        guard read.hasCompletePolicy, read.storageState == .ok, read.maintenance == .normal,
              read.boardId == boardId, read.initGeneration == generation, read.slotDeviceId == phoneId,
              let cloud = read.cloudRev, cloud >= cloudRev else { return false }
        switch scope {
        case .phone, .distance:
            let observed = scope == .phone ? read.currentDevice?.deviceRev : read.configRev
            guard let revision, let observed else { return false }
            return revision > 0 && observed >= revision
        case .quota: return read.flow != nil
        case .roster, .forget:
            guard let list, let deviceId, let revision, revision > 0,
                  list.count <= 12, list.allSatisfy({ $0.permissionsKnown && $0.deviceRev > 0 }),
                  list.contains(where: { $0.id == phoneId && $0.connected }) else { return false }
            guard let row = list.first(where: { $0.id == deviceId }) else {
                return scope == .forget || scope == .roster
            }
            return row.deviceRev >= revision
        }
    }
}

public struct BoardKeyRecord: Codable, Equatable, Sendable {
    public var adminKeyHex: String?
    public var peripheralId: String?
    public var label: String
    public var updatedAtMs: Int64
    public var boardId: String?
    /// Non-credential reconciliation metadata only; VIN/account/tokens are never stored here.
    public var pendingPolicy: BoardPendingPolicy?
    public var pendingCloudOp: BoardPendingCloudOp?
    public var pendingOta: BoardPendingOta?
    public var pendingFactoryReset: Bool
    public var stagedAdminKeyHex: String?
    public var phoneId: String?
    public var snapshot: BoardHomeSnapshot?
    public var resetGeneration: Int?
    public var resetBootId: String?
    public var pendingResetBaseline: BoardPendingResetBaseline?
    public var pendingInstallAck: BoardInstallAck?
    public var localAutoStop: BoardLocalAutoStopRecord? = nil
    public var lastManualExit: BoardManualExitRecord? = nil

    public init(
        adminKeyHex: String? = nil, peripheralId: String? = nil, label: String = "车载蓝牙钥匙",
        updatedAtMs: Int64, boardId: String? = nil, pendingCloudOp: BoardPendingCloudOp? = nil,
        pendingOta: BoardPendingOta? = nil, pendingFactoryReset: Bool = false
    ) {
        self.adminKeyHex = adminKeyHex
        self.peripheralId = peripheralId
        self.label = label
        self.updatedAtMs = updatedAtMs
        self.boardId = boardId
        self.pendingCloudOp = pendingCloudOp
        self.pendingOta = pendingOta
        self.pendingFactoryReset = pendingFactoryReset
    }

    private enum CodingKeys: String, CodingKey {
        case adminKeyHex, peripheralId, label, updatedAtMs, boardId
        case pendingCloudOp, pendingOta, pendingFactoryReset, pendingPolicy
        case stagedAdminKeyHex, phoneId, snapshot, resetGeneration, resetBootId, pendingInstallAck
        case pendingResetBaseline, localAutoStop, lastManualExit
    }

    private struct PolicyHeader: Decodable { let scope: String }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        adminKeyHex = try container.decodeIfPresent(String.self, forKey: .adminKeyHex)
        peripheralId = try container.decodeIfPresent(String.self, forKey: .peripheralId)
        label = try container.decodeIfPresent(String.self, forKey: .label) ?? "车载蓝牙钥匙"
        updatedAtMs = try container.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
        boardId = try container.decodeIfPresent(String.self, forKey: .boardId)
        // Drop only the retired local fence. Unknown or corrupt active fences must still fail decoding.
        if try container.decodeIfPresent(PolicyHeader.self, forKey: .pendingPolicy)?.scope != "trial" {
            pendingPolicy = try container.decodeIfPresent(BoardPendingPolicy.self, forKey: .pendingPolicy)
        }
        pendingCloudOp = try container.decodeIfPresent(BoardPendingCloudOp.self, forKey: .pendingCloudOp)
        pendingOta = try container.decodeIfPresent(BoardPendingOta.self, forKey: .pendingOta)
        pendingFactoryReset = try container.decodeIfPresent(Bool.self, forKey: .pendingFactoryReset) ?? false
        stagedAdminKeyHex = try container.decodeIfPresent(String.self, forKey: .stagedAdminKeyHex)
        guard adminKeyHex != nil || stagedAdminKeyHex != nil || boardId?.isEmpty == false else {
            throw DecodingError.dataCorruptedError(forKey: .boardId, in: container,
                debugDescription: "本机记录缺少车载板身份。")
        }
        phoneId = try container.decodeIfPresent(String.self, forKey: .phoneId)
        snapshot = try container.decodeIfPresent(BoardHomeSnapshot.self, forKey: .snapshot)
        resetGeneration = try container.decodeIfPresent(Int.self, forKey: .resetGeneration)
        resetBootId = try container.decodeIfPresent(String.self, forKey: .resetBootId)
        pendingResetBaseline = try container.decodeIfPresent(BoardPendingResetBaseline.self, forKey: .pendingResetBaseline)
        pendingInstallAck = try container.decodeIfPresent(BoardInstallAck.self, forKey: .pendingInstallAck)
        localAutoStop = try container.decodeIfPresent(BoardLocalAutoStopRecord.self, forKey: .localAutoStop)
        lastManualExit = try container.decodeIfPresent(BoardManualExitRecord.self, forKey: .lastManualExit)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(adminKeyHex, forKey: .adminKeyHex)
        try container.encodeIfPresent(peripheralId, forKey: .peripheralId)
        try container.encode(label, forKey: .label)
        try container.encode(updatedAtMs, forKey: .updatedAtMs)
        try container.encodeIfPresent(boardId, forKey: .boardId)
        try container.encodeIfPresent(pendingPolicy, forKey: .pendingPolicy)
        try container.encodeIfPresent(pendingCloudOp, forKey: .pendingCloudOp)
        try container.encodeIfPresent(pendingOta, forKey: .pendingOta)
        try container.encode(pendingFactoryReset, forKey: .pendingFactoryReset)
        try container.encodeIfPresent(stagedAdminKeyHex, forKey: .stagedAdminKeyHex)
        try container.encodeIfPresent(phoneId, forKey: .phoneId)
        try container.encodeIfPresent(snapshot, forKey: .snapshot)
        try container.encodeIfPresent(resetGeneration, forKey: .resetGeneration)
        try container.encodeIfPresent(resetBootId, forKey: .resetBootId)
        try container.encodeIfPresent(pendingResetBaseline, forKey: .pendingResetBaseline)
        try container.encodeIfPresent(pendingInstallAck, forKey: .pendingInstallAck)
        try container.encodeIfPresent(localAutoStop, forKey: .localAutoStop)
        try container.encodeIfPresent(lastManualExit, forKey: .lastManualExit)
    }
}

public struct BoardKeyStore: Sendable {
    public static let fileName = "board-key.json"
    let db: AtomicJSONStore

    public init(layout: StorageLayout) { db = AtomicJSONStore(layout: layout) }

    public func load() throws -> BoardKeyRecord? {
        try db.transaction { try $0.load(BoardKeyRecord.self, from: Self.fileName) }
    }

    public func save(_ record: BoardKeyRecord) throws {
        try db.transaction { try $0.save(record, to: Self.fileName) }
    }

    /// Atomic read-modify-write under the store lock so concurrent metadata updates cannot clobber each other.
    public func update(_ transform: (inout BoardKeyRecord) throws -> Void) throws {
        try db.transaction { files in
            guard var record = try files.load(BoardKeyRecord.self, from: Self.fileName) else {
                throw BoardKeyError(code: .notBound, message: "本机车载板记录不存在，无法保存进度。")
            }
            try transform(&record)
            try files.save(record, to: Self.fileName)
        }
    }

    /// The candidate key, old binding and pending proofs advance together, never via a remove/save gap.
    public func replace(_ previous: BoardKeyRecord?, with next: BoardKeyRecord) throws {
        try db.transaction { files in
            guard try files.load(BoardKeyRecord.self, from: Self.fileName) == previous else {
                throw BoardKeyError(code: .busy, message: "本机绑定记录已变化，请重新连接。")
            }
            try files.save(next, to: Self.fileName)
        }
    }

    public func remove() throws {
        try db.transaction { try $0.remove(Self.fileName) }
    }
}

// MARK: - Transport abstraction (CoreBluetooth in the App, mock in tests)

/// The wire bytes and reply identity are generated together, never decoded back out of a request.
public struct BoardCommand: Sendable {
    public let id: Int
    public let name: String
    public let bytes: Data

    init(_ name: String, _ params: [String: Any]?) throws {
        id = BoardRequestID.next()
        self.name = name
        var body: [String: Any] = ["id": id, "version": 1, "cmd": name]
        if let params { body["params"] = params }
        bytes = try JSONSerialization.data(withJSONObject: body)
    }
}

public protocol BoardConnection: Sendable {
    func open() async throws
    func close() async
    func closeForVerification() async -> Bool
    func perform(_ command: BoardCommand) async throws -> BoardReplyEnvelope
    func writeFrame(_ frame: Data, context: BoardFrameContext) async throws -> BoardReplyEnvelope
    /// Maximum ATT write bytes (peripheral.maximumWriteValueLength(for: .withResponse)).
    var maxWriteLength: Int { get }
    var connectedPeripheralIdentifier: String? { get }
}

public extension BoardConnection {
    // A transport without disconnect evidence cannot authorize manual settlement.
    func closeForVerification() async -> Bool { await close(); return false }
    var maxWriteLength: Int { 244 }
    var connectedPeripheralIdentifier: String? { nil }
}

// MARK: - Transaction hooks

public struct BoardCloudHooks: Sendable {
    public var sessionGuard: @Sendable () async -> Bool
    public var reconnect: @Sendable () async throws -> Void
    public var currentTarget: @Sendable () async -> BoardCloudTargetIdentity?
    public var saveMetadata: @Sendable (BoardPendingCloudOp?) async throws -> Void
    public var onStatus: @Sendable (BoardStatus) async -> Void

    public init(
        sessionGuard: @escaping @Sendable () async -> Bool,
        reconnect: @escaping @Sendable () async throws -> Void,
        currentTarget: @escaping @Sendable () async -> BoardCloudTargetIdentity?,
        saveMetadata: @escaping @Sendable (BoardPendingCloudOp?) async throws -> Void,
        onStatus: @escaping @Sendable (BoardStatus) async -> Void = { _ in }
    ) {
        self.sessionGuard = sessionGuard
        self.reconnect = reconnect
        self.currentTarget = currentTarget
        self.saveMetadata = saveMetadata
        self.onStatus = onStatus
    }
}

public enum BoardOtaUploadResult: Equatable, Sendable {
    case rebootScheduled
    case endReceiptUncertain
}

// MARK: - Service (JSON-RPC mapping of docs/gatt-contract.md v1)

public enum BoardManagementMode: Sendable, Equatable {
    case bonded, legacy, needsLegacyBinding
}

/// Shared by copies of a service. Reconnect uses the caller's first targeted status,
/// not an extra status request or a cached snapshot from the previous link.
private actor ManagementReadback {
    private var mode: BoardManagementMode?
    private var boardId: String?
    private var phoneId: String?
    // The controller subscribes after initial persistence. During pair maintenance
    // the board only accepts status and cancellation, so defer to the next usable read.
    private enum Subscription { case initial, pending, handled }
    private var subscription: Subscription = .initial

    func begin(_ mode: BoardManagementMode, record: BoardKeyRecord?, reconnecting: Bool) {
        self.mode = mode
        boardId = record?.boardId
        let rePair = record?.pendingFactoryReset == true || record?.pendingOta?.firstInstall == true
        phoneId = rePair ? nil : record?.phoneId
        subscription = reconnecting ? .pending : .initial
    }

    func verify(_ status: BoardStatus) throws -> Bool {
        guard let mode else { return false }
        if mode == .bonded || subscription == .pending {
            guard let id = status.boardId, !id.isEmpty, boardId == nil || id == boardId else {
                throw BoardKeyError(code: .invalid, message: "连接的不是原车载板，已保留本机记录。")
            }
            if mode == .bonded || status.caps == 3 {
                guard let phone = status.currentDevice, !phone.id.isEmpty, phone.id == status.slotDeviceId,
                      phone.connected, phone.enabled, !phone.blocked,
                      phoneId == nil || phone.id == phoneId else {
                    throw BoardKeyError(code: .invalid, message: "未能核对当前手机，已保留本机记录。")
                }
                phoneId = phone.id
            }
            boardId = id
        }
        if status.caps == 3, status.maintenance == .pair, subscription != .handled {
            subscription = .pending
            return false
        }
        defer { subscription = .handled }
        return subscription == .pending && status.caps == 3
    }
}

public struct BoardKeyService: Sendable {
    public let link: any BoardConnection
    private let readback = ManagementReadback()
    private let now: @Sendable () -> Int64

    public init(
        link: any BoardConnection,
        now: @escaping @Sendable () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }
    ) {
        self.link = link
        self.now = now
    }

    public func open() async throws { try await link.open() }
    public func close() async { await link.close() }

    public func bindAdminKey(_ keyHex: String) async throws {
        guard BoardKeyAuth.isHex(keyHex, count: 64) else {
            throw BoardKeyError(code: .invalid, message: "管理密钥格式不正确。")
        }
        _ = try await request("setAdminKey", ["key": keyHex])
    }

    public func beginManagement(record: BoardKeyRecord?, reconnecting: Bool = false) async throws -> BoardManagementMode {
        let data = try await request("hello")
        guard let fields = BoardJSON.dict(data) else { throw BoardKeyError(code: .transport) }
        let mode: BoardManagementMode
        if fields.keys.contains("managementMode") {
            guard fields["managementMode"] as? String == "bonded", !fields.keys.contains("nonce") else {
                throw BoardKeyError(code: .transport, message: "无法识别车载板管理协议。")
            }
            mode = .bonded
        } else {
            guard let nonce = fields["nonce"] as? String, BoardKeyAuth.isHex(nonce, count: 32) else {
                throw BoardKeyError(code: .transport, message: "旧板握手回复无效。")
            }
            guard let key = record?.stagedAdminKeyHex ?? record?.adminKeyHex, !key.isEmpty else {
                return .needsLegacyBinding
            }
            guard let mac = BoardKeyAuth.authenticationMAC(adminKeyHex: key, nonceHex: nonce) else {
                throw BoardKeyError(code: .invalid, message: "旧板管理密钥记录损坏，已保留本机记录。")
            }
            do {
                _ = try await request("auth", ["mac": mac])
            } catch let failure as BoardKeyError where failure.isBoardErrorReply &&
                    (failure.code == .authRequired || failure.code == .notBound) {
                return .needsLegacyBinding
            }
            mode = .legacy
        }
        await readback.begin(mode, record: record, reconnecting: reconnecting)
        return mode
    }

    public func subscribeEventsWithRetry() async throws {
        do { try await subscribeEvents(true) }
        catch {
            try Task.checkCancellation()
            try await subscribeEvents(true)
        }
    }

    // MARK: Generic request (strict id/cmd/ok validation; never auto-retried)

    func request(_ command: String, _ params: [String: Any]? = nil) async throws -> Any? {
        let request = try BoardCommand(command, params)
        let reply = try await link.perform(request)
        return try reply.validatedData(expectedId: request.id, expectedCmd: command)
    }

    /// Runs best-effort cleanup in a fresh Task so caller cancellation does not suppress cloud.abort / ota.abort.
    private func bestEffort(_ command: String, _ params: [String: Any]? = nil) async {
        guard let request = try? BoardCommand(command, params) else { return }
        await Task { [link] in
            guard let reply = try? await link.perform(request) else { return }
            _ = try? reply.validatedData(expectedId: request.id, expectedCmd: command)
        }.value
    }

    // MARK: Status / config / policy

    /// Ordinary query carries no target info. expectedVin/expectedAccountId are only for board-local target comparison
    /// and are never placed in error messages, logs or diagnostic exports.
    public func status(expectedVin: String? = nil, expectedAccountId: String? = nil) async throws -> BoardStatus {
        var params: [String: Any] = [:]
        if let expectedVin, !expectedVin.isEmpty { params["expectedVin"] = expectedVin }
        if let expectedAccountId, !expectedAccountId.isEmpty { params["expectedAccountId"] = expectedAccountId }
        let data = try await request("status.get", params.isEmpty ? nil : params)
        guard let status = BoardJSON.status(data) else {
            throw BoardKeyError(code: .transport, message: "板端状态返回无法解析。")
        }
        let subscribe = try await readback.verify(status)
        if subscribe { try await subscribeEventsWithRetry() }
        return status
    }

    public func config() async throws -> BoardConfig {
        let data = try await request("config.get")
        guard let config = BoardJSON.config(data) else {
            throw BoardKeyError(code: .transport, message: "板端配置返回无法解析。")
        }
        return config
    }

    public func setConfig(_ config: BoardConfig, expectedRev: Int) async throws -> BoardConfig {
        guard config.isValid else {
            throw BoardKeyError(code: .invalid, message: "解锁距离不能比闭锁距离更远。")
        }
        guard BoardJSON.revision(expectedRev) != nil else { throw BoardKeyError(code: .invalid) }
        let data = try await request("config.set", [
            "unlockDistance": config.unlockDistance.rawValue,
            "lockDistance": config.lockDistance.rawValue,
            "expectedRev": expectedRev,
        ])
        guard let parsed = BoardJSON.config(data), parsed == config,
              let rev = BoardJSON.revision(BoardJSON.dict(data)?["configRev"]), rev > expectedRev else {
            throw BoardKeyError(code: .transport, message: "无法确认设备已保存新的距离设置，请刷新核对。")
        }
        return parsed
    }

    public func pairAdd() async throws -> BoardPairWindow {
        let data = try await request("pair.add", [:])
        guard let d = BoardJSON.dict(data), let remaining = BoardJSON.revision(d["remainingMs"]),
              (1...120_000).contains(remaining) else {
            throw BoardKeyError(code: .transport, message: "添加手机结果待核对。请勿重复开启交接。")
        }
        return BoardPairWindow(remainingMs: remaining, expiresAtMs: BoardJSON.int64(d["expiresAtMs"]),
                               receivedAtMs: now(), requestedSeconds: 120)
    }

    public func pairStop() async throws {
        _ = try await request("pair.stop")
    }

    // MARK: Bound phones

    public func devices() async throws -> [BoardBoundDevice] {
        let data = try await request("devices.list")
        let page = BoardJSON.dict(data)
        guard page?["hasMore"] == nil || BoardJSON.strictBool(page?["hasMore"]) == false,
              page?["gap"] == nil || BoardJSON.strictBool(page?["gap"]) == false,
              let devices = BoardJSON.devices(data), devices.count <= 12 else {
            throw BoardKeyError(code: .transport, message: "板端设备列表返回无法解析。")
        }
        return devices
    }

    public func updateDevice(_ patch: BoardDevicePatch) async throws -> BoardBoundDevice {
        guard !patch.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              patch.expectedDeviceRev > 0, BoardJSON.revision(patch.expectedDeviceRev) != nil,
              BoardJSON.revision(patch.expectedCloudRev) != nil else {
            throw BoardKeyError(code: .invalid, message: "手机标识或版本无效，请刷新后重试。")
        }
        var params: [String: Any] = [
            "id": patch.id, "expectedDeviceRev": patch.expectedDeviceRev, "expectedCloudRev": patch.expectedCloudRev,
        ]
        let label = patch.label?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (label, patch.enabled, patch.autoEnabled) {
        case (let label?, nil, nil):
            if let error = BoardDeviceLabel.validationError(for: label) {
                throw BoardKeyError(code: .invalid, message: error)
            }
            params["label"] = label
        case (nil, let enabled?, nil): params["enabled"] = enabled
        case (nil, nil, let autoEnabled?): params["autoEnabled"] = autoEnabled
        default:
            throw BoardKeyError(code: .invalid, message: "每次只能修改一项手机设置。")
        }
        // Never transmit account or vehicle identifiers for a rename or an off switch.
        if patch.enabled == true || patch.autoEnabled == true {
            guard let vin = patch.expectedVin, !vin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let account = patch.expectedAccountId, !account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw BoardKeyError(code: .invalid, message: "开启前必须核对当前车辆和账号。")
            }
            params["expectedVin"] = vin
            params["expectedAccountId"] = account
        }
        let data = try await request("devices.update", params)
        guard let device = BoardJSON.device(data), device.permissionsKnown, device.id == patch.id,
              device.deviceRev > patch.expectedDeviceRev,
              label == nil || label == device.label,
              patch.enabled == nil || patch.enabled == device.enabled,
              patch.enabled == nil || !device.autoEnabled,
              patch.autoEnabled == nil || patch.autoEnabled == device.autoEnabled else {
            throw BoardKeyError(code: .transport, message: "无法确认设备已更新手机设置，请刷新核对。")
        }
        return device
    }

    public func kick(id: String) async throws {
        _ = try await request("devices.kick", ["id": id])
    }

    public func forget(id: String, expectedDeviceRev: Int, expectedCloudRev: Int) async throws {
        guard !id.isEmpty, expectedDeviceRev > 0, expectedCloudRev >= 0 else { throw BoardKeyError(code: .invalid) }
        _ = try await request("devices.forget", [
            "id": id, "expectedDeviceRev": expectedDeviceRev, "expectedCloudRev": expectedCloudRev,
        ])
    }

    // MARK: Verified cloud transactions (caps 3 writes; older pending records are read-only)

    private func preflightModernBoard(
        expectedBoardId: String?, expectedBaseRev: Int?,
        expectedVin: String? = nil, expectedAccountId: String? = nil
    ) async throws -> BoardStatus {
        let pre = try await status(expectedVin: expectedVin, expectedAccountId: expectedAccountId)
        guard pre.caps == 3 else {
            throw BoardKeyError(code: .unsupported, message: "旧固件仅支持查看，不能更改车辆配置。")
        }
        guard let boardId = pre.boardId, !boardId.isEmpty else {
            throw BoardKeyError(code: .transport, message: "无法确认设备身份，未开始写入。")
        }
        if let expectedBoardId, expectedBoardId != boardId {
            throw BoardKeyError(code: .invalid, message: "当前连接的板标识与确认时不一致，已拒绝写入。")
        }
        guard pre.maintenance == .normal else {
            throw BoardKeyError(code: .busy, message: "板端当前处于维护状态（\(pre.maintenance?.title ?? "未知")），不能开始配置写入。")
        }
        guard pre.storageState == .ok else {
            throw BoardKeyError(code: .storage, message: "板端存储状态非正常，拒绝开始配置写入。")
        }
        guard pre.hasCompletePolicy, let cloudRev = pre.cloudRev else {
            throw BoardKeyError(code: .transport, message: "无法确认当前配置版本，未开始写入。")
        }
        if let expectedBaseRev, cloudRev != expectedBaseRev {
            throw BoardKeyError(code: .busy, message: "设备上的车辆配置已改变，请刷新后重新确认。")
        }
        guard pre.hasCompletePolicy else { throw BoardKeyError(code: .unsupported, message: "设备状态不完整，不能更改车辆配置。") }
        return pre
    }

    public func provisionVerified(
        provision: BoardCloudProvision,
        target: BoardCloudTargetIdentity,
        batchId: String = UUID().uuidString,
        expectedBoardId: String? = nil,
        expectedBaseRev: Int? = nil,
        hooks: BoardCloudHooks
    ) async throws -> BoardCloudWriteOutcome {
        guard UUID(uuidString: batchId) != nil else {
            throw BoardKeyError(code: .invalid, message: "batchId 必须是 UUID 字符串。")
        }
        if let structural = provision.structuralError() {
            throw BoardKeyError(code: .invalid, message: structural)
        }
        guard provision.fields["vin"] == target.vin, provision.fields["ssoId"] == target.accountId else {
            throw BoardKeyError(code: .invalid, message: "凭据字段与目标车辆/账号不一致，已拒绝写入。")
        }
        guard await hooks.sessionGuard() else {
            throw BoardKeyError(code: .cancelled, message: "当前账号、车辆或会话版本已变化，未开始写入。")
        }
        let pre = try await preflightModernBoard(
            expectedBoardId: expectedBoardId, expectedBaseRev: expectedBaseRev,
            expectedVin: target.vin, expectedAccountId: target.accountId
        )
        guard let baseRev = pre.cloudRev, let boardId = pre.boardId else {
            throw BoardKeyError(code: .transport, message: "缺少基准代次或板标识。")
        }
        var metadata = BoardPendingCloudOp(
            batchId: batchId, baseRev: baseRev, kind: .commit, boardId: boardId,
            targetDigest: target.digest, previousProvisioned: pre.cloudProvisioned,
            commitSent: false, createdAtMs: now(),
            targetChanged: !(pre.cloudProvisioned && pre.targetMatch == .match)
        )

        metadata.captureBaseline(pre)
        try Task.checkCancellation()
        try await hooks.saveMetadata(metadata)
        do {
            try Task.checkCancellation()
            let beginReply = try await request("cloud.begin", ["batchId": batchId, "baseRev": baseRev])
            if let d = BoardJSON.dict(beginReply) {
                if let echoedBatch = BoardJSON.string(d["batchId"]), echoedBatch != batchId {
                    throw BoardKeyError(code: .transport, message: "cloud.begin 回包 batchId 不匹配。")
                }
                if let echoedRev = BoardJSON.int(d["baseRev"]), echoedRev != baseRev {
                    throw BoardKeyError(code: .transport, message: "cloud.begin 回包 baseRev 不匹配。")
                }
            }

            for name in BoardCloudProvision.fieldOrder {
                guard let raw = provision.fields[name], !raw.isEmpty else { continue }
                try Task.checkCancellation()
                let bytes = Array(raw.utf8)
                guard bytes.count > 0, bytes.count <= 16_384 else {
                    throw BoardKeyError(code: .invalid, message: "字段长度异常，已中止写入。")
                }
                let fbReply = try await request("cloud.fieldBegin", ["name": name, "total": bytes.count, "batchId": batchId])
                if let d = BoardJSON.dict(fbReply) {
                    if let echoedBatch = BoardJSON.string(d["batchId"]), echoedBatch != batchId {
                        throw BoardKeyError(code: .transport, message: "cloud.fieldBegin 回包 batchId 不匹配。")
                    }
                    if let echoedName = BoardJSON.string(d["name"]), echoedName != name {
                        throw BoardKeyError(code: .transport, message: "cloud.fieldBegin 回包字段名不匹配。")
                    }
                }

                let step = min(BoardFirmwareImage.chunkSize, link.maxWriteLength - 10)
                guard step >= 1 else {
                    throw BoardKeyError(code: .transport, message: "蓝牙单次写入长度不足，无法承载 10 字节帧头与数据。")
                }
                var offset = 0
                while offset < bytes.count {
                    try Task.checkCancellation()
                    let length = min(step, bytes.count - offset)
                    let payload = Data(bytes[offset..<(offset + length)])
                    let frame = BoardFirmwareOta.frame(offset: offset, payload: payload)
                    let context = BoardFrameContext.cloudField(batchId: batchId, name: name, expectedReceived: offset + length)
                    let reply = try await link.writeFrame(frame, context: context)
                    let ack = try reply.frameData(expectedCmd: context.replyCmd)
                    guard BoardJSON.int(ack["received"]) == context.expectedReceived else {
                        throw BoardKeyError(code: .transport, message: "凭据分片确认字节数不连续（字段 \(name)）。")
                    }
                    guard BoardJSON.string(ack["batchId"]) == batchId else {
                        throw BoardKeyError(code: .transport, message: "凭据分片确认 batchId 与当前批次不符。")
                    }
                    guard BoardJSON.string(ack["name"]) == name else {
                        throw BoardKeyError(code: .transport, message: "凭据分片确认字段名与当前字段不符。")
                    }
                    offset += length
                }
            }
        } catch {
            await bestEffort("cloud.abort", ["batchId": batchId])
            if let check = try? await status(), metadata.matchesOriginalState(check) {
                do { try await hooks.saveMetadata(nil) }
                catch { return .pendingVerification("无法保存核对结果，请重新连接。") }
                await hooks.onStatus(check)
                return .oldConfigRetained("提交前中止且读回确认基准代次未变、存储正常")
            }
            return .abortedBeforeCommit((error as? BoardKeyError)?.message ?? "传输已取消或中断。")
        }

        // Pre-commit identity guard: account, vehicle, identityEpoch and sessionRevision must be unchanged.
        guard !Task.isCancelled, await hooks.sessionGuard() else {
            await bestEffort("cloud.abort", ["batchId": batchId])
            do { try await hooks.saveMetadata(nil) }
            catch { return .pendingVerification("本机进度未能保存，请重新连接后核对。") }
            return .abortedBeforeCommit("账号、车辆或登录状态已改变，请重新确认。")
        }

        // Write-ahead: persist commitSent=true BEFORE cloud.commit so any post-send loss is reconciled read-only.
        metadata.commitSent = true
        do {
            try await hooks.saveMetadata(metadata)
        } catch {
            await bestEffort("cloud.abort", ["batchId": batchId])
            do { try await hooks.saveMetadata(nil) }
            catch { return .pendingVerification("本机进度未能保存，请重新连接后核对。") }
            return .abortedBeforeCommit("无法保存操作进度，请检查本机存储。")
        }

        return await sendCloudOnce(metadata, hooks: hooks)
    }

    public func clearCloudVerified(
        batchId: String = UUID().uuidString,
        expectedBoardId: String? = nil,
        expectedBaseRev: Int? = nil,
        hooks: BoardCloudHooks
    ) async throws -> BoardCloudWriteOutcome {
        guard UUID(uuidString: batchId) != nil else {
            throw BoardKeyError(code: .invalid, message: "batchId 必须是 UUID 字符串。")
        }
        guard await hooks.sessionGuard() else {
            throw BoardKeyError(code: .cancelled, message: "当前会话身份已变化，未开始清除。")
        }
        let pre = try await preflightModernBoard(expectedBoardId: expectedBoardId, expectedBaseRev: expectedBaseRev)
        guard let baseRev = pre.cloudRev, let boardId = pre.boardId else {
            throw BoardKeyError(code: .transport, message: "缺少基准代次或板标识。")
        }
        var metadata = BoardPendingCloudOp(
            batchId: batchId, baseRev: baseRev, kind: .clear, boardId: boardId,
            targetDigest: (await hooks.currentTarget())?.digest ?? "clear",
            previousProvisioned: pre.cloudProvisioned, commitSent: true, createdAtMs: now(),
            targetChanged: true
        )
        // Persist before sending the single-shot clear so lost replies reconcile read-only.
        metadata.captureBaseline(pre)
        try await hooks.saveMetadata(metadata)
        return await sendCloudOnce(metadata, hooks: hooks)
    }

    /// Both operations are journaled before this point. A missing receipt never authorizes replay.
    private func sendCloudOnce(_ metadata: BoardPendingCloudOp, hooks: BoardCloudHooks) async -> BoardCloudWriteOutcome {
        let committing = metadata.kind == .commit
        guard !Task.isCancelled, await hooks.sessionGuard() else {
            if committing { await bestEffort("cloud.abort", ["batchId": metadata.batchId]) }
            do { try await hooks.saveMetadata(nil) }
            catch { return .pendingVerification("本机进度未能保存，请重新连接后核对。") }
            return .abortedBeforeCommit("账号或车辆已变化，请重新确认。")
        }
        let explicitlyRejected: Bool
        do {
            let reply = try await request(committing ? "cloud.commit" : "cloud.clear", [
                "batchId": metadata.batchId, "baseRev": metadata.baseRev,
            ])
            explicitlyRejected = BoardJSON.bool(BoardJSON.dict(reply)?[committing ? "provisioned" : "cleared"]) == false
        } catch {
            explicitlyRejected = (error as? BoardKeyError)?.isBoardErrorReply == true
        }
        return await reconcileCloud(metadata: metadata, explicitlyRejected: explicitlyRejected, hooks: hooks)
    }

    /// Read-only reconciliation of a pending or just-sent cloud op: only reconnect + status.get, never rewrite.
    public func reconcileCloud(
        metadata: BoardPendingCloudOp,
        explicitlyRejected: Bool = false,
        hooks: BoardCloudHooks,
        initialRead: (status: BoardStatus, comparedTo: BoardCloudTargetIdentity?)? = nil
    ) async -> BoardCloudWriteOutcome {
        let targetNow = await hooks.currentTarget()
        let targetlessClear = metadata.kind == .clear && metadata.targetDigest == "clear"
        let expected: BoardCloudTargetIdentity?
        if targetlessClear {
            expected = nil
        } else if let targetNow, targetNow.digest == metadata.targetDigest {
            expected = targetNow
        } else {
            return .targetMismatch("登录状态或车辆已改变，请重新核对写入结果。")
        }
        var readStatus: BoardStatus?
        // Reuse only the just-authenticated connection's read, never a UI snapshot from an earlier session.
        if let initialRead, initialRead.status.boardId == metadata.boardId,
           targetlessClear || initialRead.comparedTo == expected {
            readStatus = initialRead.status
        } else {
            for attempt in 0..<2 {
                do {
                    let fresh = try await status(expectedVin: expected?.vin, expectedAccountId: expected?.accountId)
                    readStatus = fresh
                    if fresh.boardId == metadata.boardId { await hooks.onStatus(fresh) }
                    break
                } catch {
                    guard attempt == 0, !Task.isCancelled else { break }
                    do { try await hooks.reconnect() } catch { break }
                }
            }
        }
        guard let s = readStatus else {
            return .pendingVerification("暂时无法读取设备状态，请重新连接后核对。")
        }

        guard metadata.initGeneration == nil || (s.initialized && metadata.initGeneration == s.initGeneration),
              metadata.phoneId == nil || metadata.phoneId == s.slotDeviceId else {
            return .pendingVerification("设备初始化代次或管理手机不符，请重新连接原设备。")
        }
        guard s.maintenance == .normal else {
            return .pendingVerification("设备仍在维护，请稍后重新核对。")
        }
        let outcome: BoardCloudWriteOutcome
        switch metadata.kind {
        case .commit:
            let rechecked = await hooks.currentTarget()
            outcome = BoardCloudReconciler.evaluateCommit(
                status: s, metadata: metadata, currentTarget: rechecked, explicitlyRejected: explicitlyRejected
            )
        case .clear:
            let rechecked = await hooks.currentTarget()
            outcome = BoardCloudReconciler.evaluateClear(
                status: s, metadata: metadata,
                currentTarget: targetlessClear ? nil : rechecked,
                explicitlyRejected: explicitlyRejected
            )
        }

        switch outcome {
        case .committed, .cleared, .oldConfigRetained:
            do { try await hooks.saveMetadata(nil) }
            catch { return .pendingVerification("本机进度未能保存，请重新连接后核对。") }
        case .targetMismatch:
            // 本地目标切换或板端目标不一致都不构成“已确证结果”：保留写前记录，
            // 由用户切回原目标只读核对，或人工核实后显式清除，避免静默丢失未决写入证据。
            break
        case .abortedBeforeCommit, .pendingVerification:
            break // Keep metadata for later read-only verification.
        }
        return outcome
    }

    // MARK: Flow, events and diagnostics

    private func expectEmpty(_ name: String, _ params: [String: Any]) async throws {
        let result = try await request(name, params)
        guard BoardJSON.dict(result)?.isEmpty == true else { throw BoardKeyError(code: .transport) }
    }

    public func acknowledgeInstall(attemptId: String, initGeneration: Int) async throws {
        guard !attemptId.isEmpty, initGeneration > 0 else { throw BoardKeyError(code: .invalid) }
        try await expectEmpty("install.ack", ["attemptId": attemptId, "initGeneration": initGeneration])
    }

    /// Controller callers use their identity-guarded home read for verification.
    public func acknowledgeQuotaTrip() async throws {
        _ = try await request("flow.ackTrip")
    }

    /// Use this same readback for both confirmation and the displayed state.
    public func acknowledgeQuota(expectedVin: String? = nil, expectedAccountId: String? = nil) async throws -> BoardStatus {
        try await acknowledgeQuotaTrip()
        return try await status(expectedVin: expectedVin, expectedAccountId: expectedAccountId)
    }

    public func subscribeEvents(_ enabled: Bool) async throws {
        _ = try await request("event.subscribe", ["enabled": enabled])
    }

    public func setProxTrace(perMs: Int) async throws {
        guard perMs == 0 || perMs == 1000 else {
            throw BoardKeyError(code: .invalid, message: "prox.trace 周期仅支持 1000ms 或 0（关闭）。")
        }
        let data = try await request("prox.trace", ["perMs": perMs])
        guard let d = BoardJSON.dict(data), BoardJSON.int(d["perMs"]) == perMs else {
            throw BoardKeyError(code: .transport, message: "prox.trace 回包周期与请求不一致。")
        }
    }

    /// New forward/backward page API: beforeSeq is exclusive, limit 1..50, items ascending by seq.
    public func logPage(
        beforeSeq: UInt64? = nil, snapshotSeq: UInt64? = nil,
        bootId: String? = nil, limit: Int = 50
    ) async throws -> BoardLogPage {
        let bounded = min(50, max(1, limit))
        var params: [String: Any] = ["limit": bounded]
        if let beforeSeq {
            guard let value = Int(exactly: beforeSeq) else { throw BoardKeyError(code: .invalid) }
            params["beforeSeq"] = value
        }
        if let snapshotSeq {
            guard let value = Int(exactly: snapshotSeq) else { throw BoardKeyError(code: .invalid) }
            params["snapshotSeq"] = value
        }
        if let bootId, !bootId.isEmpty { params["bootId"] = bootId }
        let data = try await request("log.list", params)
        guard let page = BoardJSON.logs(data) else {
            throw BoardKeyError(code: .transport, message: "板端日志返回无法解析。")
        }
        return page
    }

    /// Legacy log read for caps<2 boards (board only returns latest 50).
    public func logs(sinceSeq: UInt64, limit: Int = 50) async throws -> BoardLogPage {
        let bounded = min(50, max(1, limit))
        guard let since = Int(exactly: sinceSeq) else { throw BoardKeyError(code: .invalid) }
        let data = try await request("log.list", ["sinceSeq": since, "limit": bounded])
        guard var page = BoardJSON.logs(data) else {
            throw BoardKeyError(code: .transport, message: "板端日志返回无法解析。")
        }
        page = BoardLogPage(items: page.items, nextSeq: page.nextSeq, isLegacy: true)
        return page
    }

    public func factoryReset() async throws {
        let data = try await request("factoryReset", ["confirm": true])
        if let d = BoardJSON.dict(data) {
            for key in ["complete", "ok", "storageOk", "bondsCleared", "cleared"] {
                if let value = BoardJSON.bool(d[key]), value == false {
                    throw BoardKeyError(code: .storage, message: "板端恢复出厂部分项目未成功（\(key)=false），已保留本机记录。")
                }
            }
        }
    }

    // MARK: Firmware update (BLE only, caller checks the authenticated upgrade baseline)

    public func beginOta(image: BoardFirmwareImage, attemptId: String) async throws -> Int {
        guard image.project == "gwmkey_c3", !image.data.isEmpty, image.data.count <= BoardFirmwareImage.maxImageBytes,
              BoardKeyAuth.isHex(image.buildId, count: 64) else { throw BoardKeyError(code: .otaBadImage) }
        guard UUID(uuidString: attemptId) != nil else {
            throw BoardKeyError(code: .invalid, message: "attemptId 必须是 UUID 字符串。")
        }
        let params: [String: Any] = [
            "size": image.data.count, "sha256": image.sha256Hex, "version": image.version,
            "attemptId": attemptId, "targetBuildId": image.buildId,
        ]
        let data = try await request("ota.begin", params)
        let boardMaxChunk = max(1, BoardJSON.int(BoardJSON.dict(data)?["maxChunk"]) ?? BoardFirmwareImage.chunkSize)
        let limit = min(BoardFirmwareImage.chunkSize, link.maxWriteLength - 10, boardMaxChunk)
        guard limit >= 1 else {
            throw BoardKeyError(code: .transport, message: "蓝牙可用写入长度不足以承载 OTA 帧头。")
        }
        return limit
    }

    /// Uploads chunks with strict ack checks, then calls ota.end {attemptId}.
    /// Never reports .done here: after ota.end the only state is .waitingRestart.
    /// Explicit board rejection of ota.end aborts & throws; transport/receipt loss of ota.end returns .endReceiptUncertain
    /// and NEVER sends ota.abort after boot switch was committed.
    public func uploadFirmware(
        image: BoardFirmwareImage,
        attemptId: String = UUID().uuidString,
        progress: @Sendable (BoardOtaProgress) async -> Void,
        shouldContinue: @escaping @Sendable () async -> Bool = { !Task.isCancelled },
        beforeEnd: @Sendable () async throws -> Void = {}
    ) async throws -> BoardOtaUploadResult {
        guard !Task.isCancelled, await shouldContinue() else { throw BoardKeyError(code: .cancelled) }
        let chunkLimit = try await beginOta(image: image, attemptId: attemptId)
        var endAttempted = false
        let total = image.data.count
        do {
            var offset = 0
            while offset < total {
                guard !Task.isCancelled, await shouldContinue() else {
                    throw BoardKeyError(code: .cancelled, message: "固件上传已取消。")
                }
                let length = min(chunkLimit, total - offset)
                guard let payload = BoardFirmwareOta.slice(image.data, offset: offset, count: length) else {
                    throw BoardKeyError(code: .otaBadImage, message: "镜像切片读取失败。")
                }
                let frame = BoardFirmwareOta.frame(offset: offset, payload: payload)
                let context = BoardFrameContext.otaChunk(attemptId: attemptId, expectedReceived: offset + length)
                let reply = try await link.writeFrame(frame, context: context)
                let ack = try reply.frameData(expectedCmd: context.replyCmd)
                guard BoardJSON.int(ack["received"]) == context.expectedReceived else {
                    throw BoardKeyError(code: .otaBadImage, message: "OTA 分片确认字节数不连续。")
                }
                guard BoardJSON.string(ack["attemptId"]) == attemptId else {
                    throw BoardKeyError(code: .otaBadImage, message: "OTA 分片确认 attemptId 与当前升级不一致。")
                }
                offset += length
                await progress(BoardOtaProgress(phase: .uploading, sentBytes: offset, totalBytes: total))
            }
            await progress(BoardOtaProgress(phase: .verifying, sentBytes: total, totalBytes: total))
            // Persist otaEndSent=true before committing boot switch.
            try await beforeEnd()
            endAttempted = true
            let rebootFlag = try await endOta(attemptId: attemptId)
            await progress(BoardOtaProgress(phase: .waitingRestart, sentBytes: total, totalBytes: total))
            return rebootFlag ? .rebootScheduled : .endReceiptUncertain
        } catch {
            if !endAttempted {
                // Not committed to boot switch: safe to request OTA abort from board.
                await bestEffort("ota.abort", ["attemptId": attemptId])
                throw error
            }
            if (error as? BoardKeyError)?.isBoardErrorReply == true {
                // Board explicitly rejected ota.end (e.g. otaBadImage) and did not switch boot partition.
                await bestEffort("ota.abort", ["attemptId": attemptId])
                throw error
            }
            // Link dropped / timeout / cancel around ota.end: do not abort, caller must reconcile read-only.
            await progress(BoardOtaProgress(phase: .waitingRestart, sentBytes: total, totalBytes: total))
            return .endReceiptUncertain
        }
    }

    private func endOta(attemptId: String) async throws -> Bool {
        let data = try await request("ota.end", ["attemptId": attemptId])
        return BoardJSON.bool(BoardJSON.dict(data)?["reboot"]) ?? false
    }

    /// Reconnect + read-only status.get loop applying BoardOtaVerifier. Never re-uploads.
    public func verifyOtaAfterRestart(
        metadata: BoardPendingOta,
        reconnect: @escaping @Sendable () async throws -> Void,
        shouldContinue: @escaping @Sendable () async -> Bool = { true },
        onStatus: @escaping @Sendable (BoardStatus) async -> Void = { _ in },
        maxAttempts: Int = 8,
        intervalNanoseconds: UInt64 = 2_000_000_000,
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        expectedVin: String? = nil,
        expectedAccountId: String? = nil
    ) async -> BoardOtaCheckResult {
        let attempts = max(1, maxAttempts)
        var lastResult: BoardOtaCheckResult = .pendingVerification("尚未完成重连核对")
        for attempt in 0..<attempts {
            guard !Task.isCancelled, await shouldContinue() else {
                return .pendingVerification("已停止等待，请稍后核对升级结果。")
            }
            do {
                let s = try await status(expectedVin: expectedVin, expectedAccountId: expectedAccountId)
                await onStatus(s)
                let result = BoardOtaVerifier.evaluate(status: s, metadata: metadata)
                lastResult = result
                var retry = false
                switch result {
                case .stillStarting:
                    retry = true
                case .pendingVerification where s.bootId == metadata.preBootId:
                    // Board has not rebooted yet right after ota.end — wait briefly and read again.
                    retry = true
                case .confirmed, .rolledBack, .failed, .manualVerification, .pendingVerification:
                    retry = false
                }
                if !retry { return result }
            } catch {
                // Board link dropped during reboot: reconnect before next status read.
                do {
                    try await reconnect()
                } catch {
                    return .pendingVerification("重连车载板失败，请重新连接后核对升级结果，不会重新上传。")
                }
            }
            if attempt < attempts - 1 {
                // Reconnect if link may have dropped since last successful read; status() failure above already reconnected.
                _ = try? await sleep(intervalNanoseconds)
            }
        }
        if case .stillStarting(let detail) = lastResult {
            return .pendingVerification("首启自检在限定时间内未完成：\(detail)")
        }
        return lastResult
    }
}
