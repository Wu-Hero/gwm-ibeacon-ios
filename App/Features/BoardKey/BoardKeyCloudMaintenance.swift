import Foundation
import GWMCore
import GWMKit

// MARK: - Cloud credentials / flow transactions, factory reset, firmware update (A, 09, 12, D7)

private struct CloudTargetBaseline {
    let provisioned: Bool
    let targetMatch: BoardTargetMatch?
    var recordedTargetChanged: Bool?

    /// A commit is a real target change unless the board already reported this exact target.
    var commitChangedTarget: Bool {
        if let recordedTargetChanged { return recordedTargetChanged }
        return !(provisioned && targetMatch == .match)
    }
}

extension BoardKeyController {
    // MARK: - Hooks & fresh session helpers

    func refreshRecordFromStore() async {
        guard let store else { return }
        let epoch = connectionEpoch
        let saved = await Task.detached { try? store.load() }.value
        guard epoch == connectionEpoch, !isExitingFeature else { return }
        guard let saved else {
            bindingSavePending = true
            errorMessage = "无法核对本机绑定记录，请重新连接。"
            return
        }
        record = saved
    }

    func currentTargetIdentityFresh() async -> BoardCloudTargetIdentity? {
        await refreshSessionContext()
        return sessionContext.target
    }

    private func makeSessionGuard(
        layout: StorageLayout, target: BoardCloudTargetIdentity, expectedRevision: Int,
        flags: [BoardCancelBox]
    ) -> @Sendable () async -> Bool {
        return {
            for flag in flags where flag.isCancelled { return false }
            let session = await Task.detached { () -> SessionFile? in
                try? SessionStore(layout: layout).load()
            }.value
            guard let s = session, s.status == .active else { return false }
            let currentVin = (s.vin ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return s.ssoId == target.accountId
                && currentVin == target.vin
                && s.identityEpoch == target.identityEpoch
                && s.sessionRevision == expectedRevision
        }
    }

    private func identifyReconnect(_ svc: BoardKeyService, epoch: UUID, flags: [BoardCancelBox]) async throws {
        guard epoch == connectionEpoch, !isExitingFeature, let saved = record,
              !flags.contains(where: { $0.isCancelled }) else { throw BoardKeyError(code: .cancelled) }
        let mode = try await svc.beginManagement(record: saved, reconnecting: true)
        guard epoch == connectionEpoch, !isExitingFeature, !Task.isCancelled,
              !flags.contains(where: { $0.isCancelled }) else { throw BoardKeyError(code: .cancelled) }
        guard mode != .needsLegacyBinding else { throw BoardKeyError(code: .notBound) }
        managementMode = mode
    }

    func makeReconnect(
        service svc: BoardKeyService, flags: [BoardCancelBox], requireDisconnect: Bool = false
    ) -> @Sendable () async throws -> Void {
        let epoch = connectionEpoch
        return { [weak self] in
            for flag in flags where flag.isCancelled {
                throw BoardKeyError(code: .cancelled, message: "已离开或取消操作，不再重连。")
            }
            if Task.isCancelled { throw BoardKeyError(code: .cancelled) }
            do {
                if requireDisconnect {
                    guard await svc.link.closeForVerification() else {
                        throw BoardKeyError(code: .transport, message: "未能确认旧连接已断开，请重新连接后再核对。")
                    }
                } else {
                    await svc.close()
                }
                guard !Task.isCancelled, !flags.contains(where: { $0.isCancelled }) else {
                    throw BoardKeyError(code: .cancelled)
                }
                try await svc.open()
                for flag in flags where flag.isCancelled {
                    await svc.close()
                    throw BoardKeyError(code: .cancelled)
                }
                guard let self else { throw BoardKeyError(code: .cancelled) }
                try await self.identifyReconnect(svc, epoch: epoch, flags: flags)
            } catch {
                await svc.close()
                let text = (error as? BoardKeyError)?.message ?? error.localizedDescription
                await self?.handleBackgroundReconnectFailure(service: svc, epoch: epoch, message: text)
                throw error
            }
        }
    }

    // A disconnected controller can still be unwinding an outstanding send.
    private static var cloudWriters: Set<String> = []

    private func saveCloudProgress(_ op: BoardPendingCloudOp?, expected: BoardPendingCloudOp?,
                                   epoch: UUID, store: BoardKeyStore) throws {
        guard epoch == connectionEpoch, !isExitingFeature, !bindingSavePending,
              let current = record, current.pendingCloudOp == expected,
              let board = current.boardId, (op ?? expected)?.boardId == board,
              current.pendingOta == nil, !current.pendingFactoryReset else { throw BoardKeyError(code: .busy) }
        var next = current
        next.pendingCloudOp = op
        next.updatedAtMs = nowMs
        next.snapshot = nil
        try store.replace(current, with: next)
        record = next
    }

    @MainActor private final class CloudCursor {
        var expected: BoardPendingCloudOp?
        init(_ op: BoardPendingCloudOp?) { expected = op }
    }

    private func makeCloudHooks(
        service svc: BoardKeyService, store: BoardKeyStore,
        sessionGuard: @escaping @Sendable () async -> Bool, flags: [BoardCancelBox]
    ) -> BoardCloudHooks {
        let target = sessionContext.target
        let cursor = CloudCursor(record?.pendingCloudOp)
        let epoch = connectionEpoch
        return BoardCloudHooks(
            sessionGuard: sessionGuard,
            reconnect: makeReconnect(service: svc, flags: flags),
            currentTarget: { [weak self] in
                await self?.currentTargetIdentityFresh()
            },
            saveMetadata: { [weak self] op in
                guard let self else { throw BoardKeyError(code: .cancelled) }
                try await MainActor.run {
                    try self.saveCloudProgress(op, expected: cursor.expected, epoch: epoch, store: store)
                    cursor.expected = op
                }
            },
            onStatus: { [weak self] s in
                await self?.applyVerifiedStatus(s, flags: flags, target: target, persistSnapshot: true)
            }
        )
    }

    private func cloudTargetBaseline() -> CloudTargetBaseline? {
        guard let s = status else { return nil }
        return CloudTargetBaseline(provisioned: s.cloudProvisioned,
                                   targetMatch: s.targetMatch,
                                   recordedTargetChanged: nil)
    }

    /// Write the latest board-verified state for this board/phone before reporting a confirmed outcome.
    private func ensureConfirmedCloudSnapshot() -> Bool {
        guard let s = status, let current = record, s.isModernBoard,
              let boardId = s.boardId, !boardId.isEmpty, current.boardId == boardId else { return false }
        if let existing = current.snapshot,
           let desired = BoardHomeSnapshot(status: s, receivedAtMs: existing.receivedAtMs,
                                           actionTargetDigest: sessionContext.target?.digest),
           existing.hasSameState(as: desired) {
            return true
        }
        return persistVerifiedSnapshot(s)
    }

    private func applyCloudOutcome(_ outcome: BoardCloudWriteOutcome, baseline: CloudTargetBaseline?) async {
        let epoch = connectionEpoch
        await refreshRecordFromStore()
        guard epoch == connectionEpoch, !isExitingFeature else { return }
        let confirmedSnapshot: Bool
        let clearsOldAction: Bool
        switch outcome {
        case .committed:
            confirmedSnapshot = true
            clearsOldAction = baseline?.commitChangedTarget ?? true
        case .cleared:
            confirmedSnapshot = true
            clearsOldAction = true
        case .oldConfigRetained:
            confirmedSnapshot = true
            clearsOldAction = false
        default:
            confirmedSnapshot = false
            clearsOldAction = false
        }
        if clearsOldAction {
            lastEventText = nil
            status?.lastAction = nil
        }
        if confirmedSnapshot {
            if bindingSavePending || !snapshotTrusted {
                bindingSavePending = true
                snapshotTrusted = false
                if errorMessage == nil {
                    errorMessage = "无法保存最新绑定状态，已停止展示旧离线快照；请检查本机存储后重新连接。"
                }
            } else if !ensureConfirmedCloudSnapshot() {
                invalidateSnapshotAfterSaveFailure(boardId: record?.boardId)
            }
        }
        guard epoch == connectionEpoch, !isExitingFeature, !bindingSavePending else { return }
        lastCloudOutcome = outcome
        switch outcome {
        case .committed, .cleared, .oldConfigRetained, .abortedBeforeCommit:
            errorMessage = nil
            notice = outcome.summaryText
        case .targetMismatch, .pendingVerification:
            notice = nil
            errorMessage = outcome.summaryText
        }
    }

    // MARK: - Provision / clear / reconcile

    /// Captured when the confirmation dialog opens, before the user can change vehicles.
    struct CloudConfirmation: Equatable {
        let board: String
        let revision: Int
        let target: BoardCloudTargetIdentity
        let sessionRevision: Int
        let connection: UUID
        let hint: String?
        var targetSummary: String { "尾号 \(target.vin.suffix(4)) 的车辆" }
    }

    var cloudConfirmation: CloudConfirmation? {
        guard let id = status?.boardId, !id.isEmpty, let rev = status?.cloudRev,
              let target = sessionContext.target else { return nil }
        return CloudConfirmation(board: id, revision: rev, target: target,
                                 sessionRevision: sessionContext.sessionRevision,
                                 connection: connectionEpoch, hint: status?.vehicleHint)
    }

    func provisionCloud(confirmed: CloudConfirmation? = nil) async {
        await performCloudWrite(.commit, confirmed: confirmed)
    }

    func clearCloud(confirmed: CloudConfirmation? = nil) async {
        await performCloudWrite(.clear, confirmed: confirmed)
    }

    private func performCloudWrite(_ kind: BoardCloudOperationKind, confirmed: CloudConfirmation?) async {
        guard !isUiBusy, connected, let service, let layout, let store else { return }
        guard hasPolicyProtocol else {
            errorMessage = "旧固件仅支持查看，不能写入或清除凭据。"
            return
        }
        guard canEditBoard, let snapshot = confirmed ?? cloudConfirmation, snapshot == cloudConfirmation,
              status?.storageState == .ok, status?.maintenance == .normal,
              record != nil, record?.pendingCloudOp == nil else {
            errorMessage = "车辆或连接状态已变化，或有写入结果待核对。请刷新后重新确认。"
            return
        }
        guard Self.cloudWriters.insert(snapshot.board).inserted else { return }
        defer { Self.cloudWriters.remove(snapshot.board) }
        let op: Operation = kind == .commit ? .provision : .clearCloud
        activeOperation = op
        let epoch = connectionEpoch
        defer { if epoch == connectionEpoch, activeOperation == op { activeOperation = nil } }
        let flags = [exitBox]
        let guardSession = makeSessionGuard(layout: layout, target: snapshot.target,
                                            expectedRevision: snapshot.sessionRevision, flags: flags)
        let hooks = makeCloudHooks(service: service, store: store,
                                   sessionGuard: guardSession, flags: flags)
        let baseline = cloudTargetBaseline()
        errorMessage = nil
        lastCloudOutcome = nil
        do {
            let outcome: BoardCloudWriteOutcome
            switch kind {
            case .commit:
                let session = try await Task.detached { try SessionStore(layout: layout).load() }.value
                guard epoch == connectionEpoch, snapshot == cloudConfirmation, let session,
                      session.identityEpoch == snapshot.target.identityEpoch,
                      session.sessionRevision == snapshot.sessionRevision else {
                    throw BoardKeyError(code: .cancelled, message: "确认后账号或车辆已变更，请重新核对。")
                }
                let provision = try BoardCloudProvision.make(session: session, controlCredential: controlCredential).get()
                outcome = try await service.provisionVerified(
                    provision: provision, target: snapshot.target, expectedBoardId: snapshot.board,
                    expectedBaseRev: snapshot.revision, hooks: hooks
                )
            case .clear:
                outcome = try await service.clearCloudVerified(
                    expectedBoardId: snapshot.board, expectedBaseRev: snapshot.revision, hooks: hooks
                )
            }
            guard epoch == connectionEpoch else { return }
            await applyCloudOutcome(outcome, baseline: baseline)
        } catch {
            guard epoch == connectionEpoch else { return }
            await refreshRecordFromStore()
            if epoch == connectionEpoch { fail(error) }
        }
    }

    struct CloudEnd: Equatable {
        let epoch: UUID
        let op: BoardPendingCloudOp
        let target: BoardCloudTargetIdentity?
        let boot: String?
        let generation: Int?
        let receipt: BoardLastCommit?
        let phone: BoardBoundDevice
        let summary: String
    }

    func checkCloudEnd(confirming previous: CloudEnd? = nil) async -> CloudEnd? {
        guard let store, let saved = record, let op = saved.pendingCloudOp, op.commitSent,
              !op.batchId.isEmpty, saved.boardId == op.boardId, !requiresRePairing,
              saved.pendingOta == nil, saved.pendingInstallAck == nil, canUseRecord(saved),
              !bindingSavePending, !policyNeedsVerification, unverifiedDeviceID == nil,
              !pairWindowTrackingActive, !Self.cloudWriters.contains(op.boardId),
              previous == nil || (previous?.epoch == connectionEpoch && previous?.op == op) else {
            errorMessage = "请先等待原操作结束，并重新连接原车载板。"
            return nil
        }
        var prompt: CloudEnd?
        let epoch = connectionEpoch
        await perform(.cloudReconcile) { svc in
            if previous == nil {
                let reconnect = makeReconnect(service: svc, flags: [exitBox], requireDisconnect: true)
                try await reconnect()
            }
            guard epoch == connectionEpoch, !isExitingFeature else { return }
            let target = await currentTargetIdentityFresh()
            guard epoch == connectionEpoch, !isExitingFeature,
                  (op.kind == .clear && op.targetDigest == "clear") || target?.digest == op.targetDigest else {
                throw BoardKeyError(code: .invalid, message: "请切回确认时的账号和车辆再核对。")
            }
            let read = try await svc.status(expectedVin: target?.vin, expectedAccountId: target?.accountId)
            let current = await currentTargetIdentityFresh()
            guard epoch == connectionEpoch, !isExitingFeature, current == target,
                  !Self.cloudWriters.contains(op.boardId), record == saved, try store.load() == saved,
                  read.boardId == op.boardId, read.hasCompletePolicy, read.maintenance == .normal,
                  read.storageState == .ok, let phone = read.currentDevice, phone.enabled, !phone.blocked,
                  (op.phoneId ?? saved.phoneId) == phone.id,
                  op.initGeneration == nil || op.initGeneration == read.initGeneration else {
                throw BoardKeyError(code: .invalid, message: "设备、连接或记录有变化，请恢复原设备后重新连接核对。")
            }
            applyStatusSnapshot(read)
            guard op.matchesOriginalState(read) else {
                await runReadOnlyCloudReconcile(op, service: svc, store: store, initialRead: (read, target))
                return
            }
            let vehicle = read.cloudProvisioned ? (read.targetMatch?.title ?? "待核对") : "未配置车辆"
            let checked = CloudEnd(epoch: epoch, op: op, target: target, boot: read.bootId,
                                   generation: read.initGeneration, receipt: read.lastCommit, phone: phone,
                                   summary: "当前：\(vehicle)，本机自动解闭锁\(phone.autoEnabled ? "开" : "关")。")
            guard let previous else { prompt = checked; return }
            guard checked == previous else { throw BoardKeyError(code: .busy, message: "状态已变化，请重新核对。") }
            try saveCloudProgress(nil, expected: op, epoch: epoch, store: store)
            lastCloudOutcome = nil
            lastEventText = nil
            notice = "已结束本机核对，未确认上次写入结果。请按当前设备状态重新确认。"
        }
        return prompt
    }

    func reconcilePendingCloud() async {
        guard let store else { return }
        await perform(.cloudReconcile) { service in
            guard let metadata = record?.pendingCloudOp else {
                notice = "没有待核对的车辆配置。"
                return
            }
            await runReadOnlyCloudReconcile(metadata, service: service, store: store)
        }
    }

    private func runReadOnlyCloudReconcile(
        _ metadata: BoardPendingCloudOp, service svc: BoardKeyService, store: BoardKeyStore,
        initialRead: (status: BoardStatus, comparedTo: BoardCloudTargetIdentity?)? = nil
    ) async {
        guard record != nil else { return }
        let hooks = makeCloudHooks(service: svc, store: store,
                                   sessionGuard: { true }, flags: [exitBox])
        let epoch = connectionEpoch
        var baseline = cloudTargetBaseline()
        baseline?.recordedTargetChanged = metadata.targetChanged
        let outcome = await svc.reconcileCloud(metadata: metadata, hooks: hooks, initialRead: initialRead)
        if epoch == connectionEpoch { await applyCloudOutcome(outcome, baseline: baseline) }
    }

    /// Runs under .connect, using only the status and comparison target from this connection.
    func reconcilePersistedMetadataIfNeeded(_ read: (status: BoardStatus, comparedTo: BoardCloudTargetIdentity?)) async {
        guard !isExitingFeature, let store, let service else { return }
        let epoch = connectionEpoch
        await reconcilePendingLocalAutoStop(read.status, store: store)
        guard epoch == connectionEpoch else { return }
        if resetPendingVerification {
            await reconcilePendingFactoryReset(read.status, store: store)
            guard epoch == connectionEpoch else { return }
            if resetPendingVerification { return }
        }
        if let ota = record?.pendingOta, !ota.otaEndSent {
            // The app may have exited during transfer. beforeEnd persists the commit marker
            // before sending ota.end; never discard an attempt that advanced during this read.
            let s = read.status
            guard !bindingSavePending, var saved = record, saved.boardId == ota.boardId,
                  canUseRecord(saved), s.boardId == ota.boardId, s.hasUpgradeBaseline,
                  s.runningProject == ota.targetProject, s.runningBuildId == ota.beforeBuildId,
                  s.lastOta?.attemptId != ota.attemptId,
                  (ota.firstInstall == true && s.caps == 2) ||
                    (ota.firstInstall == false && s.caps == 3 && s.initGeneration == ota.previousGeneration) else {
                otaProgress.phase = .pendingVerification("未能核对中断上传前的设备和固件，已保留记录。")
                return
            }
            saved.pendingOta = nil
            do {
                try store.replace(record, with: saved)
                record = saved
                otaProgress.phase = .failed("上次上传在提交前中断，设备仍运行原固件。")
                otaNotice = "如需升级，请重新选择固件。不会自动重传。"
            } catch {
                bindingSavePending = true
                errorMessage = "无法核对本机上传记录，请重新连接。"
            }
            return
        }
        if let ota = record?.pendingOta, ota.firstInstall == true {
            await applyOtaResult(BoardOtaVerifier.evaluate(status: read.status, metadata: ota), metadata: ota)
            return
        }
        await finishInstallAck(read.status, service: service, store: store)
        guard epoch == connectionEpoch else { return }
        if let cloud = record?.pendingCloudOp {
            await runReadOnlyCloudReconcile(cloud, service: service, store: store, initialRead: read)
            guard epoch == connectionEpoch else { return }
        }
        if let ota = record?.pendingOta {
            await applyOtaResult(BoardOtaVerifier.evaluate(status: read.status, metadata: ota), metadata: ota)
        }
    }

    // Initialization evidence is shared; only a legacy handshake may promote a candidate.

    func saveVerifiedBinding(_ s: BoardStatus, legacyKey: String?) throws {
        guard let store, var next = record,
              let board = s.boardId, !board.isEmpty, s.bootId?.isEmpty == false,
              s.storageState == .ok, s.maintenance == .normal,
              s.caps == 2 || s.hasCompletePolicy,
              next.boardId == nil || next.boardId == board else {
            throw BoardKeyError(code: .invalid, message: "设备身份或初始化待核对。已保留原记录，请重新连接。")
        }
        let firstInstall = next.pendingOta?.firstInstall == true
        let reset = next.pendingFactoryReset
        if firstInstall || reset {
            guard s.hasCompletePolicy, let generation = s.initGeneration,
                  s.currentDevice?.autoEnabled == false, !s.cloudProvisioned,
                  s.savedConfig == BoardConfig(), s.effectiveConfig == BoardConfig(),
                  next.boardId == board else {
                throw BoardKeyError(code: .invalid, message: "未能核对同板初始化结果，旧绑定和待核对记录已保留。")
            }
            if reset {
                guard let prior = next.resetGeneration, prior > 0, generation > prior,
                      let boot = next.resetBootId, !boot.isEmpty, s.bootId != boot,
                      s.installProof == nil, !firstInstall else {
                    throw BoardKeyError(code: .invalid, message: "尚未确认重置后的新代次，请稍后重新连接核对。")
                }
                next.pendingFactoryReset = false
                next.resetGeneration = nil
                next.resetBootId = nil
                next.pendingResetBaseline = nil
                next.pendingInstallAck = nil
            } else {
                guard let ota = next.pendingOta,
                      case .confirmed = BoardOtaVerifier.evaluate(status: s, metadata: ota) else {
                    throw BoardKeyError(code: .invalid, message: "本次安装凭证或运行镜像待核对。请重新连接，不要再次上传。")
                }
                next.pendingInstallAck = BoardInstallAck(attemptId: ota.attemptId, initGeneration: generation)
            }
            next.pendingCloudOp = nil
            next.pendingPolicy = nil
            next.pendingOta = nil
        }
        if let legacyKey {
            next.adminKeyHex = legacyKey
            next.stagedAdminKeyHex = nil
        }
        next.boardId = board
        if let peripheral = currentPeripheralUUIDString() { next.peripheralId = peripheral }
        next.updatedAtMs = clock()
        if next.pendingPolicy == nil {
            next.snapshot = BoardHomeSnapshot(status: s, receivedAtMs: next.updatedAtMs,
                                              actionTargetDigest: sessionContext.target?.digest)
            next.phoneId = next.snapshot?.phoneId
        }
        try store.replace(record, with: next)
        record = next
        bindingSavePending = false
        if firstInstall {
            otaProgress.phase = .done(s.firmwareVersion)
            otaNotice = "已核对首次换代并保存本机记录。"
        }
        notice = reset ? "已核对出厂重置并保存本机记录。" : "已核对设备，已保存本机记录。"
    }

    private func finishInstallAck(_ s: BoardStatus, service: BoardKeyService, store: BoardKeyStore) async {
        guard let ack = record?.pendingInstallAck, canUseRecord(record),
              s.boardId == record?.boardId, s.initialized, s.initGeneration == ack.initGeneration,
              s.storageState == .ok, s.maintenance == .normal,
              s.installProof == nil || s.installProof?.attemptId == ack.attemptId else { return }
        let epoch = connectionEpoch
        do {
            try await service.acknowledgeInstall(attemptId: ack.attemptId, initGeneration: ack.initGeneration)
            guard epoch == connectionEpoch, var saved = record, saved.pendingInstallAck == ack else { return }
            saved.pendingInstallAck = nil
            try store.replace(record, with: saved)
            record = saved
            status?.installProof = nil
        } catch {
            if epoch == connectionEpoch { notice = "本机记录已保存，安装确认回执待核对。下次连接仅重试确认。" }
        }
    }

    // MARK: Factory reset. Rejection of a key, a BLE identifier or a reboot is not evidence of erasure.

    private func reconcilePendingFactoryReset(_ read: BoardStatus, store: BoardKeyStore) async {
        guard let current = record, current.pendingFactoryReset else { return }
        let outcome = BoardResetReconciler.evaluate(
            status: read, baseline: current.pendingResetBaseline,
            expectedBoardId: current.boardId,
            expectedPhoneId: current.phoneId ?? current.pendingResetBaseline?.phoneId ?? current.snapshot?.phoneId,
            legacyBootId: current.resetBootId,
            legacyGeneration: current.resetGeneration,
            legacySnapshot: current.snapshot
        )
        switch outcome {
        case .pendingVerification(let detail):
            notice = detail
        case .notStarted(let detail):
            var next = current
            next.pendingFactoryReset = false
            next.resetGeneration = nil
            next.resetBootId = nil
            next.pendingResetBaseline = nil
            next.localAutoStop = nil
            next.updatedAtMs = clock()
            if let saved = BoardHomeSnapshot(status: read, receivedAtMs: next.updatedAtMs) {
                next.boardId = read.boardId ?? next.boardId
                next.snapshot = saved
                next.phoneId = saved.phoneId
                if let peripheral = currentPeripheralUUIDString(), read.maintenance == .normal {
                    next.peripheralId = peripheral
                }
            }
            do {
                try store.replace(current, with: next)
                record = next
                errorMessage = nil
                notice = detail
            } catch {
                bindingSavePending = true
                errorMessage = "无法保存重置核对结果，请重新连接核对，不会自动再次重置。"
            }
        }
    }

    func factoryReset() async {
        guard canFactoryReset, let store, let service, var pending = record,
              let s = status, let boardId = s.boardId, !boardId.isEmpty, boardId == pending.boardId,
              let generation = s.initGeneration, generation > 0,
              let boot = s.bootId, !boot.isEmpty,
              s.storageState == .ok, s.maintenance == .normal, s.cloudStateKnown,
              let cloudRev = s.cloudRev,
              let configRev = s.configRev, let effectiveRev = s.effectiveRev,
              let savedConfig = s.savedConfig, let effectiveConfig = s.effectiveConfig,
              let device = s.currentDevice, !device.id.isEmpty else {
            errorMessage = "无法核对重置前设备状态，未发送重置指令。请重新连接后再试。"
            return
        }
        let epoch = connectionEpoch
        activeOperation = .reset
        defer { if epoch == connectionEpoch { activeOperation = nil } }
        errorMessage = nil
        notice = nil
        pending.pendingFactoryReset = true
        pending.resetGeneration = generation
        pending.resetBootId = boot
        let resetRecordVersion = clock()
        pending.pendingResetBaseline = BoardPendingResetBaseline(
            boardId: boardId, bootId: boot, initGeneration: generation,
            cloudRev: cloudRev, cloudProvisioned: s.cloudProvisioned, lastCommit: s.lastCommit,
            configRev: configRev, effectiveRev: effectiveRev,
            savedConfig: savedConfig, effectiveConfig: effectiveConfig,
            phoneId: device.id, autoEnabled: device.autoEnabled,
            phoneEnabled: device.enabled, phoneDeviceRev: device.deviceRev,
            targetDigest: sessionContext.target?.digest,
            recordUpdatedAtMs: resetRecordVersion, operationId: UUID().uuidString
        )
        pending.updatedAtMs = resetRecordVersion
        pending.localAutoStop = nil
        do {
            try store.replace(record, with: pending)
            record = pending
        } catch {
            errorMessage = "无法保存重置进度，未发送重置指令。"
            return
        }
        expectedDisconnectNote = BoardKeyCopy.rePair
        do {
            try await service.factoryReset()
        } catch {
            guard epoch == connectionEpoch else { return }
            let boardFailure = error as? BoardKeyError
            let boardRejection: BoardKeyErrorCode? = boardFailure?.isBoardErrorReply == true ? boardFailure?.code : nil
            // Only rejections that occur before board_reset_begin (mgmt_gatt.c) prove the reset
            // never started. storage/authRequired/transport and other replies keep pending evidence.
            if let code = boardRejection,
               code == .busy || code == .invalid || code == .unsupported {
                pending.pendingFactoryReset = false
                pending.resetBootId = nil
                pending.resetGeneration = nil
                pending.pendingResetBaseline = nil
                pending.localAutoStop = nil
                do {
                    try store.replace(record, with: pending)
                    record = pending
                } catch { bindingSavePending = true }
                expectedDisconnectNote = nil
                errorMessage = "设备在开始重置前拒绝（\(code.rawValue)），已保留原车辆配置和权限；未自动重试。"
                await refreshStatusIfAvailable(service)
                return
            }
            if let code = boardRejection {
                errorMessage = "重置结果待核对（设备返回 \(code.rawValue)），已保留本机记录，不会自动再次重置。重新连接后会核对是否已开始。"
            } else {
                errorMessage = "重置结果待核对，已保留本机记录，不会自动再次重置。重新连接后会核对是否已开始。"
            }
        }
        guard epoch == connectionEpoch else { return }
        notice = BoardKeyCopy.rePair
        await disconnect()
    }

    // MARK: - Firmware import & OTA (12, B1)

    func prepareFirmware(_ validation: Result<BoardFirmwareImage, BoardKeyError>) -> String? {
        switch validation {
        case .success(let image):
            guard image.project == "gwmkey_c3" else {
                firmwareImage = nil
                return "该固件不适用于 GWM-Key C3。"
            }
            if let runningProject = status?.runningProject, !runningProject.isEmpty, runningProject != image.project {
                firmwareImage = nil
                return "所选固件与当前设备不匹配。"
            }
            firmwareImage = image
            otaProgress = BoardOtaProgress(phase: .idle, sentBytes: 0, totalBytes: image.data.count)
            otaNotice = nil
            return nil
        case .failure(let error):
            firmwareImage = nil
            return error.message
        }
    }

    /// Bounded background read (<= 1.5 MiB) before parsing on a detached task; never reads unbounded Data on main thread.
    func loadFirmwareFile(from url: URL) async -> String? {
        let epoch = connectionEpoch
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        if let size = values?.fileSize, size > BoardFirmwareImage.maxImageBytes {
            firmwareImage = nil
            return "文件大小 \(BoardFlowStatus.megabytes(size)) 超过 1.5 MiB 上限，未读取文件内容。"
        }
        let limit = BoardFirmwareImage.maxImageBytes
        let validated = await Task.detached { () -> Result<BoardFirmwareImage, BoardKeyError> in
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                guard let data = try handle.read(upToCount: limit + 1) else {
                    return .failure(BoardKeyError(code: .otaBadImage, message: "读取固件文件为空。"))
                }
                guard data.count <= limit else {
                    return .failure(BoardKeyError(code: .otaBadImage, message: "固件超过 1.5 MiB 上限。"))
                }
                return BoardFirmwareOta.validate(data: data)
            } catch {
                return .failure(BoardKeyError(code: .otaBadImage, message: "读取固件文件失败。"))
            }
        }.value
        guard epoch == connectionEpoch, !isExitingFeature else { return nil }
        return prepareFirmware(validated)
    }

