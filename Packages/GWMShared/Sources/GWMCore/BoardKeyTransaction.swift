import Foundation

// MARK: - Target identity & cached session capability (no credentials persisted for reconciliation)

public struct BoardCloudTargetIdentity: Equatable, Sendable {
    public let vin: String
    public let accountId: String
    public let identityEpoch: String

    public init(vin: String, accountId: String, identityEpoch: String) {
        self.vin = vin
        self.accountId = accountId
        self.identityEpoch = identityEpoch
    }

    /// SHA-256 fingerprint used on disk so raw VIN / account id are not stored in reconciliation records.
    public var digest: String {
        BoardFirmwareOta.sha256Hex(Data("\(vin)\n\(accountId)\n\(identityEpoch)".utf8))
    }
}

public struct BoardSessionContext: Equatable, Sendable {
    public var isActive: Bool
    public var hasVehicle: Bool
    public var canProvisionCredentials: Bool
    public var sessionRevision: Int
    public var identityEpoch: String
    public var vinTail: String?
    public var target: BoardCloudTargetIdentity?
    /// Cached VIN/account for in-memory guard closures only; never rendered raw or exported.
    public var currentVin: String?
    public var currentAccountId: String?

    public init(
        isActive: Bool, hasVehicle: Bool, canProvisionCredentials: Bool,
        sessionRevision: Int, identityEpoch: String, vinTail: String?, target: BoardCloudTargetIdentity?,
        currentVin: String? = nil, currentAccountId: String? = nil
    ) {
        self.isActive = isActive
        self.hasVehicle = hasVehicle
        self.canProvisionCredentials = canProvisionCredentials
        self.sessionRevision = sessionRevision
        self.identityEpoch = identityEpoch
        self.vinTail = vinTail
        self.target = target
        self.currentVin = currentVin
        self.currentAccountId = currentAccountId
    }

    public static let signedOut = BoardSessionContext(
        isActive: false, hasVehicle: false, canProvisionCredentials: false,
        sessionRevision: 0, identityEpoch: "", vinTail: nil, target: nil
    )

