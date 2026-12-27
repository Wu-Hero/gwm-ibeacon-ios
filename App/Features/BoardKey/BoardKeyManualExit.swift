import Foundation
import GWMCore
import GWMKit

// MARK: - P1-07 safe local exits for pending ordinary OTA / factory reset verification

extension BoardKeyController {
    private var pendingLocalTransaction: (kind: BoardManualExitKind, transactionId: String, ota: BoardPendingOta?, reset: BoardPendingResetBaseline?)? {
        guard let rec = record else { return nil }
        if let ota = rec.pendingOta, ota.firstInstall == false, !rec.pendingFactoryReset {
            return (.ota, ota.attemptId, ota, nil)
        }
        if rec.pendingFactoryReset, let baseline = rec.pendingResetBaseline,
           let id = baseline.operationId, !id.isEmpty, rec.pendingOta?.firstInstall != true {
            return (.reset, id, nil, baseline)
        }
        return nil
    }

    private func canNarrowLocalPermissionChange(_ rec: BoardKeyRecord, _ s: BoardStatus) -> Bool {
        connected && !isUiBusy && !isExitingFeature && !bindingSavePending && activeOperation == nil
            && !policyNeedsVerification && !pairWindowTrackingActive
            && rec.pendingCloudOp == nil && rec.pendingPolicy == nil && rec.pendingInstallAck == nil
            && rec.stagedAdminKeyHex == nil && pendingLocalTransaction != nil
            && s.storageState == .ok && s.maintenance == .normal && s.targetMatch == .match
    }

    /// P1-07: only for ordinary upgrade / reset verification with complete baseline.
    var canStopLocalAutomatic: Bool {
        guard let rec = record, let s = status, rec.localAutoStop == nil,
              canNarrowLocalPermissionChange(rec, s),
              currentPhone?.autoEnabled == true else { return false }
        switch BoardLocalAutoStopEvaluator.precondition(
            status: s, pendingOta: rec.pendingOta, pendingFactoryReset: rec.pendingFactoryReset,
            resetBaseline: rec.pendingResetBaseline, currentTarget: sessionContext.target,
            currentRecordUpdatedAtMs: rec.updatedAtMs
        ) {
        case .success: return true
        case .failure: return false
        }
    }

    /// True only after a versioned readback confirmed this particular transaction's on→off change.
    var localAutoStopConfirmed: Bool {
        guard let rec = record, let stop = rec.localAutoStop, stop.phase == .confirmed,
              let tx = pendingLocalTransaction, tx.kind == stop.kind, tx.transactionId == stop.transactionId,
              status?.currentDevice?.id == stop.phoneId, status?.currentDevice?.autoEnabled == false else { return false }
        return true
    }

    var localAutoStopPendingOrUncertain: Bool {
        guard let phase = record?.localAutoStop?.phase else { return false }
        return phase != .confirmed
    }

    /// Only ordinary upgrade/reset pending verification, no in-flight write, same record baseline.
    var canPrepareManualExit: Bool {
        guard connected, !isUiBusy, !isExitingFeature, !bindingSavePending, activeOperation == nil,
              let rec = record, let s = status,
              canNarrowLocalPermissionChange(rec, s),
              rec.pendingInstallAck == nil else { return false }
        return true
    }