    func cancelFirmwareUpload() {
        guard otaProgress.canCancelTransfer else {
            otaNotice = "设备已开始校验或重启，无法再取消。请等待核对结果。"
            return
        }
        otaCancelBox?.cancel()
        otaNotice = "正在取消上传，不会自动重传…"
    }

    private func clearOtaRecord(_ attemptId: String) throws {
        guard let store else { throw BoardKeyError(code: .storage) }
        try store.update { record in
            guard record.pendingOta?.attemptId == attemptId else { throw BoardKeyError(code: .cancelled) }
            record.pendingOta = nil
        }
        if record?.pendingOta?.attemptId == attemptId { record?.pendingOta = nil }
    }

    /// Clears only the exact persisted OTA transaction that produced a terminal read-only result.
    /// A late result for another attempt, or a failed atomic write, leaves the freeze in place.
    private func clearVerifiedOtaRecord(_ expected: BoardPendingOta) throws {
        guard let store else { throw BoardKeyError(code: .storage) }
        var cleared: BoardKeyRecord?
        try store.update { current in
            guard current == self.record, current.boardId == expected.boardId, current.pendingOta == expected,
                  !current.pendingFactoryReset, current.pendingInstallAck == nil else {
                throw BoardKeyError(code: .cancelled, message: "升级记录已变化，未解除另一笔升级冻结。")
            }
            current.pendingOta = nil
            current.localAutoStop = nil
            cleared = current
        }
        guard let cleared else { throw BoardKeyError(code: .storage) }
        record = cleared
    }