    public static func make(session: SessionFile?, controlCredential: String?) -> BoardSessionContext {
        guard let session, session.status == .active else { return .signedOut }
        let vin = (session.vin ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sso = (session.ssoId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasVehicle = !vin.isEmpty
        let canProvision: Bool
        if case .success = BoardCloudProvision.make(session: session, controlCredential: controlCredential) {
            canProvision = hasVehicle && !sso.isEmpty
        } else {
            canProvision = false
        }
        let target: BoardCloudTargetIdentity? = (hasVehicle && !sso.isEmpty)
            ? BoardCloudTargetIdentity(vin: vin, accountId: sso, identityEpoch: session.identityEpoch)
            : nil
        return BoardSessionContext(
            isActive: true,
            hasVehicle: hasVehicle,
            canProvisionCredentials: canProvision,
            sessionRevision: session.sessionRevision,
            identityEpoch: session.identityEpoch,
            vinTail: hasVehicle ? String(vin.suffix(4)) : nil,
            target: target,
            currentVin: hasVehicle ? vin : nil,
            currentAccountId: sso.isEmpty ? nil : sso
        )
    }

    public var maskedSummary: String {
        if !isActive { return "App 未登录或会话非活动" }
        if let vinTail { return "当前会话车辆尾号 \(vinTail)" }
        return "已登录，尚未选定车辆"
    }
}

// MARK: - Non-credential reconciliation metadata (persisted in board-key.json)

public enum BoardCloudOperationKind: String, Codable, Sendable {
    case commit, clear
}

public struct BoardPendingCloudOp: Codable, Equatable, Sendable {
    public var batchId: String
    public var baseRev: Int
    public var kind: BoardCloudOperationKind
    public var boardId: String
    public var targetDigest: String
    public var previousProvisioned: Bool
    /// Set to true and persisted BEFORE sending cloud.commit / cloud.clear on the wire.
    public var commitSent: Bool
    public var createdAtMs: Int64

    public init(
        batchId: String, baseRev: Int, kind: BoardCloudOperationKind, boardId: String,
        targetDigest: String, previousProvisioned: Bool, commitSent: Bool, createdAtMs: Int64
    ) {
        self.batchId = batchId
        self.baseRev = baseRev
        self.kind = kind
        self.boardId = boardId
        self.targetDigest = targetDigest
        self.previousProvisioned = previousProvisioned
        self.commitSent = commitSent
        self.createdAtMs = createdAtMs
    }
}

public struct BoardPendingOta: Codable, Equatable, Sendable {
    public var attemptId: String
    public var boardId: String
    public var preBootId: String
    public var beforeBuildId: String?
    public var targetBuildId: String
    public var targetProject: String
    public var targetVersion: String
    public var otaEndSent: Bool
    public var createdAtMs: Int64

    public init(
        attemptId: String, boardId: String, preBootId: String, beforeBuildId: String?,
        targetBuildId: String, targetProject: String, targetVersion: String,
        otaEndSent: Bool = false, createdAtMs: Int64
    ) {
        self.attemptId = attemptId
        self.boardId = boardId
        self.preBootId = preBootId
        self.beforeBuildId = beforeBuildId
        self.targetBuildId = targetBuildId
        self.targetProject = targetProject
        self.targetVersion = targetVersion
        self.otaEndSent = otaEndSent
        self.createdAtMs = createdAtMs
    }
}

// MARK: - Cloud write outcomes & read-only reconciliation evaluator

public enum BoardCloudWriteOutcome: Equatable, Sendable {
    case committed(cloudRev: Int, controlReady: Bool)
    case cleared(cloudRev: Int)
    /// Aborted after cloud.begin but before cloud.commit was sent (board staging discarded via cloud.abort).
    case abortedBeforeCommit(String)
    /// Confirmed commit/clear did NOT take effect AND readback proves old record intact.
    case oldConfigRetained(String)
    case targetMismatch(String)
    case pendingVerification(String)

    public var isConfirmedSuccess: Bool {
        switch self {
        case .committed, .cleared: return true
        default: return false
        }
    }

    public var summaryText: String {
        switch self {
        case .committed(_, let ready):
            return ready ? "已确认写入车辆配置。请在首页核对手机权限和自动控制状态。"
                         : "已确认写入车辆配置，但自动控制暂不可用。请运行设备自检。"
        case .cleared:
            return "已清除车辆配置，自动解闭锁已停用。"
        case .abortedBeforeCommit(let reason):
            return "未提交车辆配置：\(reason)"
        case .oldConfigRetained:
            return "设备仍保留原配置。如需更改，请重新确认。"
        case .targetMismatch(let detail):
            return "目标不一致：\(detail)"
        case .pendingVerification:
            return "结果待核对，请勿依赖自动解闭锁。重新连接后点“核对上次写入结果”，不会重复写入。"
        }
    }
}

public enum BoardCloudReconciler {
    /// Pure commit reconciliation against one consistent status.get snapshot.
    public static func evaluateCommit(
        status: BoardStatus,
        metadata: BoardPendingCloudOp,
        currentTarget: BoardCloudTargetIdentity?,
        explicitlyRejected: Bool = false
    ) -> BoardCloudWriteOutcome {
        guard status.isModernBoard else {
            return .pendingVerification("板端未声明新事务能力 caps>=2")
        }
        guard let boardId = status.boardId, !boardId.isEmpty, boardId == metadata.boardId else {
            return .pendingVerification("板标识缺失或与提交时不一致，不能跨板确认")
        }
        // Local target must still be the same target the user confirmed.
        guard let currentTarget, currentTarget.digest == metadata.targetDigest else {
            return .targetMismatch("登录状态或车辆已改变，请重新核对。")
        }
        let storageOk = status.storageState == .ok
        if let last = status.lastCommit,
           let cloudRev = status.cloudRev,
           last.batchId == metadata.batchId,
           last.result == .committed,
           last.rev == cloudRev,
           cloudRev == metadata.baseRev + 1,
           status.targetMatch == .match,
           storageOk {
            return .committed(cloudRev: cloudRev, controlReady: status.controlReady == true)
        }
        if status.targetMatch == .mismatch {
            return .targetMismatch("设备上的车辆或账号与当前选择不一致。")
        }
        // Only claim old config retained when commit definitely did not take effect and readback is clean.
        let commitKnownNotApplied = (!metadata.commitSent || explicitlyRejected)
            && status.cloudRev == metadata.baseRev
            && status.lastCommit?.batchId != metadata.batchId
        if commitKnownNotApplied, storageOk, status.cloudProvisioned == metadata.previousProvisioned {
            return .oldConfigRetained("代次仍为基准 \(metadata.baseRev)，存储正常")
        }
        return .pendingVerification("回执或批次/代次/比对证据不足（cloudRev=\(status.cloudRev.map(String.init) ?? "未知")，targetMatch=\(status.targetMatch?.rawValue ?? "缺失")，storage=\(status.storageState?.rawValue ?? "缺失")）")
    }

    public static func evaluateClear(
        status: BoardStatus,
        metadata: BoardPendingCloudOp,
        explicitlyRejected: Bool = false
    ) -> BoardCloudWriteOutcome {
        guard status.isModernBoard else {
            return .pendingVerification("板端未声明新事务能力 caps>=2")
        }
        guard let boardId = status.boardId, !boardId.isEmpty, boardId == metadata.boardId else {
            return .pendingVerification("板标识缺失或与清除时不一致")
        }
        let storageOk = status.storageState == .ok
        if let last = status.lastCommit,
           let cloudRev = status.cloudRev,
           last.batchId == metadata.batchId,
           last.result == .cleared,
           last.rev == cloudRev,
           cloudRev == metadata.baseRev + 1,
           status.cloudProvisioned == false,
           storageOk {
            return .cleared(cloudRev: cloudRev)
        }
        let clearKnownNotApplied = (!metadata.commitSent || explicitlyRejected)
            && status.cloudRev == metadata.baseRev
            && status.lastCommit?.batchId != metadata.batchId
        if clearKnownNotApplied, storageOk, status.cloudProvisioned == metadata.previousProvisioned {
            return .oldConfigRetained("代次仍为基准 \(metadata.baseRev)，原记录未变化")
        }
        return .pendingVerification("清除回执丢失或状态证据不足，未确认清除是否生效")
    }
}

// MARK: - OTA verification (3.1 readback criteria)

public enum BoardOtaCheckResult: Equatable, Sendable {
    case confirmed(version: String)
    case rolledBack(detail: String)
    /// Rebooted into new partition with this attempt bound, but first-boot health check still pending.
    case stillStarting(String)
    case pendingVerification(String)
    case manualVerification(String)
}

public enum BoardOtaVerifier {
    public static func evaluate(status: BoardStatus, metadata: BoardPendingOta) -> BoardOtaCheckResult {
        // Missing pre-upgrade baseline fields -> manual verification (e.g. legacy migration without baseline).
        guard !metadata.boardId.isEmpty, !metadata.preBootId.isEmpty, metadata.beforeBuildId != nil else {
            return .manualVerification("缺少升级前的设备或版本信息，请人工核对。")
        }
        guard status.isModernBoard else {
            return .pendingVerification("无法读取当前固件的升级状态")
        }
        guard let boardId = status.boardId, !boardId.isEmpty, boardId == metadata.boardId else {
            return .pendingVerification("请连接升级前的同一台设备")
        }
        guard let bootId = status.bootId, !bootId.isEmpty else {
            return .pendingVerification("无法确认设备是否已重启")
        }
        guard bootId != metadata.preBootId else {
            return .pendingVerification("设备尚未重启")
        }
        if status.maintenance == .boot {
            return .stillStarting("设备正在启动自检")
        }
        guard let last = status.lastOta else {
            return .pendingVerification("重启后未找到升级记录")
        }
        guard last.attemptId == metadata.attemptId, last.targetBuildId == metadata.targetBuildId else {
            return .pendingVerification("最近一次升级记录与本次更新不符")
        }

        // Bound to THIS attempt and THIS target from here on.
        if last.result == .confirmed {
            if status.runningBuildId == metadata.targetBuildId,
               status.runningProject == metadata.targetProject,
               status.otaState == .VALID,
               status.maintenance == .normal,
               status.storageState == .ok {
                return .confirmed(version: status.firmwareVersion)
            }
            if status.otaState == .PENDING_VERIFY || status.maintenance == .boot {
                return .stillStarting("新固件正在自检")
            }
            return .pendingVerification("新固件的运行状态或存储状态尚未确认")
        }

        // Coordinator contract: only same-round lastOta.result == rolledBack may be called a rollback.
        if last.result == .rolledBack {
            guard let running = status.runningBuildId, running != metadata.targetBuildId else {
                return .pendingVerification("暂时无法确认是否已恢复原固件")
            }
            if metadata.beforeBuildId != running {
                return .pendingVerification("当前固件与升级前的版本不一致，无法确认回滚")
            }
            return .rolledBack(detail: "已恢复原固件 \(status.firmwareVersion)")
        }

        if status.otaState == .PENDING_VERIFY || last.result == .pending {
            return .stillStarting("正在等待新固件完成自检")
        }
        if last.result == .failed, let running = status.runningBuildId, running == metadata.beforeBuildId {
            return .pendingVerification("设备报告本次升级失败，当前仍运行原固件；不会自动重试，请人工核实设备版本后清除本机记录。")
        }
        // Includes result == failed with unknown running build, otaState == UNKNOWN, missing fields: never claim success or rollback.
        return .pendingVerification("暂时无法确认升级或回滚结果")
    }

    public static func phase(for result: BoardOtaCheckResult) -> BoardOtaProgress.Phase {
        switch result {
        case .confirmed(let version): return .done(version)
        case .rolledBack(let detail): return .rolledBack(detail)
        case .stillStarting(let detail): return .pendingVerification(detail)
        case .pendingVerification(let detail): return .pendingVerification(detail)
        case .manualVerification(let detail): return .manualVerification(detail)
        }
    }
}
