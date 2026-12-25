import Foundation
import GWMCore

// MARK: - Local binding record (board-key.json, same store/file protection as SessionFile)

public struct BoardKeyRecord: Codable, Equatable, Sendable {
    public var adminKeyHex: String
    public var peripheralId: String?
    public var label: String
    public var updatedAtMs: Int64
    public var boardId: String?
    /// Non-credential reconciliation metadata only; VIN/account/tokens are never stored here.
    public var pendingCloudOp: BoardPendingCloudOp?
    public var pendingOta: BoardPendingOta?
    public var pendingFactoryReset: Bool

    public init(
        adminKeyHex: String, peripheralId: String? = nil, label: String = "车载蓝牙钥匙",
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
        case pendingCloudOp, pendingOta, pendingFactoryReset
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        adminKeyHex = try container.decode(String.self, forKey: .adminKeyHex)
        peripheralId = try container.decodeIfPresent(String.self, forKey: .peripheralId)
        label = try container.decodeIfPresent(String.self, forKey: .label) ?? "车载蓝牙钥匙"
        updatedAtMs = try container.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
        boardId = try container.decodeIfPresent(String.self, forKey: .boardId)
        pendingCloudOp = try container.decodeIfPresent(BoardPendingCloudOp.self, forKey: .pendingCloudOp)
        pendingOta = try container.decodeIfPresent(BoardPendingOta.self, forKey: .pendingOta)
        pendingFactoryReset = try container.decodeIfPresent(Bool.self, forKey: .pendingFactoryReset) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(adminKeyHex, forKey: .adminKeyHex)
        try container.encodeIfPresent(peripheralId, forKey: .peripheralId)
        try container.encode(label, forKey: .label)
        try container.encode(updatedAtMs, forKey: .updatedAtMs)
        try container.encodeIfPresent(boardId, forKey: .boardId)
        try container.encodeIfPresent(pendingCloudOp, forKey: .pendingCloudOp)
        try container.encodeIfPresent(pendingOta, forKey: .pendingOta)
        try container.encode(pendingFactoryReset, forKey: .pendingFactoryReset)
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
                throw BoardKeyError(code: .notBound, message: "本机板子绑定记录不存在，无法保存进度。")
            }
            try transform(&record)
            try files.save(record, to: Self.fileName)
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
        if let params, !params.isEmpty { body["params"] = params }
        bytes = try JSONSerialization.data(withJSONObject: body)
    }
}

public protocol BoardConnection: Sendable {
    func open() async throws
    func close() async
    func perform(_ command: BoardCommand) async throws -> BoardReplyEnvelope
    func writeFrame(_ frame: Data, context: BoardFrameContext) async throws -> BoardReplyEnvelope
    /// Maximum ATT write bytes (peripheral.maximumWriteValueLength(for: .withResponse)).
    var maxWriteLength: Int { get }
    var connectedPeripheralIdentifier: String? { get }
}

public extension BoardConnection {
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

public struct BoardKeyService: Sendable {
    public let link: any BoardConnection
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

    public func authenticate(adminKeyHex: String) async throws {
        guard BoardKeyAuth.isHex(adminKeyHex, count: 64) else {
            throw BoardKeyError(code: .invalid, message: "本地管理密钥记录损坏，请重新绑定板子。")
        }
        let helloData = try await request("hello")
        let nonce = BoardJSON.string(helloData) ?? BoardJSON.string(BoardJSON.dict(helloData)?["nonce"])
        guard let nonce, let mac = BoardKeyAuth.authenticationMAC(adminKeyHex: adminKeyHex, nonceHex: nonce) else {
            throw BoardKeyError(code: .authRequired)
        }
        _ = try await request("auth", ["mac": mac])
    }

    // MARK: Generic request (strict id/cmd/ok validation; never auto-retried)

    /// Internal (module-visible) for read-only diagnostics extension in this module.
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
        return status
    }

    public func config() async throws -> BoardConfig {
        let data = try await request("config.get")
        guard let config = BoardJSON.config(data) else {
            throw BoardKeyError(code: .transport, message: "板端配置返回无法解析。")
        }
        return config
    }

    public func setConfig(_ config: BoardConfig, expectedRev: Int? = nil) async throws -> BoardConfig {
        if let error = config.validationError() {
            throw BoardKeyError(code: .invalid, message: error)
        }
        var params: [String: Any] = [
            "enterRssi": config.enterRssi, "exitRssi": config.exitRssi,
            "enterHoldS": config.enterHoldS, "exitHoldS": config.exitHoldS,
            "coolDownS": config.coolDownS, "unlockWindowMax": config.unlockWindowMax,
            "hidMode": config.hidMode, "flowSoft": config.flowSoftBytes, "flowHard": config.flowHardBytes,
        ]
        if let expectedRev { params["expectedRev"] = expectedRev }
        let data = try await request("config.set", params)
        // Never substitute request values when the reply lacks a valid config.
        guard let parsed = BoardJSON.config(data) else {
            throw BoardKeyError(code: .transport, message: "板端 config.set 未返回有效配置，不按请求值冒充已保存。")
        }
        return parsed
    }