    func startFirmwareUpdate(confirmedFirstInstall: Bool = false) async {
        guard !isUiBusy, connected, let service, let store, let image = firmwareImage else { return }
        guard status?.caps != 2 || confirmedFirstInstall else {
            errorMessage = "首次换代会清空板端业务数据，需先确认车辆隔离和重配步骤。"
            return
        }
        guard record?.pendingOta == nil else {
            otaNotice = "请先核对上次升级结果，避免重复上传。"
            return
        }
        guard hasUpgradeProtocol else {
            errorMessage = "旧固件不能在这里升级，请先查看旧固件说明。"
            return
        }
        guard status?.maintenance == .normal else {
            errorMessage = "请等待设备维护结束，再开始升级。"
            return
        }
        guard status?.storageState == .ok else {
            errorMessage = "设备存储异常，无法升级。"
            return
        }
        guard canUpgradeNow else {
            errorMessage = "设备身份或运行版本尚未核实，不能升级。"
            return
        }
        guard image.project == "gwmkey_c3" else {
            errorMessage = "固件不适用于这台设备。"
            return
        }
        if let runningProject = status?.runningProject, runningProject != image.project {
            errorMessage = "固件与当前设备不匹配。"
            return
        }
        guard let boardID = status?.boardId, !boardID.isEmpty,
              let preBoot = status?.bootId, !preBoot.isEmpty else {
            errorMessage = "无法获取设备或开机信息，请重新连接后再升级。"
            return
        }
        let before = status
        let ordinary = before?.caps == 3
        let baselinePhone = before?.currentDevice
        let baselineTarget = sessionContext.target
        let recordVersion = record?.updatedAtMs
        if ordinary {
            guard let before, before.initialized, before.storageState == .ok, before.maintenance == .normal,
                  before.cloudStateKnown, let device = before.currentDevice, device.permissionsKnown,
                  device.id == before.slotDeviceId, device.enabled, device.deviceRev > 0,
                  before.cloudRev != nil, before.configRev != nil, before.effectiveRev != nil,
                  before.savedConfig != nil, before.effectiveConfig != nil,
                  let target = baselineTarget, !target.digest.isEmpty, recordVersion != nil else {
                errorMessage = "缺少升级前完整基线（设备、权限版本或车辆目标），未开始上传。"
                return
            }
        }

        let attemptID = UUID().uuidString
        let pending = BoardPendingOta(
            attemptId: attemptID, boardId: boardID, preBootId: preBoot,
            beforeBuildId: status?.runningBuildId, targetBuildId: image.buildId,
            targetProject: image.project, targetVersion: image.version,
            otaEndSent: false, createdAtMs: clock(), firstInstall: status?.caps == 2,
            previousGeneration: status?.initGeneration,
            phoneId: ordinary ? baselinePhone?.id : nil,
            cloudRev: ordinary ? before?.cloudRev : nil,
            cloudProvisioned: ordinary ? before?.cloudProvisioned : nil,
            configRev: ordinary ? before?.configRev : nil,
            effectiveRev: ordinary ? before?.effectiveRev : nil,
            savedConfig: ordinary ? before?.savedConfig : nil,
            effectiveConfig: ordinary ? before?.effectiveConfig : nil,
            phoneEnabled: ordinary ? baselinePhone?.enabled : nil,
            phoneAutoEnabled: ordinary ? baselinePhone?.autoEnabled : nil,
            phoneDeviceRev: ordinary ? baselinePhone?.deviceRev : nil,
            targetDigest: ordinary ? baselineTarget?.digest : nil,
            recordUpdatedAtMs: ordinary ? recordVersion : nil
        )
        do {
            try store.update { record in
                guard record.pendingOta == nil, !record.pendingFactoryReset, record.boardId == boardID,
                      record.pendingCloudOp == nil, record.pendingPolicy == nil, record.pendingInstallAck == nil,
                      record == self.record, self.canUseRecord(record),
                      !ordinary || record.phoneId == baselinePhone?.id else {
                    throw BoardKeyError(code: .busy)
                }
                record.pendingOta = pending
            }
        } catch {
            errorMessage = "无法保存升级进度，未开始上传。请检查本机存储。"
            return
        }
        let epoch = connectionEpoch
        let box = BoardCancelBox()
        otaCancelBox = box
        let flags = [box, exitBox]
        activeOperation = .ota
        defer {
            if connectionEpoch == epoch, activeOperation == .ota { activeOperation = nil }
            if otaCancelBox === box {
                otaCancelBox = nil
                expectedDisconnectNote = nil
            }
        }
        record?.pendingOta = pending
        errorMessage = nil
        notice = nil
        otaNotice = nil
        otaProgress = BoardOtaProgress(phase: .uploading, sentBytes: 0, totalBytes: image.data.count)

        do {
            let uploadResult = try await service.uploadFirmware(
                image: image, attemptId: attemptID,
                progress: { [weak self] progress in
                    await self?.updateUploadProgress(progress, box: box)
                },
                shouldContinue: {
                    for flag in flags where flag.isCancelled { return false }
                    return !Task.isCancelled
                },
                beforeEnd: {
                    guard !Task.isCancelled, !flags.contains(where: { $0.isCancelled }) else {
                        throw BoardKeyError(code: .cancelled)
                    }
                    try store.update { record in
                        guard record.pendingOta?.attemptId == attemptID else { throw BoardKeyError(code: .cancelled) }
                        record.pendingOta?.otaEndSent = true
                    }
                }
            )
            guard epoch == connectionEpoch else { return }
            await refreshRecordFromStore()
            guard epoch == connectionEpoch else { return }
            guard !bindingSavePending, let committed = record?.pendingOta,
                  committed.attemptId == attemptID, committed.otaEndSent else {
                otaProgress.phase = .pendingVerification("无法确认本机升级记录，请重新连接核对。")
                return
            }
            if committed.firstInstall == true {
                otaProgress.phase = .pendingVerification("首次换代待核对。请完成系统配对后连接原板核对。")
                otaNotice = BoardKeyCopy.rePair
                await disconnect()
                return
            }
            for flag in flags where flag.isCancelled {
                otaProgress = BoardOtaProgress(
                    phase: .pendingVerification("设备可能仍在重启，请稍后核对"),
                    sentBytes: image.data.count, totalBytes: image.data.count
                )
                otaNotice = "重新连接后，请点“核对升级结果”。"
                return
            }
            otaNotice = uploadResult == .endReceiptUncertain
                ? "未收到完整确认，正在核对设备状态，不会重新上传。"
                : nil
            await runOtaVerificationLoop(
                service: service, metadata: committed, flags: flags
            )
        } catch {
            // A thrown error is pre-commit or a definite refusal. Never clear an unrelated attempt.
            if epoch != connectionEpoch {
                try? store.update { saved in
                    guard saved.pendingOta?.attemptId == attemptID, saved.pendingOta?.otaEndSent == false else {
                        throw BoardKeyError(code: .cancelled)
                    }
                    saved.pendingOta = nil
                }
                return
            }
            try? clearOtaRecord(attemptID)
            let cancelled = (error as? BoardKeyError)?.code == .cancelled || box.isCancelled
            otaProgress = BoardOtaProgress(
                phase: .failed(cancelled ? "已取消上传" : message(error)),
                sentBytes: otaProgress.sentBytes, totalBytes: image.data.count
            )
            otaNotice = cancelled ? "已取消上传，不会自动重传。" : "升级未完成，请检查设备状态。"
            fail(error)
            await refreshStatusIfAvailable(service)
        }
    }

