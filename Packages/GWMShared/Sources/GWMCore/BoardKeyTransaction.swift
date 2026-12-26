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
    /// True when preflight proved the board did not already hold this target (old target or none).
    /// Nil only for records persisted before this field existed.
    public var targetChanged: Bool?
    public var initGeneration: Int?
    public var phoneId: String?
    public var previousReceipt: BoardLastCommit?
    public var receiptObserved: Bool?

    public mutating func captureBaseline(_ status: BoardStatus) {
        initGeneration = status.initGeneration
        phoneId = status.slotDeviceId
        previousReceipt = status.lastCommit
        receiptObserved = true
    }

    public func matchesOriginalState(_ status: BoardStatus) -> Bool {
        guard !boardId.isEmpty, status.boardId == boardId, status.cloudStateKnown,
              status.cloudProvisioned == previousProvisioned, status.cloudRev == baseRev,
              status.storageState == .ok, status.maintenance == .normal,
              initGeneration == nil || status.initGeneration == initGeneration,
              receiptObserved != true || previousReceipt == status.lastCommit else { return false }
        guard let last = status.lastCommit else { return true }
        return last.batchId != batchId && last.rev == baseRev && (last.result == .committed) == previousProvisioned
    }

    public init(
        batchId: String, baseRev: Int, kind: BoardCloudOperationKind, boardId: String,
        targetDigest: String, previousProvisioned: Bool, commitSent: Bool, createdAtMs: Int64,
        targetChanged: Bool? = nil
    ) {
        self.batchId = batchId
        self.baseRev = baseRev
        self.kind = kind
        self.boardId = boardId
        self.targetDigest = targetDigest
        self.previousProvisioned = previousProvisioned
        self.commitSent = commitSent
        self.createdAtMs = createdAtMs
        self.targetChanged = targetChanged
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
    /// Absent on records from before the caps 3 transition.
    public var firstInstall: Bool?
    public var previousGeneration: Int?

    public init(
        attemptId: String, boardId: String, preBootId: String, beforeBuildId: String?,
        targetBuildId: String, targetProject: String, targetVersion: String,
        otaEndSent: Bool = false, createdAtMs: Int64, firstInstall: Bool? = nil, previousGeneration: Int? = nil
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
        self.firstInstall = firstInstall
        self.previousGeneration = previousGeneration
    }
}

/// Non-secret snapshot captured before sending factoryReset. Used only to prove that a reset
/// request never began while the old admin key still authenticates the same board.
public struct BoardPendingResetBaseline: Codable, Equatable, Sendable {
    public let boardId: String
    public let bootId: String
    public let initGeneration: Int
    public let cloudRev: Int
    public let cloudProvisioned: Bool
    public let lastCommit: BoardLastCommit?
    public let configRev: Int
    public let effectiveRev: Int
    public let savedConfig: BoardConfig
    public let effectiveConfig: BoardConfig
    public let phoneId: String
    public let autoEnabled: Bool