    public func pairOpen(seconds: Int = 120) async throws -> BoardPairWindow {
        let bounded = min(300, max(30, seconds))
        let data = try await request("pair.open", ["sec": bounded])
        let d = BoardJSON.dict(data)
        let expires = BoardJSON.int64(d?["expiresAtMs"])
        let receivedAt = now()
        let remaining: Int
        if let boardRemaining = BoardJSON.int(d?["remainingMs"]), boardRemaining >= 0 {
            remaining = boardRemaining
        } else if let expires, expires > receivedAt, expires < receivedAt + 3_600_000 {
            // Only use epoch-looking expiresAtMs; legacy uptime-ms expiresAtMs would fail this window check.
            remaining = Int(min(Int64(Int.max), expires - receivedAt))
        } else {
            remaining = bounded * 1000
        }
        return BoardPairWindow(remainingMs: remaining, expiresAtMs: expires, receivedAtMs: receivedAt, requestedSeconds: bounded)
    }

    public func pairStop() async throws {
        _ = try await request("pair.stop")
    }

    // MARK: Bound phones

    public func devices() async throws -> [BoardBoundDevice] {
        let data = try await request("devices.list")
        guard let devices = BoardJSON.devices(data) else {
            throw BoardKeyError(code: .transport, message: "板端设备列表返回无法解析。")
        }
        return devices
    }

    public func updateDevice(_ patch: BoardDevicePatch) async throws -> BoardBoundDevice {
        if let label = patch.label {
            if let error = BoardDeviceLabel.validationError(for: label) {
                throw BoardKeyError(code: .invalid, message: error)
            }
        }
        var params: [String: Any] = ["id": patch.id]
        if let label = patch.label { params["label"] = label }
        if let enabled = patch.enabled { params["enabled"] = enabled }
        if let allowUnlock = patch.allowUnlock { params["allowUnlock"] = allowUnlock }
        if let allowLock = patch.allowLock { params["allowLock"] = allowLock }
        let data = try await request("devices.update", params)
        guard let device = BoardJSON.device(data), device.id == patch.id else {
            throw BoardKeyError(code: .transport, message: "板端设备更新返回无效或 id 不匹配。")
        }
        return device
    }

    public func kick(id: String) async throws {
        _ = try await request("devices.kick", ["id": id])
    }

    public func forget(id: String) async throws {
        _ = try await request("devices.forget", ["id": id])
    }

    // MARK: Verified cloud transactions (new board caps >= 2 only)