    private func updateUploadProgress(_ progress: BoardOtaProgress, box: BoardCancelBox) {
        guard otaCancelBox === box, activeOperation == .ota, !isExitingFeature else { return }
        otaProgress = progress
        if progress.phase == .verifying {
            expectedDisconnectNote = "设备正在校验固件，重启后将核对升级结果。"
        }
    }

    /// Manual result check — never re-uploads.
    func verifyPendingOta() async {
        guard !isUiBusy else { return }
        guard connected, let service, let store else {
            otaNotice = "请先连接原设备。核对结果不会重新上传。"
            return
        }
        guard let saved = (try? store.load()) else {
            errorMessage = "无法读取本机绑定信息，请检查存储后重试。"
            return
        }
        record = saved
        guard let metadata = saved.pendingOta else {
            otaNotice = "没有待核对的升级记录。"
            return
        }
        if metadata.firstInstall == true {
            otaNotice = "请完成系统配对后连接原板，换代核对不会再次上传。"
            return
        }
        let epoch = connectionEpoch
        activeOperation = .otaVerify
        defer { if epoch == connectionEpoch { activeOperation = nil } }
        errorMessage = nil
        await runOtaVerificationLoop(
            service: service, metadata: metadata, flags: [exitBox]
        )
    }

    private func runOtaVerificationLoop(
        service svc: BoardKeyService, metadata: BoardPendingOta, flags: [BoardCancelBox]
    ) async {
        otaProgress.phase = .checking
        let epoch = connectionEpoch
        await refreshSessionContext()
        let target = sessionContext.target
        let result = await svc.verifyOtaAfterRestart(
            metadata: metadata,
            reconnect: makeReconnect(service: svc, flags: flags),
            shouldContinue: {
                for flag in flags where flag.isCancelled { return false }
                return true
            },
            onStatus: { [weak self] s in
                guard s.boardId == metadata.boardId else { return }
                await self?.applyVerifiedStatus(s, flags: flags, target: target)
            },
            maxAttempts: otaVerifyMaxAttempts,
            intervalNanoseconds: otaVerifyIntervalNs,
            expectedVin: target?.vin,
            expectedAccountId: target?.accountId
        )
        guard epoch == connectionEpoch, !isExitingFeature else { return }
        await applyOtaResult(result, metadata: metadata)
    }