    /// Sends exactly one autoEnabled=false for the current phone; never enables or edits another phone.
    func stopLocalAutomatic() async {
        guard canStopLocalAutomatic, let store, let saved = record, let service else { return }
        let epoch = connectionEpoch
        activeOperation = .localStop
        defer { if epoch == connectionEpoch, activeOperation == .localStop { activeOperation = nil } }
        errorMessage = nil
        notice = nil
        do {
            let target = await currentTargetIdentityFresh()
            guard epoch == connectionEpoch, !isExitingFeature else { throw BoardKeyError(code: .cancelled) }
            guard let target else {
                throw BoardKeyError(code: .invalid, message: "请先登录并选中原车辆，再关闭本机自动权限。")
            }
            guard let disk = try? store.load(), disk == saved, record == saved else {
                throw BoardKeyError(code: .busy, message: "本机记录已变化，未发送本机停用；请刷新后重新核对。")
            }
            let fresh = try await service.status(expectedVin: target.vin, expectedAccountId: target.accountId)
            guard epoch == connectionEpoch, !isExitingFeature else { throw BoardKeyError(code: .cancelled) }
            let currentTarget = await currentTargetIdentityFresh()
            guard epoch == connectionEpoch, currentTarget?.digest == target.digest else {
                throw BoardKeyError(code: .busy, message: "账号或车辆目标已变化，未发送本机停用。")
            }
            guard let stored = try? store.load(), stored == saved, record == saved else {
                throw BoardKeyError(code: .busy, message: "本机记录已变化，未发送本机停用。")
            }
            let precondition: BoardLocalAutoStopEvaluator.Precondition
            switch BoardLocalAutoStopEvaluator.precondition(
                status: fresh, pendingOta: saved.pendingOta, pendingFactoryReset: saved.pendingFactoryReset,
                resetBaseline: saved.pendingResetBaseline, currentTarget: target,
                currentRecordUpdatedAtMs: saved.updatedAtMs
            ) {
            case .success(let value): precondition = value
            case .failure(let error): throw error
            }
            applyStatusSnapshot(fresh)
            let startedAt = max(clock(), saved.updatedAtMs + 1)
            var stop = BoardLocalAutoStopRecord(
                kind: precondition.kind, transactionId: precondition.transactionId,
                boardId: precondition.boardId, initGeneration: precondition.initGeneration,
                phoneId: precondition.phoneId, cloudRev: precondition.cloudRev,
                cloudProvisioned: precondition.cloudProvisioned, configRev: precondition.configRev,
                effectiveRev: precondition.effectiveRev, savedConfig: precondition.savedConfig,
                effectiveConfig: precondition.effectiveConfig, targetDigest: precondition.targetDigest,
                deviceRevBefore: precondition.deviceRevBefore,
                baselineAutoEnabled: precondition.baselineAutoEnabled,
                baselineRecordUpdatedAtMs: precondition.baselineRecordUpdatedAtMs,
                requestedAtMs: startedAt, phase: .pending
            )
            var intent = saved
            intent.localAutoStop = stop
            intent.updatedAtMs = startedAt
            intent.snapshot = nil
            try store.replace(saved, with: intent)
            record = intent
            snapshotTrusted = false

            var reply: BoardBoundDevice?
            var writeError: Error?
            do {
                reply = try await service.updateDevice(BoardDevicePatch(
                    id: precondition.phoneId, expectedDeviceRev: precondition.deviceRevBefore,
                    expectedCloudRev: precondition.cloudRev, autoEnabled: false
                ))
            } catch { writeError = error }
            guard epoch == connectionEpoch, !isExitingFeature else { return }

            var readback: BoardStatus?
            var readError: Error?
            do {
                readback = try await service.status(expectedVin: target.vin, expectedAccountId: target.accountId)
            } catch { readError = error }
            guard epoch == connectionEpoch, !isExitingFeature else { return }
            let readTarget = await currentTargetIdentityFresh()
            guard epoch == connectionEpoch, !isExitingFeature else { return }
            if let readback { applyStatusSnapshot(readback) }

            if let reply, reply.id != precondition.phoneId || reply.autoEnabled != false ||
                reply.deviceRev <= precondition.deviceRevBefore {
                await markLocalStopUncertain(stop, expected: intent, store: store,
                    reason: "设备关闭回执与预期不一致，保留待核对；不会自动重发。请确认车门。")
                return
            }
            if let readback {
                switch BoardLocalAutoStopEvaluator.readback(readback, record: stop, currentTarget: readTarget) {
                case .confirmed(let after):
                    if let reply, reply.deviceRev != after {
                        await markLocalStopUncertain(stop, expected: intent, store: store,
                            reason: "设备版本回读与关闭回执不一致，保留待核对；不会自动重发。请确认车门。")
                        return
                    }
                    stop.deviceRevAfter = after
                    stop.phase = .confirmed
                    stop.confirmedAtMs = max(clock(), startedAt + 1)
                    if let confirmed = try? persistConfirmedLocalStop(stop, expected: intent, store: store) {
                        record = confirmed
                        snapshotTrusted = false
                        notice = "已读回确认本机自动权限已关闭（deviceRev \(after)）。车门实际状态未核实，请确认车门；未改动其他手机/目标，也不会自动重发。"
                        if saved.pendingOta != nil {
                            otaNotice = "本机自动权限已读回确认关闭；升级核对仍待处理，不会自动重发。"
                        }
                        return
                    }
                    errorMessage = "已读回确认本机自动权限关闭，但未能保存本机记录；请保持隔离并重新连接核对。"
                    return
                case .unchanged:
                    let detail = writeError.map { message($0) } ?? (readError.map { message($0) } ?? "设备仍显示自动权限开启或版本未变化")
                    await markLocalStopUncertain(stop, expected: intent, store: store,
                        reason: "关闭本机自动权限未确认（\(detail)）。请确认车门；不会自动重发。")
                    return
                case .conflict(let why):
                    await markLocalStopUncertain(stop, expected: intent, store: store, reason: why)
                    return
                }
            } else {
                let detail = readError.map { message($0) } ?? writeError.map { message($0) } ?? "无法读取关闭后的设备状态"
                await markLocalStopUncertain(stop, expected: intent, store: store,
                    reason: "关闭后状态待核对（\(detail)）。请确认车门；不会自动重发。")
            }
        } catch {
            if epoch == connectionEpoch { fail(error) }
        }
    }