    public init(
        boardId: String, bootId: String, initGeneration: Int,
        cloudRev: Int, cloudProvisioned: Bool, lastCommit: BoardLastCommit?,
        configRev: Int, effectiveRev: Int, savedConfig: BoardConfig, effectiveConfig: BoardConfig,
        phoneId: String, autoEnabled: Bool
    ) {
        self.boardId = boardId
        self.bootId = bootId
        self.initGeneration = initGeneration
        self.cloudRev = cloudRev
        self.cloudProvisioned = cloudProvisioned
        self.lastCommit = lastCommit
        self.configRev = configRev
        self.effectiveRev = effectiveRev
        self.savedConfig = savedConfig
        self.effectiveConfig = effectiveConfig
        self.phoneId = phoneId
        self.autoEnabled = autoEnabled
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
                         : "已确认写入车辆配置，但自动控制暂不可用。请检查网络与流量。"
        case .cleared:
            return "已清除车辆配置，自动解闭锁已停用。"
        case .abortedBeforeCommit(let reason):
            return "未提交车辆配置：\(reason)"
        case .oldConfigRetained:
            return "设备未切换，仍保留原车辆配置；手机权限请按当前读回核对。"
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
           status.cloudStateKnown, status.cloudProvisioned, status.targetMatch == .match,
           storageOk {
            return .committed(cloudRev: cloudRev, controlReady: status.controlReady == true)
        }
        let baseRevUnchanged = status.cloudRev == metadata.baseRev
        let lastCommitNotThisBatch = status.lastCommit?.batchId != metadata.batchId
        // Only claim old config retained when commit definitely did not take effect and readback is clean.
        let commitKnownNotApplied = (!metadata.commitSent || explicitlyRejected)
            && baseRevUnchanged && lastCommitNotThisBatch
        if commitKnownNotApplied, metadata.matchesOriginalState(status) {
            return .oldConfigRetained("基准代次未变化，原车辆配置未切换。请按当前读回核对本机权限。")
        }
        // A sent commit without an explicit board rejection has an uncertain receipt and must stay pending,
        // including while the board still reports the old target.
        if metadata.commitSent && !explicitlyRejected && baseRevUnchanged && lastCommitNotThisBatch {
            return .pendingVerification("提交回执未确认且未收到板端拒绝，请只读核对，不会自动重写。")
        }
        if status.targetMatch == .mismatch {
            return .targetMismatch("设备上的车辆或账号与当前选择不一致。")
        }
        return .pendingVerification("回执或批次/代次/比对证据不足（cloudRev=\(status.cloudRev.map(String.init) ?? "未知")，targetMatch=\(status.targetMatch?.rawValue ?? "缺失")，storage=\(status.storageState?.rawValue ?? "缺失")）")
    }

    public static func evaluateClear(
        status: BoardStatus,
        metadata: BoardPendingCloudOp,
        currentTarget: BoardCloudTargetIdentity?,
        explicitlyRejected: Bool = false
    ) -> BoardCloudWriteOutcome {
        guard status.isModernBoard else {
            return .pendingVerification("板端未声明新事务能力 caps>=2")
        }
        guard let boardId = status.boardId, !boardId.isEmpty, boardId == metadata.boardId else {
            return .pendingVerification("板标识缺失或与清除时不一致")
        }
        // A current target is required for normal clear records. The literal "clear" marker
        // is retained only for records written before target identity was captured.
        guard metadata.targetDigest == "clear" || currentTarget?.digest == metadata.targetDigest else {
            return .targetMismatch("登录状态或车辆已改变，请重新核对清除结果。")
        }
        let storageOk = status.storageState == .ok
        if let last = status.lastCommit,
           let cloudRev = status.cloudRev,
           last.batchId == metadata.batchId,
           last.result == .cleared,
           last.rev == cloudRev,
           cloudRev == metadata.baseRev + 1,
           status.cloudStateKnown, !status.cloudProvisioned,
           storageOk {
            return .cleared(cloudRev: cloudRev)
        }
        let clearKnownNotApplied = (!metadata.commitSent || explicitlyRejected)
            && status.cloudRev == metadata.baseRev
            && status.lastCommit?.batchId != metadata.batchId
        if clearKnownNotApplied, metadata.matchesOriginalState(status) {
            return .oldConfigRetained("代次仍为基准 \(metadata.baseRev)，原记录未变化")
        }
        return .pendingVerification("清除回执丢失或状态证据不足，未确认清除是否生效")
    }
}

// MARK: - Factory reset reconciliation

public enum BoardResetRecoveryOutcome: Equatable, Sendable {
    /// Evidence proves the reset request never began: original config/permissions remain.
    case notStarted(String)
    /// Evidence is missing or shows a changed/uncertain state: keep pending and do not resend.
    case pendingVerification(String)

    public var didConfirmNotStarted: Bool {
        if case .notStarted = self { return true }
        return false
    }

    public var summaryText: String {
        switch self {
        case .notStarted(let detail), .pendingVerification(let detail):
            return detail
        }
    }
}

