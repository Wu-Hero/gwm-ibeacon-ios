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
    /// Baseline captured before upload. Optional so records from older builds stay decodable;
    /// missing fields block manual completion instead of being guessed later.
    public var phoneId: String?
    public var cloudRev: Int?
    public var cloudProvisioned: Bool?
    public var configRev: Int?
    public var effectiveRev: Int?
    public var savedConfig: BoardConfig?
    public var effectiveConfig: BoardConfig?
    public var phoneEnabled: Bool?
    public var phoneAutoEnabled: Bool?
    public var phoneDeviceRev: Int?
    public var targetDigest: String?
    public var recordUpdatedAtMs: Int64?

    public init(
        attemptId: String, boardId: String, preBootId: String, beforeBuildId: String?,
        targetBuildId: String, targetProject: String, targetVersion: String,
        otaEndSent: Bool = false, createdAtMs: Int64, firstInstall: Bool? = nil, previousGeneration: Int? = nil,
        phoneId: String? = nil, cloudRev: Int? = nil, cloudProvisioned: Bool? = nil,
        configRev: Int? = nil, effectiveRev: Int? = nil,
        savedConfig: BoardConfig? = nil, effectiveConfig: BoardConfig? = nil,
        phoneEnabled: Bool? = nil, phoneAutoEnabled: Bool? = nil, phoneDeviceRev: Int? = nil,
        targetDigest: String? = nil, recordUpdatedAtMs: Int64? = nil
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
        self.phoneId = phoneId
        self.cloudRev = cloudRev
        self.cloudProvisioned = cloudProvisioned
        self.configRev = configRev
        self.effectiveRev = effectiveRev
        self.savedConfig = savedConfig
        self.effectiveConfig = effectiveConfig
        self.phoneEnabled = phoneEnabled
        self.phoneAutoEnabled = phoneAutoEnabled
        self.phoneDeviceRev = phoneDeviceRev
        self.targetDigest = targetDigest
        self.recordUpdatedAtMs = recordUpdatedAtMs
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
    public let phoneEnabled: Bool?
    public let phoneDeviceRev: Int?
    public let targetDigest: String?
    public let recordUpdatedAtMs: Int64?
    public let operationId: String?

    public init(
        boardId: String, bootId: String, initGeneration: Int,
        cloudRev: Int, cloudProvisioned: Bool, lastCommit: BoardLastCommit?,
        configRev: Int, effectiveRev: Int, savedConfig: BoardConfig, effectiveConfig: BoardConfig,
        phoneId: String, autoEnabled: Bool,
        phoneEnabled: Bool? = nil, phoneDeviceRev: Int? = nil, targetDigest: String? = nil,
        recordUpdatedAtMs: Int64? = nil, operationId: String? = nil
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
        self.phoneEnabled = phoneEnabled
        self.phoneDeviceRev = phoneDeviceRev
        self.targetDigest = targetDigest
        self.recordUpdatedAtMs = recordUpdatedAtMs
        self.operationId = operationId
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
    /// A fresh read must identify the original board and phone and match the reset baseline.
    public static func evaluate(
        status: BoardStatus,
        baseline: BoardPendingResetBaseline?,
        expectedBoardId: String? = nil,
        expectedPhoneId: String?,
        legacyBootId: String? = nil,
        legacyGeneration: Int? = nil,
        legacySnapshot: BoardHomeSnapshot? = nil
    ) -> BoardResetRecoveryOutcome {
        guard let expectedPhoneId, !expectedPhoneId.isEmpty, status.slotDeviceId == expectedPhoneId,
              let phone = status.currentDevice, phone.id == expectedPhoneId, phone.connected,
              phone.enabled, !phone.blocked else {
            return .pendingVerification("未能核对原手机身份，重置结果仍待核对，不会自动再次重置。")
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
            // the snapshot to match as well before concluding that the reset never started.
            guard let legacyBootId, !legacyBootId.isEmpty,
                  let legacyGeneration, legacyGeneration > 0,
                  let snapshot = legacySnapshot,
                  bootId == legacyBootId, generation == legacyGeneration,
                  snapshot.boardId == boardId,
                  status.currentDevice?.id == snapshot.phoneId,
                  status.currentDevice?.autoEnabled == snapshot.autoEnabled,
                  status.savedConfig == snapshot.distances else {
                return .pendingVerification("本机缺少重置前状态基线，无法确认重置未开始；请连接核对，如系统配对已失效请重新配对，不会自动再次重置。")
            }
        }
        return .notStarted("未发现本次重置已开始：已核对原板和原手机，启动标识、初始化代次和原车辆配置及权限均未变化，存储正常且无维护。不会自动再次重置；如需重置请重新确认。")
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
                return .pendingVerification("首次换代待核对，请完成系统配对后连接原板确认本次安装。")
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


// MARK: - Manual completion and local auto-off records (P1-07 safe exits)

public enum BoardManualExitKind: String, Codable, Sendable { case ota, reset }

/// Persisted before sending autoEnabled=false; confirmed only by a later versioned readback.
public struct BoardLocalAutoStopRecord: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable { case pending, confirmed, uncertain }
    public var kind: BoardManualExitKind
    public var transactionId: String
    public var boardId: String
    public var initGeneration: Int
    public var phoneId: String
    public var cloudRev: Int
    public var cloudProvisioned: Bool
    public var configRev: Int
    public var effectiveRev: Int
    public var savedConfig: BoardConfig
    public var effectiveConfig: BoardConfig
    public var targetDigest: String
    public var deviceRevBefore: Int
    public var deviceRevAfter: Int?
    public var baselineAutoEnabled: Bool
    public var baselineRecordUpdatedAtMs: Int64
    public var requestedAtMs: Int64
    public var confirmedAtMs: Int64?
    public var phase: Phase

    public init(kind: BoardManualExitKind, transactionId: String, boardId: String, initGeneration: Int,
                phoneId: String, cloudRev: Int, cloudProvisioned: Bool, configRev: Int, effectiveRev: Int,
                savedConfig: BoardConfig, effectiveConfig: BoardConfig, targetDigest: String,
                deviceRevBefore: Int, baselineAutoEnabled: Bool, baselineRecordUpdatedAtMs: Int64,
                requestedAtMs: Int64, phase: Phase = .pending, deviceRevAfter: Int? = nil, confirmedAtMs: Int64? = nil) {
        self.kind = kind
        self.transactionId = transactionId
        self.boardId = boardId
        self.initGeneration = initGeneration
        self.phoneId = phoneId
        self.cloudRev = cloudRev
        self.cloudProvisioned = cloudProvisioned
        self.configRev = configRev
        self.effectiveRev = effectiveRev
        self.savedConfig = savedConfig
        self.effectiveConfig = effectiveConfig
        self.targetDigest = targetDigest
        self.deviceRevBefore = deviceRevBefore
        self.deviceRevAfter = deviceRevAfter
        self.baselineAutoEnabled = baselineAutoEnabled
        self.baselineRecordUpdatedAtMs = baselineRecordUpdatedAtMs
        self.requestedAtMs = requestedAtMs
        self.confirmedAtMs = confirmedAtMs
        self.phase = phase
    }
}

public enum BoardLocalAutoStopReadback: Equatable, Sendable {
    case confirmed(deviceRevAfter: Int)
    case unchanged
    case conflict(String)
}

public enum BoardLocalAutoStopEvaluator {
    public struct Precondition: Equatable, Sendable {
        public let kind: BoardManualExitKind
        public let transactionId: String
        public let boardId: String
        public let initGeneration: Int
        public let phoneId: String
        public let cloudRev: Int
        public let cloudProvisioned: Bool
        public let configRev: Int
        public let effectiveRev: Int
        public let savedConfig: BoardConfig
        public let effectiveConfig: BoardConfig
        public let targetDigest: String
        public let deviceRevBefore: Int
        public let baselineAutoEnabled: Bool
        public let baselineRecordUpdatedAtMs: Int64
    }

    /// Ordinary upgrade verification or factory-reset verification only; first install is excluded.
    public static func precondition(
        status: BoardStatus,
        pendingOta: BoardPendingOta?,
        pendingFactoryReset: Bool,
        resetBaseline: BoardPendingResetBaseline?,
        currentTarget: BoardCloudTargetIdentity?,
        currentRecordUpdatedAtMs: Int64
    ) -> Result<Precondition, BoardKeyError> {
        guard let target = currentTarget else {
            return .failure(BoardKeyError(code: .invalid, message: "请先登录并选中原车辆，再关闭本机自动权限。"))
        }
        guard status.isModernBoard, status.caps == 3, status.initialized,
              status.storageState == .ok, status.maintenance == .normal, status.cloudStateKnown else {
            return .failure(BoardKeyError(code: .busy, message: "设备存储、维护或初始化状态不支持本机停用；未发送指令。"))
        }
        guard let boardId = status.boardId, !boardId.isEmpty,
              let generation = status.initGeneration, generation > 0,
              let cloudRev = status.cloudRev,
              let boot = status.bootId, !boot.isEmpty,
              status.targetMatch == .match else {
            return .failure(BoardKeyError(code: .invalid, message: "设备身份或原车辆目标未核实，未发送本机停用。"))
        }
        guard let device = status.currentDevice, device.permissionsKnown,
              device.id == status.slotDeviceId, device.enabled, !device.blocked,
              device.autoEnabled, device.deviceRev > 0 else {
            return .failure(BoardKeyError(code: .invalid, message: "当前手机不是已开启自动权限的认证槽设备，未发送本机停用。"))
        }
        let ordinaryOta = pendingOta.flatMap { $0.firstInstall == false ? $0 : nil }
        guard (ordinaryOta != nil) != pendingFactoryReset else {
            return .failure(BoardKeyError(code: .invalid, message: "仅支持普通升级或重置待核对时关闭本机自动权限。"))
        }
        if let ota = ordinaryOta {
            guard let phoneId = ota.phoneId, let baseCloudRev = ota.cloudRev,
                  let baseProvisioned = ota.cloudProvisioned,
                  let baseConfigRev = ota.configRev, let baseEffectiveRev = ota.effectiveRev,
                  let baseSaved = ota.savedConfig, let baseEffective = ota.effectiveConfig,
                  let baseEnabled = ota.phoneEnabled, let baseAuto = ota.phoneAutoEnabled,
                  let baseDeviceRev = ota.phoneDeviceRev, let baseTarget = ota.targetDigest,
                  let baseRecord = ota.recordUpdatedAtMs else {
                return .failure(BoardKeyError(code: .invalid, message: "缺少升级前完整基线，不能关闭本机自动权限；请人工维护。"))
            }
            guard baseTarget == target.digest, baseEnabled, baseAuto else {
                return .failure(BoardKeyError(code: .invalid, message: "升级前车辆目标或手机权限基线不匹配。"))
            }
            guard phoneId == device.id, baseDeviceRev == device.deviceRev,
                  boardId == ota.boardId, generation == ota.previousGeneration,
                  cloudRev == baseCloudRev, status.cloudProvisioned == baseProvisioned,
                  status.configRev == baseConfigRev, status.effectiveRev == baseEffectiveRev,
                  status.savedConfig == baseSaved, status.effectiveConfig == baseEffective,
                  currentRecordUpdatedAtMs == baseRecord else {
                return .failure(BoardKeyError(code: .invalid, message: "本机记录、目标、配置或手机版本已变化，未发送本机停用。"))
            }
            return .success(Precondition(kind: .ota, transactionId: ota.attemptId, boardId: boardId,
                initGeneration: generation, phoneId: phoneId, cloudRev: cloudRev,
                cloudProvisioned: baseProvisioned, configRev: baseConfigRev, effectiveRev: baseEffectiveRev,
                savedConfig: baseSaved, effectiveConfig: baseEffective, targetDigest: baseTarget,
                deviceRevBefore: baseDeviceRev, baselineAutoEnabled: baseAuto, baselineRecordUpdatedAtMs: baseRecord))
        }
        guard let baseline = resetBaseline, let phoneId = baseline.phoneId.nonEmpty,
              let baseTarget = baseline.targetDigest, baseTarget == target.digest,
              let baseEnabled = baseline.phoneEnabled, baseEnabled,
              baseline.autoEnabled,
              let baseDeviceRev = baseline.phoneDeviceRev, baseDeviceRev > 0,
              let baseRecord = baseline.recordUpdatedAtMs,
              let operationId = baseline.operationId, !operationId.isEmpty else {
            return .failure(BoardKeyError(code: .invalid, message: "缺少重置前完整基线，不能关闭本机自动权限；请人工维护。"))
        }
        guard boardId == baseline.boardId, generation == baseline.initGeneration,
              phoneId == device.id, baseDeviceRev == device.deviceRev,
              cloudRev == baseline.cloudRev, status.cloudProvisioned == baseline.cloudProvisioned,
              status.configRev == baseline.configRev, status.effectiveRev == baseline.effectiveRev,
              status.savedConfig == baseline.savedConfig, status.effectiveConfig == baseline.effectiveConfig,
              status.lastCommit == baseline.lastCommit,
              currentRecordUpdatedAtMs == baseRecord else {
            return .failure(BoardKeyError(code: .invalid, message: "本机记录、目标、配置或手机版本已变化，未发送本机停用。"))
        }
        return .success(Precondition(kind: .reset, transactionId: operationId, boardId: boardId,
            initGeneration: generation, phoneId: phoneId, cloudRev: cloudRev,
            cloudProvisioned: baseline.cloudProvisioned, configRev: baseline.configRev,
            effectiveRev: baseline.effectiveRev, savedConfig: baseline.savedConfig,
            effectiveConfig: baseline.effectiveConfig, targetDigest: baseTarget,
            deviceRevBefore: baseDeviceRev, baselineAutoEnabled: baseline.autoEnabled,
            baselineRecordUpdatedAtMs: baseRecord))
    }

    public static func readback(_ status: BoardStatus, record: BoardLocalAutoStopRecord,
                                currentTarget: BoardCloudTargetIdentity?) -> BoardLocalAutoStopReadback {
        guard let target = currentTarget, target.digest == record.targetDigest,
              status.targetMatch == .match else {
            return .conflict("账号或车辆目标与关闭前不一致，无法归属本次关闭；未重发。")
        }
        guard status.isModernBoard, status.initialized, status.storageState == .ok,
              status.maintenance == .normal, status.cloudStateKnown,
              status.boardId == record.boardId, status.initGeneration == record.initGeneration,
              status.cloudRev == record.cloudRev, status.cloudProvisioned == record.cloudProvisioned,
              status.configRev == record.configRev, status.effectiveRev == record.effectiveRev,
              status.savedConfig == record.savedConfig, status.effectiveConfig == record.effectiveConfig else {
            return .conflict("板端目标、配置或存储状态已变化，无法确认本次本机停用；未重发。")
        }
        guard let device = status.currentDevice, device.permissionsKnown,
              device.id == record.phoneId, device.id == status.slotDeviceId else {
            return .conflict("当前手机身份与关闭记录不一致，无法确认本机停用；未重发。")
        }
        guard device.enabled, !device.blocked else {
            return .conflict("当前手机已停用或受限，无法单独确认自动权限状态。")
        }
        if !device.autoEnabled {
            guard device.deviceRev > record.deviceRevBefore else { return .unchanged }
            if let expected = record.deviceRevAfter, expected != device.deviceRev {
                return .conflict("设备记录版本与关闭回执不一致，保留待核对；未重发。")
            }
            return .confirmed(deviceRevAfter: device.deviceRev)
        }
        if device.deviceRev == record.deviceRevBefore { return .unchanged }
        return .conflict("设备记录版本已变化但自动权限仍为开，保留待核对；未重发。")
    }
}

public struct BoardManualExitRecord: Codable, Equatable, Sendable {
    public let kind: BoardManualExitKind
    public let transactionId: String
    public let boardId: String
    public let initGeneration: Int
    public let bootIdAtEnd: String?
    public let phoneId: String
    public let endedAtMs: Int64
    public let originalPendingOta: BoardPendingOta?
    public let originalResetBaseline: BoardPendingResetBaseline?
    public let localStop: BoardLocalAutoStopRecord?
    public let historicalResultUnknown: Bool

    public init(kind: BoardManualExitKind, transactionId: String, boardId: String, initGeneration: Int,
                bootIdAtEnd: String?, phoneId: String, endedAtMs: Int64,
                originalPendingOta: BoardPendingOta?, originalResetBaseline: BoardPendingResetBaseline?,
                localStop: BoardLocalAutoStopRecord?, historicalResultUnknown: Bool = true) {
        self.kind = kind
        self.transactionId = transactionId
        self.boardId = boardId
        self.initGeneration = initGeneration
        self.bootIdAtEnd = bootIdAtEnd
        self.phoneId = phoneId
        self.endedAtMs = endedAtMs
        self.originalPendingOta = originalPendingOta
        self.originalResetBaseline = originalResetBaseline
        self.localStop = localStop
        self.historicalResultUnknown = historicalResultUnknown
    }
}

public struct BoardManualExitPrompt: Equatable, Sendable {
    public let kind: BoardManualExitKind
    public let transactionId: String
    public let boardId: String
    public let initGeneration: Int
    public let bootId: String?
    public let phoneId: String
    public let cloudRev: Int
    public let configRev: Int?
    public let effectiveRev: Int?
    public let deviceRev: Int
    public let targetDigest: String
    public let autoEnabled: Bool
    public let localAutoStopConfirmed: Bool
    public let baselineBootMatched: Bool
    public let summary: String
}

public enum BoardManualExitEvaluation: Equatable, Sendable {
    case allowed(BoardManualExitPrompt)
    case blocked(String)
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

private extension Optional where Wrapped == String {
    var nonEmpty: String? { self.flatMap { $0.isEmpty ? nil : $0 } }
}

public enum BoardManualExitEvaluator {
    private static func evidenceOK(_ e: BoardMaintenanceEvidence?, runningBuild: String?) -> Bool {
        guard let e, e.version >= 1, e.initComplete, e.storageOk, e.normal,
              !e.uploadActive, !e.rebootPending, !e.resetPending,
              e.runningBuildValid, e.selectedMatchesRunning else { return false }
        if let runningBuild, let evidenceBuild = e.runningBuildId, evidenceBuild != runningBuild { return false }
        return true
    }

    private static func stopMatches(_ stop: BoardLocalAutoStopRecord?, kind: BoardManualExitKind,
                                    transactionId: String, boardId: String, generation: Int, phoneId: String,
                                    cloudRev: Int, cloudProvisioned: Bool, configRev: Int, effectiveRev: Int,
                                    saved: BoardConfig, effective: BoardConfig, targetDigest: String,
                                    baselineDeviceRev: Int, baselineAuto: Bool, currentAuto: Bool,
                                    currentDeviceRev: Int) -> Bool {
        guard let stop, stop.phase == .confirmed, stop.kind == kind, stop.transactionId == transactionId,
              stop.boardId == boardId, stop.initGeneration == generation, stop.phoneId == phoneId,
              stop.cloudRev == cloudRev, stop.cloudProvisioned == cloudProvisioned,
              stop.configRev == configRev, stop.effectiveRev == effectiveRev,
              stop.savedConfig == saved, stop.effectiveConfig == effective,
              stop.targetDigest == targetDigest, stop.baselineAutoEnabled == baselineAuto,
              baselineAuto, !currentAuto, stop.deviceRevBefore == baselineDeviceRev,
              let after = stop.deviceRevAfter, after == currentDeviceRev,
              let confirmedAt = stop.confirmedAtMs, confirmedAt >= stop.requestedAtMs else { return false }
        return true
    }

    private static func summary(kind: BoardManualExitKind, bootChanged: Bool, autoEnabled: Bool,
                                deviceRev: Int, stopUsed: Bool, extra: String?) -> String {
        var missing = kind == .ota
            ? "缺少本笔升级可核对的终态回执或转换证据。"
            : "缺少重置未开始或已执行的可确认终态证据。"
        if bootChanged {
            missing += kind == .ota ? "当前启动标识与升级前不同。" : "当前启动标识与重置前不同（可能为普通重启）。"
        }
        if let extra, !extra.isEmpty { missing += extra }
        let permission = autoEnabled ? "开" : "关"
        let stopNote = stopUsed ? "已读回确认本机自动权限由开→关。" : ""
        return "\(missing) 板端当前本机自动权限：\(permission)（deviceRev \(deviceRev)）。\(stopNote) 仅结束本机本次核对，不改绑、不写入板端、不推断成功或未开始、不自动重发；历史结果仍未知。车门实际状态未核实，请人工确认车门安全。"
    }

    public static func evaluateOta(
        status: BoardStatus, metadata: BoardPendingOta,
        currentTarget: BoardCloudTargetIdentity?,
        localStop: BoardLocalAutoStopRecord?,
        currentRecordUpdatedAtMs: Int64
    ) -> BoardManualExitEvaluation {
        guard metadata.firstInstall == false else {
            return .blocked("首次换代或旧记录不适用“仅结束本机核对”；请走重新配对/绑定核对。")
        }
        guard let target = currentTarget, let targetDigest = metadata.targetDigest, target.digest == targetDigest else {
            return .blocked("缺少或已改变升级前的车辆/账号目标，不能人工结束本次核对。")
        }
        guard let beforeBuild = metadata.beforeBuildId, !beforeBuild.isEmpty,
              let previousGeneration = metadata.previousGeneration, previousGeneration > 0,
              let phoneId = metadata.phoneId, let cloudRev = metadata.cloudRev,
              let cloudProvisioned = metadata.cloudProvisioned, let configRev = metadata.configRev,
              let effectiveRev = metadata.effectiveRev, let savedConfig = metadata.savedConfig,
              let effectiveConfig = metadata.effectiveConfig, let phoneEnabled = metadata.phoneEnabled,
              let phoneAuto = metadata.phoneAutoEnabled, let phoneDeviceRev = metadata.phoneDeviceRev,
              let baselineRecord = metadata.recordUpdatedAtMs else {
            return .blocked("缺少升级前完整基线（手机、权限版本、绑定/配置代次或运行构建），不能人工结束核对；请人工维护。")
        }
        guard let runningProject = metadata.targetProject.nonEmpty else {
            return .blocked("升级前基线缺少目标构建信息，不能人工结束核对。")
        }
        guard status.isModernBoard, status.initialized, status.storageState == .ok,
              status.maintenance == .normal, status.cloudStateKnown,
              let boardId = status.boardId, boardId == metadata.boardId,
              let generation = status.initGeneration, generation == previousGeneration,
              let bootId = status.bootId.nonEmpty else {
            return .blocked("板端身份、初始化代次、存储或维护状态与升级前基线不一致，保持待核对。")
        }
        guard status.cloudRev == cloudRev, status.cloudProvisioned == cloudProvisioned,
              status.configRev == configRev, status.effectiveRev == effectiveRev,
              status.savedConfig == savedConfig, status.effectiveConfig == effectiveConfig,
              status.targetMatch == .match else {
            return .blocked("板端目标、配置或绑定版本已变化，不能人工结束本次升级核对。")
        }
        guard status.runningProject == runningProject, status.runningBuildId == beforeBuild,
              status.otaState == .VALID, status.pendingRestart != true else {
            return .blocked("当前并非原构建有效运行或存在待切换/待核实分区，保持升级待核对。")
        }
        guard evidenceOK(status.maintenanceEvidence, runningBuild: beforeBuild) else {
            return .blocked("缺少版本化板端维护证据（原构建有效、启动分区一致、无上传/切换/重启/重置未决），保持隔离。")
        }
        switch BoardOtaVerifier.evaluate(status: status, metadata: metadata) {
        case .pendingVerification, .manualVerification: break
        case .stillStarting: return .blocked("设备正在重启或自检，请稍后使用正常核对。")
        case .confirmed, .rolledBack, .failed:
            return .blocked("已存在可核对的升级终态，请使用正常核对，不适用仅结束本机核对。")
        }
        guard let device = status.currentDevice, device.permissionsKnown,
              device.id == phoneId, device.id == status.slotDeviceId,
              device.enabled == phoneEnabled, !device.blocked else {
            return .blocked("当前手机与原基线不一致或已停用/受限，不能人工结束本次升级核对。")
        }
        let stopUsed = stopMatches(localStop, kind: .ota, transactionId: metadata.attemptId,
            boardId: boardId, generation: generation, phoneId: phoneId,
            cloudRev: cloudRev, cloudProvisioned: cloudProvisioned, configRev: configRev,
            effectiveRev: effectiveRev, saved: savedConfig, effective: effectiveConfig,
            targetDigest: targetDigest, baselineDeviceRev: phoneDeviceRev,
            baselineAuto: phoneAuto, currentAuto: device.autoEnabled, currentDeviceRev: device.deviceRev)
        if device.autoEnabled != phoneAuto || device.deviceRev != phoneDeviceRev {
            guard stopUsed else {
                return .blocked("本机自动权限或设备记录版本与升级前基线不一致，且没有已读回确认的本机关闭记录，保持待核对。")
            }
        } else if let localStop {
            // A pending/uncertain/confirmed close record that does not match current state always keeps isolation.
            if localStop.phase == .confirmed {
                return .blocked("本机停用记录与本机当前权限状态不一致，请先核对本机状态。")
            }
            return .blocked("本机自动权限关闭意图仍待核对，未重发；请先读回确认当前状态后再结束核对。")
        }
        if stopUsed {
            guard localStop?.phase == .confirmed, currentRecordUpdatedAtMs > baselineRecord,
                  let stopAt = localStop?.requestedAtMs, currentRecordUpdatedAtMs >= stopAt else {
                return .blocked("本机记录版本未反映已确认的本机关闭，不能人工结束核对。")
            }
        } else {
            guard currentRecordUpdatedAtMs == baselineRecord else {
                return .blocked("本机记录版本在升级待核对期间发生变化，请先核对本机记录，不能人工结束。")
            }
        }
        let prompt = BoardManualExitPrompt(kind: .ota, transactionId: metadata.attemptId,
            boardId: boardId, initGeneration: generation, bootId: bootId, phoneId: phoneId,
            cloudRev: cloudRev, configRev: configRev, effectiveRev: effectiveRev, deviceRev: device.deviceRev,
            targetDigest: targetDigest, autoEnabled: device.autoEnabled,
            localAutoStopConfirmed: stopUsed, baselineBootMatched: bootId == metadata.preBootId,
            summary: summary(kind: .ota, bootChanged: bootId != metadata.preBootId,
                             autoEnabled: device.autoEnabled, deviceRev: device.deviceRev,
                             stopUsed: stopUsed, extra: nil))
        return .allowed(prompt)
    }

    public static func evaluateReset(
        status: BoardStatus, baseline: BoardPendingResetBaseline,
        currentTarget: BoardCloudTargetIdentity?,
        localStop: BoardLocalAutoStopRecord?,
        currentRecordUpdatedAtMs: Int64
    ) -> BoardManualExitEvaluation {
        guard let target = currentTarget, let targetDigest = baseline.targetDigest,
              target.digest == targetDigest else {
            return .blocked("缺少或已改变重置前的车辆/账号目标，不能人工结束本次核对。")
        }
        guard let operationId = baseline.operationId, !operationId.isEmpty,
              let phoneEnabled = baseline.phoneEnabled, let phoneDeviceRev = baseline.phoneDeviceRev,
              let baselineRecord = baseline.recordUpdatedAtMs else {
            return .blocked("缺少重置前完整基线（本机操作号、权限版本或记录版本），不能人工结束核对；请人工维护。")
        }
        guard baseline.initGeneration > 0, !baseline.boardId.isEmpty else {
            return .blocked("重置前基线缺少设备身份或初始化代次，不能人工结束核对。")
        }
        guard status.isModernBoard, status.initialized, status.storageState == .ok,
              status.maintenance == .normal, status.cloudStateKnown,
              status.boardId == baseline.boardId,
              let generation = status.initGeneration, generation == baseline.initGeneration,
              let bootId = status.bootId.nonEmpty else {
            return .blocked("板端身份、初始化代次、存储或维护状态与重置前基线不一致，保持待核对。")
        }
        guard status.cloudRev == baseline.cloudRev,
              status.cloudProvisioned == baseline.cloudProvisioned,
              status.lastCommit == baseline.lastCommit,
              status.configRev == baseline.configRev, status.effectiveRev == baseline.effectiveRev,
              status.savedConfig == baseline.savedConfig, status.effectiveConfig == baseline.effectiveConfig,
              status.targetMatch == .match else {
            return .blocked("板端车辆配置、绑定版本或权限与重置前基线不一致，不能人工结束本次重置核对。")
        }
        guard let runningBuild = status.runningBuildId, let runningProject = status.runningProject,
              !runningProject.isEmpty else {
            return .blocked("无法核对当前运行构建，保持重置待核对。")
        }
        guard evidenceOK(status.maintenanceEvidence, runningBuild: runningBuild) else {
            return .blocked("缺少版本化板端维护证据（无上传/切换/重启/重置未决且原构建有效），保持隔离。")
        }
        let reconciler = BoardResetReconciler.evaluate(status: status, baseline: baseline,
            expectedBoardId: baseline.boardId, expectedPhoneId: baseline.phoneId,
            legacyBootId: baseline.bootId, legacyGeneration: baseline.initGeneration, legacySnapshot: nil)
        if case .notStarted = reconciler {
            return .blocked("已有可确认的重置未开始证据，请使用正常核对流程，无需人工结束。")
        }
        guard let device = status.currentDevice, device.permissionsKnown,
              device.id == baseline.phoneId, device.id == status.slotDeviceId,
              device.enabled == phoneEnabled, !device.blocked else {
            return .blocked("当前手机与重置前基线不一致或已停用/受限，不能人工结束本次重置核对。")
        }
        let stopUsed = stopMatches(localStop, kind: .reset, transactionId: operationId,
            boardId: baseline.boardId, generation: generation, phoneId: baseline.phoneId,
            cloudRev: baseline.cloudRev, cloudProvisioned: baseline.cloudProvisioned,
            configRev: baseline.configRev, effectiveRev: baseline.effectiveRev,
            saved: baseline.savedConfig, effective: baseline.effectiveConfig,
            targetDigest: targetDigest, baselineDeviceRev: phoneDeviceRev,
            baselineAuto: baseline.autoEnabled, currentAuto: device.autoEnabled,
            currentDeviceRev: device.deviceRev)
        if device.autoEnabled != baseline.autoEnabled || device.deviceRev != phoneDeviceRev {
            guard stopUsed else {
                return .blocked("本机自动权限或设备记录版本与重置前基线不一致，且没有已读回确认的本机关闭记录，保持待核对。")
            }
        } else if let localStop {
            if localStop.phase == .confirmed {
                return .blocked("本机停用记录与本机当前权限状态不一致，请先核对本机状态。")
            }
            return .blocked("本机自动权限关闭意图仍待核对，未重发；请先读回确认当前状态后再结束核对。")
        }
        if stopUsed {
            guard localStop?.phase == .confirmed, currentRecordUpdatedAtMs > baselineRecord,
                  let stopAt = localStop?.requestedAtMs, currentRecordUpdatedAtMs >= stopAt else {
                return .blocked("本机记录版本未反映已确认的本机关闭，不能人工结束核对。")
            }
        } else {
            guard currentRecordUpdatedAtMs == baselineRecord else {
                return .blocked("本机记录版本在重置待核对期间发生变化，请先核对本机记录，不能人工结束。")
            }
        }
        let bootChanged = bootId != baseline.bootId
        let prompt = BoardManualExitPrompt(kind: .reset, transactionId: operationId,
            boardId: baseline.boardId, initGeneration: generation, bootId: bootId,
            phoneId: baseline.phoneId, cloudRev: baseline.cloudRev, configRev: baseline.configRev,
            effectiveRev: baseline.effectiveRev, deviceRev: device.deviceRev,
            targetDigest: targetDigest, autoEnabled: device.autoEnabled,
            localAutoStopConfirmed: stopUsed, baselineBootMatched: !bootChanged,
            summary: summary(kind: .reset, bootChanged: bootChanged,
                             autoEnabled: device.autoEnabled, deviceRev: device.deviceRev,
                             stopUsed: stopUsed, extra: nil))
        return .allowed(prompt)
    }
}