    private func preflightModernBoard(
        expectedBoardId: String?, expectedBaseRev: Int?,
        expectedVin: String? = nil, expectedAccountId: String? = nil
    ) async throws -> BoardStatus {
        let pre = try await status(expectedVin: expectedVin, expectedAccountId: expectedAccountId)
        guard pre.isModernBoard else {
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
        guard let cloudRev = pre.cloudRev else {
            throw BoardKeyError(code: .transport, message: "无法确认当前配置版本，未开始写入。")
        }
        if let expectedBaseRev, cloudRev != expectedBaseRev {
            throw BoardKeyError(code: .busy, message: "设备上的车辆配置已改变，请刷新后重新确认。")
        }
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
            commitSent: false, createdAtMs: now()
        )

        // Stage all fields into an empty board staging set; commit is never sent from this do block.
        do {
            try Task.checkCancellation()
            try await hooks.saveMetadata(metadata)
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
            try? await hooks.saveMetadata(nil)
            if let check = try? await status(), check.boardId == boardId, pre.cloudProvisioned, check.cloudProvisioned,
               check.cloudRev == baseRev, check.storageState == .ok, check.lastCommit?.batchId != batchId {
                return .oldConfigRetained("提交前中止且读回确认基准代次未变、存储正常")
            }
            return .abortedBeforeCommit((error as? BoardKeyError)?.message ?? "传输已取消或中断。")
        }

        // Pre-commit identity guard: account, vehicle, identityEpoch and sessionRevision must be unchanged.
        guard !Task.isCancelled, await hooks.sessionGuard() else {
            await bestEffort("cloud.abort", ["batchId": batchId])
            try? await hooks.saveMetadata(nil)
            return .abortedBeforeCommit("账号、车辆或登录状态已改变，请重新确认。")
        }

        // Write-ahead: persist commitSent=true BEFORE cloud.commit so any post-send loss is reconciled read-only.
        metadata.commitSent = true
        do {
            try await hooks.saveMetadata(metadata)
        } catch {
            await bestEffort("cloud.abort", ["batchId": batchId])
            try? await hooks.saveMetadata(nil)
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
        let metadata = BoardPendingCloudOp(
            batchId: batchId, baseRev: baseRev, kind: .clear, boardId: boardId,
            targetDigest: (await hooks.currentTarget())?.digest ?? "clear",
            previousProvisioned: pre.cloudProvisioned, commitSent: true, createdAtMs: now()
        )
        // Persist before sending the single-shot clear so lost replies reconcile read-only.
        try await hooks.saveMetadata(metadata)
        return await sendCloudOnce(metadata, hooks: hooks)
    }

    /// Both operations are journaled before this point. A missing receipt never authorizes replay.
    private func sendCloudOnce(_ metadata: BoardPendingCloudOp, hooks: BoardCloudHooks) async -> BoardCloudWriteOutcome {
        let committing = metadata.kind == .commit
        guard !Task.isCancelled, await hooks.sessionGuard() else {
            if committing { await bestEffort("cloud.abort", ["batchId": metadata.batchId]) }
            try? await hooks.saveMetadata(nil)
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
        let expected = metadata.kind == .commit && targetNow?.digest == metadata.targetDigest ? targetNow : nil
        var readStatus: BoardStatus?
        // Reuse only the just-authenticated connection's read, never a UI snapshot from an earlier session.
        if let initialRead, initialRead.status.boardId == metadata.boardId,
           metadata.kind == .clear || (expected != nil && initialRead.comparedTo == expected) {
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

        let outcome: BoardCloudWriteOutcome
        switch metadata.kind {
        case .commit:
            let rechecked = await hooks.currentTarget()
            outcome = BoardCloudReconciler.evaluateCommit(
                status: s, metadata: metadata, currentTarget: rechecked, explicitlyRejected: explicitlyRejected
            )
        case .clear:
            outcome = BoardCloudReconciler.evaluateClear(
                status: s, metadata: metadata, explicitlyRejected: explicitlyRejected
            )
        }

        switch outcome {
        case .committed, .cleared, .oldConfigRetained:
            // Clearing persisted metadata is idempotent to retry read-only if local save fails; never causes a rewrite.
            try? await hooks.saveMetadata(nil)
        case .targetMismatch:
            // 本地目标切换或板端目标不一致都不构成“已确证结果”：保留写前记录，
            // 由用户切回原目标只读核对，或人工核实后显式清除，避免静默丢失未决写入证据。
            break
        case .abortedBeforeCommit, .pendingVerification:
            break // Keep metadata for later read-only verification.
        }
        return outcome
    }

    // MARK: Renewal, flow, events, diagnostics, calibration

    public func renewNow(kind: String = "all") async throws -> BoardTokenExpiry {
        let data = try await request("cloud.renewNow", ["kind": kind])
        guard let d = BoardJSON.dict(data), let ok = BoardJSON.strictBool(d["ok"]) else {
            throw BoardKeyError(code: .transport, message: "cloud.renewNow 返回缺少业务层布尔 ok，不能按成功处理。")
        }
        return BoardTokenExpiry(
            accessExpiresAtMs: BoardJSON.int64(d["accessTokenExpiresAtMs"]),
            securityExpiresAtMs: BoardJSON.int64(d["securityTokenExpiresAtMs"]),
            ok: ok,
            accessOk: BoardJSON.bool(d["accessOk"]),
            securityOk: BoardJSON.bool(d["securityOk"])
        )
    }

    /// Use this same readback for both confirmation and the displayed state.
    public func acknowledgeQuota(expectedVin: String? = nil, expectedAccountId: String? = nil) async throws -> BoardStatus {
        _ = try await request("flow.ackTrip")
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

    public func modemStatus() async throws -> String {
        let data = try await request("modem.status")
        if let d = BoardJSON.dict(data) { return BoardJSON.string(d["result"]) ?? "" }
        return BoardJSON.string(data) ?? ""
    }

    public func calRead() async throws -> BoardCalSample {
        let data = try await request("cal.read")
        let d = BoardJSON.dict(data)
        return BoardCalSample(
            active: BoardJSON.bool(d?["active"]) ?? false,
            rssi: BoardJSON.int(d?["rssi"]),
            remainingMs: BoardJSON.int(d?["remainingMs"]),
            atMs: BoardJSON.int64(d?["atMs"])
        )
    }

    @discardableResult
    public func calSet(id: String, enterRssi: Int, exitRssi: Int) async throws -> BoardBoundDevice? {
        let data = try await request("cal.set", [
            "id": id, "enterRssi": enterRssi, "exitRssi": exitRssi,
        ])
        return BoardJSON.device(data)
    }

    public func calClear(id: String) async throws {
        _ = try await request("cal.clear", ["id": id])
    }

    public func calEnd() async throws {
        _ = try await request("cal.end")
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
                    throw BoardKeyError(code: .storage, message: "板端恢复出厂部分项目未成功（\(key)=false），已保留本机记录。", isBoardErrorReply: true)
                }
            }
        }
    }

    public func reboot() async throws {
        _ = try await request("board.reboot")
    }

    // MARK: Firmware update (BLE only, never over 4G; capability caps>=2 gated by caller & service pre-check)

    public func beginOta(image: BoardFirmwareImage, attemptId: String) async throws -> Int {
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
                case .confirmed, .rolledBack, .manualVerification, .pendingVerification:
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