    /// One terminal-state policy for reconnect, post-upload verification and manual checks.
    private func applyOtaResult(_ result: BoardOtaCheckResult, metadata: BoardPendingOta) async {
        guard !isExitingFeature else { return }
        otaNotice = nil
        guard record?.pendingOta == metadata, record?.pendingFactoryReset == false,
              record?.pendingInstallAck == nil, !bindingSavePending else {
            otaProgress.phase = .pendingVerification("升级记录已变更，请重新连接后核对。")
            return
        }
        if metadata.firstInstall == true, case .confirmed = result {
            otaProgress.phase = .pendingVerification("请完成系统配对并连接原板，核对本次安装。")
            return
        }
        otaProgress.phase = BoardOtaVerifier.phase(for: result)
        switch result {
        case .confirmed, .rolledBack:
            otaNotice = nil
            do {
                try clearVerifiedOtaRecord(metadata)
            } catch {
                errorMessage = "升级结果已确认，但未能清除本机记录。下次连接时将再次核对。"
            }
        case .failed:
            do {
                try clearVerifiedOtaRecord(metadata)
                otaNotice = "本次升级失败，仍运行原固件。已解除本笔升级冻结；如需重试，请重新选择固件并确认，不会自动上传。"
            } catch {
                errorMessage = "已取得本次失败证据，但未能安全清除本机记录；仍保持待核对，请稍后重试。"
            }
        case .stillStarting, .pendingVerification:
            otaNotice = "请稍后点“核对升级结果”，无需重新上传。"
        case .manualVerification:
            otaNotice = "请先检查设备上的实际版本和绑定。"
        }
    }

    private func applyVerifiedStatus(
        _ s: BoardStatus, flags: [BoardCancelBox], target: BoardCloudTargetIdentity?,
        persistSnapshot: Bool = false
    ) {
        guard connected, !isExitingFeature, !flags.contains(where: { $0.isCancelled }),
              s.boardId == record?.boardId else { return }
        var checked = s
        if target == nil || target != sessionContext.target {
            status?.targetMatch = .unknown
            checked.targetMatch = .unknown
        }
        if checked.targetMatch != .match { checked.lastAction = nil }
        applyStatusSnapshot(checked)
        if persistSnapshot { persistVerifiedSnapshot(checked) }
    }
}