    private func persistConfirmedLocalStop(_ stop: BoardLocalAutoStopRecord,
                                           expected: BoardKeyRecord, store: BoardKeyStore) throws -> BoardKeyRecord {
        var confirmed: BoardKeyRecord?
        try store.update { disk in
            guard disk.localAutoStop == expected.localAutoStop,
                  disk.boardId == expected.boardId, disk.pendingOta == expected.pendingOta,
                  disk.pendingFactoryReset == expected.pendingFactoryReset,
                  disk.pendingResetBaseline == expected.pendingResetBaseline else {
                throw BoardKeyError(code: .busy, message: "本机记录已变化，无法保存关闭回读。")
            }
            disk.localAutoStop = stop
            disk.updatedAtMs = max(clock(), disk.updatedAtMs + 1)
            confirmed = disk
        }
        guard let confirmed else { throw BoardKeyError(code: .storage, message: "无法保存关闭回读。") }
        return confirmed
    }

    private func markLocalStopUncertain(_ stop: BoardLocalAutoStopRecord, expected: BoardKeyRecord,
                                        store: BoardKeyStore, reason: String) async {
        var nextStop = stop
        nextStop.phase = .uncertain
        var updated: BoardKeyRecord?
        try? store.update { disk in
            guard disk.localAutoStop == expected.localAutoStop else { return }
            disk.localAutoStop = nextStop
            disk.updatedAtMs = max(clock(), disk.updatedAtMs + 1)
            updated = disk
        }
        if let updated { record = updated }
        snapshotTrusted = false
        errorMessage = reason
        notice = nil
    }

    /// Read-only reconciliation of a persisted stop intent; never sends a second update.
    func reconcilePendingLocalAutoStop(_ read: BoardStatus, store: BoardKeyStore) async {
        guard let current = record, let stop = current.localAutoStop, stop.phase != .confirmed else { return }
        await refreshSessionContext()
        let target = sessionContext.target
        switch BoardLocalAutoStopEvaluator.readback(read, record: stop, currentTarget: target) {
        case .confirmed(let after):
            var confirmed = stop
            confirmed.deviceRevAfter = after
            confirmed.phase = .confirmed
            confirmed.confirmedAtMs = max(clock(), stop.requestedAtMs + 1)
            do {
                let saved = try persistConfirmedLocalStop(confirmed, expected: current, store: store)
                record = saved
                snapshotTrusted = false
                errorMessage = nil
                notice = "已读回确认本机自动权限已关闭（deviceRev \(after)）。车门实际状态未核实，请确认车门；不会自动重发。"
            } catch {
                bindingSavePending = true
                errorMessage = "已读回本机关闭，但无法保存记录；请保持隔离并重新连接核对。"
            }
        case .unchanged:
            break
        case .conflict(let why):
            await markLocalStopUncertain(stop, expected: current, store: store, reason: why)
        }
    }

    // MARK: Manual "only end local verification" (two fresh reads, no board write)