public enum BoardResetReconciler {
    /// Exits pending factory-reset verification only when the old admin key still authenticates
    /// the same board and every reset-relevant field exactly matches the pre-request baseline.
    public static func evaluate(
        status: BoardStatus,
        baseline: BoardPendingResetBaseline?,
        expectedBoardId: String? = nil,
        authenticatedWithStoredKey: Bool,
        legacyBootId: String? = nil,
        legacyGeneration: Int? = nil,
        legacySnapshot: BoardHomeSnapshot? = nil
    ) -> BoardResetRecoveryOutcome {
        guard authenticatedWithStoredKey else {
            return .pendingVerification("未确认以原管理密钥完成认证，重置结果仍待核对；请重新连接核对，不会自动再次重置。")
        }
        guard status.caps == 3, status.initialized, status.storageState == .ok,
              status.maintenance == .normal, status.cloudStateKnown,
              let boardId = status.boardId, !boardId.isEmpty,
              let bootId = status.bootId, !bootId.isEmpty,
              let generation = status.initGeneration, generation > 0,
              let cloudRev = status.cloudRev else {
            return .pendingVerification("板端存储或维护状态与未开始重置不一致，重置结果仍待核对；请保持隔离并重新连接核对，不会自动再次重置。")
        }
        guard expectedBoardId == nil || expectedBoardId == boardId else {
            return .pendingVerification("当前连接设备与重置前记录不是同一块板，保留待核对记录；请核对实物并重新连接，不会自动再次重置。")
        }
        if let baseline {
            guard boardId == baseline.boardId else {
                return .pendingVerification("当前连接设备与重置前记录不是同一块板，保留待核对记录；请核对实物并重新连接，不会自动再次重置。")
            }
            guard bootId == baseline.bootId else {
                return .pendingVerification("设备启动标识已变化，重置可能已执行或设备已重启；请按重新配对流程核对，不会自动再次重置。")
            }
            guard generation == baseline.initGeneration else {
                return .pendingVerification("初始化代次已变化，重置可能已开始；请按重新配对流程核对，不会自动再次重置。")
            }
            guard cloudRev == baseline.cloudRev, status.cloudProvisioned == baseline.cloudProvisioned,
                  status.lastCommit == baseline.lastCommit,
                  status.configRev == baseline.configRev, status.effectiveRev == baseline.effectiveRev,
                  status.savedConfig == baseline.savedConfig, status.effectiveConfig == baseline.effectiveConfig,
                  status.currentDevice?.id == baseline.phoneId,
                  status.currentDevice?.autoEnabled == baseline.autoEnabled else {
                return .pendingVerification("板端车辆配置或权限状态与重置前不一致，无法确认重置未开始；请重新连接核对，不会自动再次重置。")
            }
        } else {
            // Older builds persisted only identifiers plus a verified home snapshot. Same board,
            // boot and generation with storage ok/normal already rules out reset_begin, but require
            // the snapshot to match as well instead of accepting the old key alone.
            guard let legacyBootId, !legacyBootId.isEmpty,
                  let legacyGeneration, legacyGeneration > 0,
                  let snapshot = legacySnapshot,
                  bootId == legacyBootId, generation == legacyGeneration,
                  snapshot.boardId == boardId,
                  status.currentDevice?.id == snapshot.phoneId,
                  status.currentDevice?.autoEnabled == snapshot.autoEnabled,
                  status.savedConfig == snapshot.distances else {
                return .pendingVerification("本机缺少重置前状态基线，无法确认重置未开始；请连接核对，若旧密钥失效请短按 BOOT 重新配对绑定，不会自动再次重置。")
            }
        }
        return .notStarted("未发现本次重置已开始：同一块板端仍以原管理密钥响应，启动标识、初始化代次和原车辆配置及权限均未变化，存储正常且无维护。不会自动再次重置；如需重置请重新确认。")
    }
}

// MARK: - OTA verification (3.1 readback criteria)

