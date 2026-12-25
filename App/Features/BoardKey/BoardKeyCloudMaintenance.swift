import Foundation
import GWMCore
import GWMKit

// MARK: - Cloud credentials / flow transactions, factory reset, firmware update (A, 09, 12, D7)

extension BoardKeyController {
    // MARK: - Hooks & fresh session helpers

    func refreshRecordFromStore() async {
        guard let store else { return }
        record = await Task.detached { () -> BoardKeyRecord? in
            try? store.load()
        }.value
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

    private func makeReconnect(
        service svc: BoardKeyService, adminKeyHex: String, flags: [BoardCancelBox]
    ) -> @Sendable () async throws -> Void {
        let epoch = connectionEpoch
        return { [weak self] in
            for flag in flags where flag.isCancelled {
                throw BoardKeyError(code: .cancelled, message: "已离开或取消操作，不再重连。")
            }
            if Task.isCancelled { throw BoardKeyError(code: .cancelled) }
            do {
                await svc.close()
                try await svc.open()
                for flag in flags where flag.isCancelled {
                    await svc.close()
                    throw BoardKeyError(code: .cancelled)
                }
                try await svc.authenticate(adminKeyHex: adminKeyHex)
                try await BoardKeyController.subscribeEventsWithRetry(svc)
            } catch {
                await svc.close()
                let text = (error as? BoardKeyError)?.message ?? error.localizedDescription
                await self?.handleBackgroundReconnectFailure(service: svc, epoch: epoch, message: text)
                throw error
            }
        }
    }

    private func makeCloudHooks(
        service svc: BoardKeyService, adminKeyHex: String, store: BoardKeyStore,
        sessionGuard: @escaping @Sendable () async -> Bool, flags: [BoardCancelBox]
    ) -> BoardCloudHooks {
        BoardCloudHooks(
            sessionGuard: sessionGuard,
            reconnect: makeReconnect(service: svc, adminKeyHex: adminKeyHex, flags: flags),
            currentTarget: { [weak self] in
                await self?.currentTargetIdentityFresh()
            },
            saveMetadata: { op in
                try store.update { record in
                    record.pendingCloudOp = op
                    record.updatedAtMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
                }
            },
            onStatus: { [weak self] s in
                await self?.applyVerifiedStatus(s, service: svc, flags: flags)
            }
        )
    }

    private func applyCloudOutcome(_ outcome: BoardCloudWriteOutcome) async {
        await refreshRecordFromStore()
        guard !isExitingFeature else { return }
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
        guard status?.isModernBoard == true else {
            errorMessage = "旧固件仅支持查看，不能写入或清除凭据。"
            return
        }
        guard let snapshot = confirmed ?? cloudConfirmation, snapshot == cloudConfirmation,
              status?.storageState == .ok, status?.maintenance == .normal,
              record?.pendingCloudOp == nil, let key = record?.adminKeyHex else {
            errorMessage = "车辆或连接状态已变化，或有写入结果待核对。请刷新后重新确认。"
            return
        }
        let op: Operation = kind == .commit ? .provision : .clearCloud
        activeOperation = op
        defer { if activeOperation == op { activeOperation = nil } }
        let flags = [exitBox]
        let guardSession = makeSessionGuard(layout: layout, target: snapshot.target,
                                            expectedRevision: snapshot.sessionRevision, flags: flags)
        let hooks = makeCloudHooks(service: service, adminKeyHex: key, store: store,
                                   sessionGuard: guardSession, flags: flags)
        errorMessage = nil
        lastCloudOutcome = nil
        do {
            let outcome: BoardCloudWriteOutcome
            switch kind {
            case .commit:
                let session = try await Task.detached { try SessionStore(layout: layout).load() }.value
                guard snapshot == cloudConfirmation, let session,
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
            await applyCloudOutcome(outcome)
        } catch {
            await refreshRecordFromStore()
            fail(error)
        }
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
        guard let key = record?.adminKeyHex else { return }
        let hooks = makeCloudHooks(service: svc, adminKeyHex: key, store: store,
                                   sessionGuard: { true }, flags: [exitBox])
        let outcome = await svc.reconcileCloud(metadata: metadata, hooks: hooks, initialRead: initialRead)
        await applyCloudOutcome(outcome)
    }

    /// Runs under .connect, using only the status and comparison target from this connection.
    func reconcilePersistedMetadataIfNeeded(_ read: (status: BoardStatus, comparedTo: BoardCloudTargetIdentity?)) async {
        guard !isExitingFeature, let store, let service else { return }
        if let cloud = record?.pendingCloudOp {
            await runReadOnlyCloudReconcile(cloud, service: service, store: store, initialRead: read)
        }
        if let ota = record?.pendingOta {
            await applyOtaResult(BoardOtaVerifier.evaluate(status: read.status, metadata: ota), metadata: ota)
        }
    }

    // MARK: - Renewal & flow ack (J4: readback confirmed only)

    func renewNow() async {
        await perform(.renew) { service in
            guard status?.isModernBoard == true else {
                errorMessage = "旧固件仅可查看，不能续期。"
                return
            }
            let result = try await service.renewNow()
            if result.isBusinessSuccess { notice = result.statusSummary }
            else { errorMessage = result.statusSummary }
            await refreshStatusIfAvailable(service)
        }
    }

    func acknowledgeQuota() async {
        guard canEditBoard else { return }
        await perform(.ackQuota) { service in
            await refreshSessionContext()
            let target = sessionContext.target
            let readback = try await service.acknowledgeQuota(
                expectedVin: target?.vin, expectedAccountId: target?.accountId
            )
            let current = await currentTargetIdentityFresh()
            if current?.digest != target?.digest {
                status?.targetMatch = .unknown
            } else {
                applyStatusSnapshot(readback)
            }
            if readback.flow?.tripped == false && readback.storageState == .ok {
                notice = "已解除流量限制，重新开始计量。近 30 天的记录已保留。"
            } else {
                errorMessage = "未能确认流量限制已解除。请检查设备状态后重试。"
            }
        }
    }

    /// 用户人工核实后清除本机待核对云记录；不发送任何板端命令，不改变板端配置。
    func dismissCloudPendingRecord() async {
        guard !isUiBusy, let store else { return }
        do {
            try store.update { record in
                guard record.pendingCloudOp != nil else { throw BoardKeyError(code: .notBound) }
                record.pendingCloudOp = nil
            }
            await refreshRecordFromStore()
            notice = "已清除本机待核对记录；未更改车载板配置。"
        } catch {
            errorMessage = "未能清除本机待核对记录：\(message(error))。"
        }
    }

    // MARK: - Factory reset with progress record & post-reboot verification (09)

    func factoryReset() async {
        guard !isUiBusy, let store else { return }
        guard status?.isModernBoard == true else {
            errorMessage = "旧固件仅可查看，不能恢复出厂设置。"
            return
        }
        guard connected, let service else { return }

        activeOperation = .reset
        defer {
            if activeOperation == .reset { activeOperation = nil }
        }
        errorMessage = nil
        notice = nil

        // Persist reset-in-progress BEFORE sending factoryReset; propagate storage failure and abort if unsaveable.
        do {
            try store.update { record in
                record.pendingFactoryReset = true
                record.updatedAtMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
            }
        } catch {
            errorMessage = "无法保存重置进度，未发送重置指令。请检查本机存储。"
            return
        }
        resetPendingVerification = true
        record = try? store.load()

        do {
            try await service.factoryReset()
        } catch let error as BoardKeyError where error.isBoardErrorReply {
            // Board explicitly refused/failed reset: keep local record, clear pending reset flag.
            try? store.update { $0.pendingFactoryReset = false }
            await refreshRecordFromStore()
            resetPendingVerification = false
            errorMessage = "设备未能完成重置，已保留本机绑定。"
            return
        } catch {
            // Reply lost / link dropped during factoryReset: uncertain — never delete local record early.
            await svcCloseAndKeepSnapshot(service)
            notice = "连接中断，重置结果待核对。本机绑定已保留，重新连接后将自动核对。"
            return
        }

        // Wait through the firmware's scheduled reboot before comparing the same peripheral.
        notice = "设备正在重启，确认重置成功后才会删除本机绑定。"
        let oldAdminKey = record?.adminKeyHex ?? ""
        let check = await verifyFactoryResetByAuthRejection(service: service, oldAdminKey: oldAdminKey)

        switch check {
        case .wiped:
            do {
                try store.remove()
                record = nil
                resetPendingVerification = false
                status = nil
                devices = []
                phase = .needsBinding
                notice = "已确认恢复出厂设置，旧绑定已删除。请重新配对和绑定。"
            } catch {
                errorMessage = "设备已重置，但未能删除本机绑定。请检查本机存储后重连。"
            }
        case .stillAcceptsOldKey:
            // Positive proof reset did not clear admin key: board is still reachable with the old key.
            resetPendingVerification = false
            try? store.update { $0.pendingFactoryReset = false }
            await refreshRecordFromStore()
            do {
                _ = try await refreshStatusForCurrentTarget(service)
                try? await BoardKeyController.subscribeEventsWithRetry(service)
                if let list = try? await service.devices() { devices = list }
            } catch {
                // 状态刷新失败不改变结论：旧密钥仍被接受即重置未生效。
            }
            errorMessage = "设备仍接受原绑定，重置未生效。已保留绑定，请检查设备存储。"
            notice = nil
        case .unconfirmed:
            resetPendingVerification = true
            phase = .idle
            await service.close()
            self.service = nil
            if status != nil { lastSnapshotAtMs = clock() }
            notice = "重置结果待核对。已保留本机绑定，请稍后重新连接。"
        }
    }

    enum FactoryResetCheckResult: Equatable, Sendable {
        case wiped, stillAcceptsOldKey, unconfirmed
    }

    private func svcCloseAndKeepSnapshot(_ svc: BoardKeyService) async {
        await svc.close()
        if phase != .idle { phase = .idle }
        if status != nil { lastSnapshotAtMs = clock() }
        self.service = nil
    }

    /// Returns .wiped ONLY when a reconnected board positively rejects the old admin key (admin key wiped).
    private func verifyFactoryResetByAuthRejection(service svc: BoardKeyService, oldAdminKey: String) async -> FactoryResetCheckResult {
        guard !oldAdminKey.isEmpty else { return .unconfirmed }
        try? await Task.sleep(for: .milliseconds(950))
        for attempt in 0..<4 {
            if attempt > 0 {
                try? await Task.sleep(for: .milliseconds(1200))
            }
            if isExitingFeature { return .unconfirmed }
            await svc.close()
            do {
                try await svc.open()
                try await svc.authenticate(adminKeyHex: oldAdminKey)
                return .stillAcceptsOldKey
            } catch let error as BoardKeyError where error.code == .authRequired && error.isBoardErrorReply {
                guard let expected = record?.peripheralId, svc.link.connectedPeripheralIdentifier == expected else {
                    return .unconfirmed
                }
                return .wiped
            } catch {
                continue
            }
        }
        return .unconfirmed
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

    private func clearOtaRecord(_ attemptId: String) async throws {
        guard let store else { throw BoardKeyError(code: .storage) }
        try store.update { record in
            guard record.pendingOta?.attemptId == attemptId else { throw BoardKeyError(code: .cancelled) }
            record.pendingOta = nil
        }
        await refreshRecordFromStore()
    }

    func dismissOtaPendingRecord() async {
        guard !isUiBusy, let pending = record?.pendingOta else { return }
        do {
            try await clearOtaRecord(pending.attemptId)
            otaNotice = "已清除本机待核对的升级记录。"
        } catch {
            errorMessage = "未能清除升级记录，请检查本机存储后重试。"
        }
    }

    func startFirmwareUpdate() async {
        guard !isUiBusy, connected, let service, let store, let image = firmwareImage else { return }
        guard record?.pendingOta == nil else {
            otaNotice = "请先核对上次升级结果，避免重复上传。"
            return
        }
        guard status?.isModernBoard == true else {
            errorMessage = "旧固件不能在这里升级，请先查看旧固件说明。"
            return
        }
        guard status?.maintenance == .normal else {
            errorMessage = "请先结束标定或等待设备维护完成，再开始升级。"
            return
        }
        guard status?.storageState == .ok else {
            errorMessage = "设备存储异常，无法升级。"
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

        let attemptID = UUID().uuidString
        let pending = BoardPendingOta(
            attemptId: attemptID, boardId: boardID, preBootId: preBoot,
            beforeBuildId: status?.runningBuildId, targetBuildId: image.buildId,
            targetProject: image.project, targetVersion: image.version,
            otaEndSent: false, createdAtMs: clock()
        )
        do {
            try store.update { record in
                guard record.pendingOta == nil else { throw BoardKeyError(code: .busy) }
                record.pendingOta = pending
            }
        } catch {
            errorMessage = "无法保存升级进度，未开始上传。请检查本机存储。"
            return
        }
        let box = BoardCancelBox()
        otaCancelBox = box
        let flags = [box, exitBox]
        let keyHex = record?.adminKeyHex ?? (try? store.load())?.adminKeyHex ?? ""
        activeOperation = .ota
        defer {
            if activeOperation == .ota { activeOperation = nil }
            if otaCancelBox === box {
                otaCancelBox = nil
                expectedDisconnectNote = nil
            }
        }
        await refreshRecordFromStore()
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
            await refreshRecordFromStore()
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
                service: service, metadata: pending, keyHex: keyHex, flags: flags
            )
        } catch {
            // Only pre-end failures or explicit board rejection of ota.end throw here: switch not committed.
            try? await clearOtaRecord(attemptID)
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
        activeOperation = .otaVerify
        defer {
            if activeOperation == .otaVerify { activeOperation = nil }
        }
        errorMessage = nil
        await runOtaVerificationLoop(
            service: service, metadata: metadata, keyHex: saved.adminKeyHex, flags: [exitBox]
        )
    }

    private func runOtaVerificationLoop(
        service svc: BoardKeyService, metadata: BoardPendingOta, keyHex: String, flags: [BoardCancelBox]
    ) async {
        otaProgress.phase = .checking
        await refreshSessionContext()
        let target = sessionContext.target
        let result = await svc.verifyOtaAfterRestart(
            metadata: metadata,
            reconnect: makeReconnect(service: svc, adminKeyHex: keyHex, flags: flags),
            shouldContinue: {
                for flag in flags where flag.isCancelled { return false }
                return true
            },
            onStatus: { [weak self] s in
                guard s.boardId == metadata.boardId else { return }
                await self?.applyVerifiedStatus(s, service: svc, flags: flags)
            },
            maxAttempts: otaVerifyMaxAttempts,
            intervalNanoseconds: otaVerifyIntervalNs,
            expectedVin: target?.vin,
            expectedAccountId: target?.accountId
        )
        await applyOtaResult(result, metadata: metadata)
    }

    /// One terminal-state policy for reconnect, post-upload verification and manual checks.
    private func applyOtaResult(_ result: BoardOtaCheckResult, metadata: BoardPendingOta) async {
        guard !isExitingFeature else { return }
        guard record?.pendingOta?.attemptId == metadata.attemptId else {
            otaProgress.phase = .pendingVerification("升级记录已变更，请重新连接后核对。")
            return
        }
        otaProgress.phase = BoardOtaVerifier.phase(for: result)
        switch result {
        case .confirmed, .rolledBack:
            otaNotice = nil
            do {
                try await clearOtaRecord(metadata.attemptId)
            } catch {
                errorMessage = "升级结果已确认，但未能清除本机记录。下次连接时将再次核对。"
            }
        case .stillStarting, .pendingVerification:
            otaNotice = "请稍后点“核对升级结果”，无需重新上传。"
        case .manualVerification:
            otaNotice = "请先检查设备上的实际版本，再清除本机记录。"
        }
    }

    private func applyVerifiedStatus(_ s: BoardStatus, service svc: BoardKeyService, flags: [BoardCancelBox]) {
        guard !isExitingFeature, !flags.contains(where: { $0.isCancelled }) else { return }
        service = svc
        phase = .ready
        lastSnapshotAtMs = nil
        applyStatusSnapshot(s)
    }

    /// Read-only status.get with optional expected target (only local board comparison; never exported).
    func verifyCurrentTargetReadOnly() async {
        await perform(.cloudReconcile) { service in
            _ = try await refreshStatusForCurrentTarget(service)
            notice = vehicleTargetSummary + "。" + autoControlSummary
        }
    }
}