    private func evaluateManualExit(status s: BoardStatus, target: BoardCloudTargetIdentity?,
                                    record rec: BoardKeyRecord) -> BoardManualExitEvaluation {
        if let ota = rec.pendingOta, ota.firstInstall == false, !rec.pendingFactoryReset {
            return BoardManualExitEvaluator.evaluateOta(
                status: s, metadata: ota, currentTarget: target,
                localStop: rec.localAutoStop, currentRecordUpdatedAtMs: rec.updatedAtMs
            )
        }
        if rec.pendingFactoryReset, let baseline = rec.pendingResetBaseline,
           rec.pendingOta?.firstInstall != true {
            return BoardManualExitEvaluator.evaluateReset(
                status: s, baseline: baseline, currentTarget: target,
                localStop: rec.localAutoStop, currentRecordUpdatedAtMs: rec.updatedAtMs
            )
        }
        return .blocked("没有可人工结束的普通升级或重置待核对记录。")
    }

    /// First fresh re-authenticated read; shows missing evidence, current permission and door risk.
    func prepareManualExit() async -> BoardManualExitPrompt? {
        guard canPrepareManualExit, let store, let saved = record, let service else {
            errorMessage = "请先连接原设备并等待当前操作结束，再核对是否可仅结束本机核对。"
            return nil
        }
        let epoch = connectionEpoch
        activeOperation = .manualExit
        defer { if epoch == connectionEpoch, activeOperation == .manualExit { activeOperation = nil } }
        errorMessage = nil
        notice = nil
        do {
            let target = await currentTargetIdentityFresh()
            guard epoch == connectionEpoch, !isExitingFeature else { throw BoardKeyError(code: .cancelled) }
            guard let target else {
                throw BoardKeyError(code: .invalid, message: "请先登录并选中原车辆，再核对本次待办。")
            }
            guard let disk = try? store.load(), disk == saved, record == saved else {
                throw BoardKeyError(code: .busy, message: "本机记录已变化，请重新核对。")
            }
            let reconnect = makeReconnect(service: service, adminKeyHex: saved.adminKeyHex,
                                          flags: [exitBox], requireDisconnect: true)
            try await reconnect()
            guard epoch == connectionEpoch, !isExitingFeature else { throw BoardKeyError(code: .cancelled) }
            let fresh = try await service.status(expectedVin: target.vin, expectedAccountId: target.accountId)
            guard epoch == connectionEpoch, !isExitingFeature else { throw BoardKeyError(code: .cancelled) }
            guard let stored = try? store.load(), stored == saved, record == saved else {
                throw BoardKeyError(code: .busy, message: "核对期间本机记录已变化，请重新核对。")
            }
            let currentTarget = await currentTargetIdentityFresh()
            guard epoch == connectionEpoch, currentTarget?.digest == target.digest else {
                throw BoardKeyError(code: .busy, message: "账号或车辆目标已变化，请重新核对。")
            }
            applyStatusSnapshot(fresh)
            switch evaluateManualExit(status: fresh, target: target, record: saved) {
            case .blocked(let why):
                errorMessage = why
                return nil
            case .allowed(let prompt):
                return prompt
            }
        } catch {
            if epoch == connectionEpoch { fail(error) }
            return nil
        }
    }