public enum BoardOtaCheckResult: Equatable, Sendable {
    case confirmed(version: String)
    case rolledBack(detail: String)
    /// The ordinary OTA attempt failed after the boot switch was recorded, and the original build is still running.
    case failed(detail: String)
    /// Rebooted into new partition with this attempt bound, but first-boot health check still pending.
    case stillStarting(String)
    case pendingVerification(String)
    case manualVerification(String)
}

public enum BoardOtaVerifier {
    public static func evaluate(status: BoardStatus, metadata: BoardPendingOta) -> BoardOtaCheckResult {
        // Missing pre-upgrade baseline fields -> manual verification (e.g. legacy migration without baseline).
        guard !metadata.boardId.isEmpty, !metadata.preBootId.isEmpty,
              let beforeBuild = metadata.beforeBuildId, !beforeBuild.isEmpty,
              !metadata.targetBuildId.isEmpty, !metadata.targetProject.isEmpty else {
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
        guard metadata.otaEndSent else { return .pendingVerification("未确认上传提交。") }
        if metadata.firstInstall == true, status.lastOta?.result != .rolledBack || status.caps != 2 {
            guard status.initialized, status.maintenance == .normal, status.storageState == .ok,
                  status.otaState == .VALID, status.runningProject == metadata.targetProject,
                  status.runningBuildId == metadata.targetBuildId,
                  status.installProof?.attemptId == metadata.attemptId,
                  status.installProof?.targetBuildId == metadata.targetBuildId else {
                return .pendingVerification("首次换代待核对，请重新配对、绑定后确认本次安装。")
            }
            return .confirmed(version: status.firmwareVersion)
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
            guard status.runningProject == metadata.targetProject, status.maintenance == .normal,
                  status.storageState == .ok, status.otaState == .VALID else {
                return .pendingVerification("原固件未完成启动核对。")
            }
            guard let running = status.runningBuildId, running != metadata.targetBuildId else {
                return .pendingVerification("暂时无法确认是否已恢复原固件")
            }
            if beforeBuild != running {
                return .pendingVerification("当前固件与升级前的版本不一致，无法确认回滚")
            }
            return .rolledBack(detail: "已恢复原固件 \(status.firmwareVersion)")
        }

        if status.otaState == .PENDING_VERIFY || last.result == .pending {
            return .stillStarting("正在等待新固件完成自检")
        }

        if last.result == .failed {
            // A failed ordinary OTA is recoverable only with a complete, same-round proof. In particular,
            // an absent/changed generation, first-install record, UNKNOWN state, or same target build stays frozen.
            guard metadata.firstInstall == false, !metadata.attemptId.isEmpty,
                  metadata.targetProject == "gwmkey_c3",
                  let generation = metadata.previousGeneration, generation > 0,
                  status.initialized, status.initGeneration == generation,
                  status.runningProject == metadata.targetProject,
                  status.runningBuildId == beforeBuild,
                  beforeBuild != metadata.targetBuildId,
                  status.otaState == .VALID,
                  status.storageState == .ok,
                  status.maintenance == .normal else {
                return .pendingVerification("设备报告本次升级失败，但缺少同板、代次、原构建或运行状态的完整证据；暂不解除核对。")
            }
            return .failed(detail: "本次升级失败，仍运行原固件")
        }

        // Includes result == failed with unknown running build, otaState == UNKNOWN, missing fields: never claim success or rollback.
        return .pendingVerification("暂时无法确认升级或回滚结果")
    }

    public static func phase(for result: BoardOtaCheckResult) -> BoardOtaProgress.Phase {
        switch result {
        case .confirmed(let version): return .done(version)
        case .rolledBack(let detail): return .rolledBack(detail)
        case .failed(let detail): return .failed(detail)
        case .stillStarting(let detail): return .pendingVerification(detail)
        case .pendingVerification(let detail): return .pendingVerification(detail)
        case .manualVerification(let detail): return .manualVerification(detail)
        }
    }
}