    /// Second fresh re-authenticated read; only identical prompt may release the local pending record.
    @discardableResult
    func confirmManualExit(_ prompt: BoardManualExitPrompt) async -> Bool {
        guard connected, !isUiBusy, !isExitingFeature, !bindingSavePending, activeOperation == nil,
              let store, let saved = record, let service else {
            errorMessage = "请先连接原设备并等待当前操作结束后再确认。"
            return false
        }
        let epoch = connectionEpoch
        activeOperation = .manualExit
        defer { if epoch == connectionEpoch, activeOperation == .manualExit { activeOperation = nil } }
        errorMessage = nil
        notice = nil
        do {
            let target = await currentTargetIdentityFresh()
            guard epoch == connectionEpoch, !isExitingFeature else { throw BoardKeyError(code: .cancelled) }
            guard let target, target.digest == prompt.targetDigest else {
                throw BoardKeyError(code: .busy, message: "账号或车辆目标已变化，请重新核对。")
            }
            guard let disk = try? store.load(), disk == saved, record == saved else {
                throw BoardKeyError(code: .busy, message: "本机记录已变化，请重新核对。")
            }
            let reconnect = makeReconnect(service: service, adminKeyHex: saved.adminKeyHex,
                                          flags: [exitBox], requireDisconnect: true)
            try await reconnect()
            guard epoch == connectionEpoch, !isExitingFeature else { throw BoardKeyError(code: .cancelled) }
            let fresh = try await service.status(expectedVin: target.vin, expectedAccountId: target.accountId)
            guard epoch == connectionEpoch, !isExitingFeature else { throw BoardKeyError(code: .cancelled) }
            guard let stored = try? store.load(), stored == saved, record == saved else {
                throw BoardKeyError(code: .busy, message: "核对期间本机记录已变化，请重新核对。")
            }
            let currentTarget = await currentTargetIdentityFresh()
            guard epoch == connectionEpoch, currentTarget?.digest == target.digest else {
                throw BoardKeyError(code: .busy, message: "账号或车辆目标已变化，请重新核对。")
            }
            let second = evaluateManualExit(status: fresh, target: target, record: saved)
            guard case .allowed(let confirmedPrompt) = second, confirmedPrompt == prompt else {
                if case .blocked(let why) = second { errorMessage = why } else {
                    errorMessage = "两次核对状态不一致或已变化，请重新核对；未清除本机待办。"
                }
                return false
            }
            let endedAt = max(clock(), saved.updatedAtMs + 1)
            var next = saved
            next.updatedAtMs = endedAt
            next.localAutoStop = nil
            if prompt.kind == .ota {
                guard let ota = saved.pendingOta else {
                    throw BoardKeyError(code: .invalid, message: "升级待办已变化，请重新核对。")
                }
                next.pendingOta = nil
                next.lastManualExit = BoardManualExitRecord(
                    kind: .ota, transactionId: ota.attemptId, boardId: prompt.boardId,
                    initGeneration: prompt.initGeneration, bootIdAtEnd: fresh.bootId,
                    phoneId: prompt.phoneId, endedAtMs: endedAt,
                    originalPendingOta: ota, originalResetBaseline: nil,
                    localStop: saved.localAutoStop, historicalResultUnknown: true
                )
            } else {
                guard saved.pendingFactoryReset, let baseline = saved.pendingResetBaseline else {
                    throw BoardKeyError(code: .invalid, message: "重置待办已变化，请重新核对。")
                }
                next.pendingFactoryReset = false
                next.resetGeneration = nil
                next.resetBootId = nil
                next.pendingResetBaseline = nil
                next.lastManualExit = BoardManualExitRecord(
                    kind: .reset, transactionId: prompt.transactionId, boardId: prompt.boardId,
                    initGeneration: prompt.initGeneration, bootIdAtEnd: fresh.bootId,
                    phoneId: prompt.phoneId, endedAtMs: endedAt,
                    originalPendingOta: nil, originalResetBaseline: baseline,
                    localStop: saved.localAutoStop, historicalResultUnknown: true
                )
            }
            if let snapshot = BoardHomeSnapshot(status: fresh, receivedAtMs: endedAt,
                                                actionTargetDigest: currentTarget?.digest) {
                next.snapshot = snapshot
                next.phoneId = snapshot.phoneId
            } else {
                next.snapshot = nil
            }
            try store.replace(saved, with: next)
            record = next
            applyStatusSnapshot(fresh)
            snapshotTrusted = next.snapshot != nil
            errorMessage = nil
            notice = "已结束本机本次核对（历史结果仍未知）。未写入车载板，不会自动重发；请人工确认设备版本、权限和车门。"
            if prompt.kind == .ota {
                otaProgress = BoardOtaProgress(
                    phase: .manualVerification("已结束本机核对，历史结果未知；请人工确认设备版本与车门。"),
                    sentBytes: otaProgress.sentBytes, totalBytes: otaProgress.totalBytes
                )
                otaNotice = "已结束本机本次升级核对；未确认成功/回滚/未开始，不会自动重传。"
            } else {
                otaProgress = BoardOtaProgress()
                otaNotice = nil
            }
            return true
        } catch {
            if epoch == connectionEpoch { fail(error) }
            return false
        }
    }
}
