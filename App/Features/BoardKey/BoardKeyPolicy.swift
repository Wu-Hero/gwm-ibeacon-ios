import Foundation
import GWMCore
import GWMKit

extension BoardKeyController {
    // While a transport is unwinding, another controller cannot settle a pre-send read.
    private static var sendingPolicy: Set<UUID> = []

    @discardableResult
    func beginPolicyWrite(_ scope: BoardPendingPolicy.Scope, before: BoardStatus,
                          deviceId: String? = nil, revision: Int? = nil) throws -> BoardPendingPolicy {
        guard let store, let current = record, current.pendingPolicy == nil,
              !current.pendingFactoryReset, current.pendingOta == nil, current.pendingInstallAck == nil,
              current.stagedAdminKeyHex == nil, current.boardId == before.boardId,
              current.phoneId == before.slotDeviceId, !bindingSavePending,
              before.storageState == .ok, before.maintenance == .normal,
              current.pendingCloudOp == nil || scope == .phone,
              let pending = BoardPendingPolicy(scope: scope, before: before, deviceId: deviceId, revision: revision)
        else { throw BoardKeyError(code: .busy, message: "请先核对原设备及上次设置。") }
        var next = current
        next.pendingPolicy = pending
        next.snapshot = nil
        try store.replace(current, with: next)
        record = next
        snapshotTrusted = false
        return pending
    }

    func sendPolicy<T: Sendable>(_ scope: BoardPendingPolicy.Scope, before: BoardStatus,
                                 deviceId: String? = nil, revision: Int? = nil,
                                 request: @MainActor () async throws -> T) async throws -> T {
        let pending = try beginPolicyWrite(scope, before: before, deviceId: deviceId, revision: revision)
        Self.sendingPolicy.insert(pending.id)
        defer { Self.sendingPolicy.remove(pending.id) }
        return try await request()
    }

    func settlePolicy(_ pending: BoardPendingPolicy, read: BoardStatus, list: [BoardBoundDevice]? = nil) -> Bool {
        let rosterTargetMissing: Bool
        if pending.scope == .roster, let targetID = pending.deviceId {
            rosterTargetMissing = !(list?.contains { $0.id == targetID } ?? false)
        } else {
            rosterTargetMissing = false
        }
        guard !Self.sendingPolicy.contains(pending.id), pending == record?.pendingPolicy,
              pending.canResolve(with: read, list: list) else { return false }
        let settled = persistVerifiedSnapshot(read, settling: pending)
        if settled && rosterTargetMissing {
            notice = "上次手机名称修改结果无法确认：目标手机已从完整名单消失，可能已被其他手机解绑。未重发请求。"
        }
        return settled
    }

    enum DistanceDirection: String {
        case unlock, lock

        var title: String { self == .unlock ? "解锁距离" : "闭锁距离" }

        func selecting(_ distance: BoardDistance, in saved: BoardConfig) -> BoardConfig {
            switch self {
            case .unlock: return BoardConfig(unlockDistance: distance, lockDistance: saved.lockDistance)
            case .lock: return BoardConfig(unlockDistance: saved.unlockDistance, lockDistance: distance)
            }
        }
    }

    /// The authenticated slot, never the first row in the management list.
    var currentPhone: BoardBoundDevice? {
        guard hasPolicyProtocol, let s = status, let phone = s.currentDevice,
              !phone.id.isEmpty, phone.id == s.slotDeviceId, phone.connected,
              phone.permissionsKnown, phone.deviceRev > 0 else { return nil }
        return phone
    }

    var confirmedDistances: BoardConfig? {
        guard hasPolicyProtocol, let s = status, let saved = s.savedConfig, saved.isValid,
              let rev = s.configRev, rev > 0 else { return nil }
        return saved
    }

    var distancePendingActivation: Bool {
        guard let saved = confirmedDistances, let s = status else { return false }
        return s.configRev != s.effectiveRev || s.effectiveConfig != saved
    }

    func canSelectDistance(_ distance: BoardDistance, for direction: DistanceDirection) -> Bool {
        guard canEditBoard, currentPhone?.enabled == true, !policyNeedsVerification,
              !distancePendingActivation, let saved = confirmedDistances else { return false }
        return direction.selecting(distance, in: saved).isValid
    }

    func selectDistance(_ distance: BoardDistance, for direction: DistanceDirection) async {
        guard canSelectDistance(distance, for: direction), let saved = confirmedDistances,
              let revision = status?.configRev, let before = status else { return }
        let requested = direction.selecting(distance, in: saved)
        guard requested != saved else { return }
        let epoch = connectionEpoch
        await perform(.config) { service in
            do {
                let reply = try await sendPolicy(.distance, before: before, revision: revision) {
                    try await service.setConfig(requested, expectedRev: revision)
                }
                guard connectionEpoch == epoch else { return }
                let read = try await verifyHome(before, epoch: epoch)
                guard reply == requested, read.savedConfig == requested,
                      read.configRev == revision + 1 else {
                    errorMessage = "距离设置已变化，已读取最新值，请重新选择。"
                    return
                }
                if distancePendingActivation {
                    // The device applies both distances on the next sampling boundary.
                    try await Task.sleep(for: .milliseconds(300))
                    guard connectionEpoch == epoch else { return }
                    let applied = try await verifyHome(before, epoch: epoch)
                    guard applied.configRev == read.configRev, applied.savedConfig == requested else {
                        errorMessage = "其他手机已更改距离，请按最新设置核对。"
                        return
                    }
                }
                notice = distancePendingActivation ? nil : "距离已生效。"
            } catch {
                await recoverPolicyWrite(error, epoch: epoch, list: false)
            }
        }
    }

    func canChangeAutomatic(_ phone: BoardBoundDevice) -> Bool {
        guard canEditPhone, !policyNeedsVerification, unverifiedDeviceID != phone.id,
              phone.permissionsKnown, phone.deviceRev > 0, phone.enabled,
              let s = status, s.cloudRev != nil else { return false }
        // Revoking an existing permission must not require a live vehicle session.
        if phone.autoEnabled {
            guard let pending = record?.pendingCloudOp else { return true }
            return pending.boardId == s.boardId && phone == currentPhone
                && (pending.phoneId == nil || pending.phoneId == phone.id)
        }
        return !phone.blocked && s.targetMatch == .match && s.cloudProvisioned
            && sessionContext.target != nil && sessionContext.isActive && record?.pendingCloudOp == nil
            && confirmedDistances != nil && !distancePendingActivation
    }

    func setAutomatic(_ enabled: Bool) async {
        guard let phone = currentPhone else { return }
        await update(phone, autoEnabled: enabled, fromHome: true)
    }

    func update(_ device: BoardBoundDevice, label: String? = nil, enabled: Bool? = nil,
                autoEnabled: Bool? = nil, fromHome: Bool = false) async {
        guard canEditPhone, let before = status, let cloudRev = before.cloudRev,
              device.permissionsKnown, device.deviceRev > 0, unverifiedDeviceID != device.id else { return }
        if let pending = record?.pendingCloudOp {
            guard fromHome, autoEnabled == false, label == nil, enabled == nil,
                  pending.initGeneration == nil || pending.initGeneration == before.initGeneration,
                  pending.boardId == before.boardId, device == currentPhone,
                  let store, (try? store.load()) == record else { return }
        }
        if enabled == false && !canRemoveAccess(device) {
            errorMessage = "请先用另一台可管理的手机连接并核对，再停用本机。"
            return
        }
        let known = fromHome ? currentPhone : devices.first { $0.id == device.id }
        guard known?.id == device.id, known?.deviceRev == device.deviceRev else {
            errorMessage = "手机记录已变化，请重新核对。"
            return
        }
        if let label, let problem = BoardDeviceLabel.validationError(for: label) {
            errorMessage = problem
            return
        }
        if let autoEnabled {
            guard autoEnabled != device.autoEnabled, canChangeAutomatic(device) else { return }
        }
        let epoch = connectionEpoch
        let target = (enabled == true || autoEnabled == true) ? sessionContext.target : nil
        await perform(.device) { service in
            if let target {
                let fresh = await currentTargetIdentityFresh()
                guard epoch == connectionEpoch, !isExitingFeature else { return }
                guard fresh == target, status?.targetMatch == .match, status?.cloudRev == cloudRev else {
                    status?.targetMatch = .unknown
                    errorMessage = "车辆或账号已切换，请重新核对后再开启。"
                    return
                }
            }
            if let pending = record?.pendingCloudOp {
                let fresh = try await verifyHome(before, epoch: epoch)
                guard !bindingSavePending, fresh.currentDevice == device, record?.pendingCloudOp == pending,
                      let store, try store.load() == record else { throw BoardKeyError(code: .busy) }
            }
            let patch = BoardDevicePatch(
                id: device.id, expectedDeviceRev: device.deviceRev, expectedCloudRev: cloudRev,
                label: label, enabled: enabled, autoEnabled: autoEnabled,
                expectedVin: target?.vin, expectedAccountId: target?.accountId
            )
            let updatesCurrent = device.id == before.slotDeviceId
            do {
                let reply = try await sendPolicy(updatesCurrent ? .phone : .roster, before: before,
                                                 deviceId: device.id, revision: device.deviceRev) {
                    try await service.updateDevice(patch)
                }
                guard connectionEpoch == epoch else { return }
                if updatesCurrent { _ = try await verifyHome(before, epoch: epoch) }
                if !fromHome { try await reloadDevices(using: service) }
                guard epoch == connectionEpoch, record?.pendingPolicy == nil else { return }
                let read = fromHome ? currentPhone : devices.first { $0.id == device.id }
                guard let read, read.id == device.id, read.permissionsKnown,
                      reply.id == device.id, read.deviceRev == reply.deviceRev, read.deviceRev > device.deviceRev,
                      label == nil || label == read.label, enabled == nil || enabled == read.enabled,
                      autoEnabled == nil || autoEnabled == read.autoEnabled else {
                    errorMessage = "未能确认手机设置，已读取板端最新状态。"
                    return
                }
                if fromHome, let index = devices.firstIndex(where: { $0.id == read.id }) {
                    devices[index] = read
                }
                notice = label != nil ? "名称已保存。" : "手机设置已核对。"
            } catch {
                await recoverPolicyWrite(error, epoch: epoch, list: !fromHome)
            }
        }
    }

    private func verifyHome(_ before: BoardStatus, epoch: UUID) async throws -> BoardStatus {
        let read = try await readHomeStatus().status
        guard connectionEpoch == epoch else { throw BoardKeyError(code: .cancelled) }
        guard record?.pendingPolicy == nil, !bindingSavePending,
              read.boardId == before.boardId, read.bootId == before.bootId,
              read.initGeneration == before.initGeneration, read.slotDeviceId == before.slotDeviceId,
              read.cloudRev == before.cloudRev, read.hasCompletePolicy, read.storageState == .ok,
              read.maintenance == .normal, currentPhone != nil else {
            incompletePolicy = true
            throw BoardKeyError(code: .cancelled, message: "设备或车辆已变化，请重新核对。")
        }
        return read
    }

    /// A rejected write can be reconciled with reads, never a second write.
    func recoverPolicyWrite(_ error: Error, epoch: UUID, list: Bool) async {
        guard connectionEpoch == epoch, connected, !isExitingFeature, let service else { return }
        if let boardError = error as? BoardKeyError, boardError.isBoardErrorReply {
            if policyNeedsVerification { _ = try? await readHomeStatus() }
            if list, epoch == connectionEpoch { try? await reloadDevices(using: service) }
        }
        guard connectionEpoch == epoch, !isExitingFeature else { return }
        notice = nil
        errorMessage = policyNeedsVerification || unverifiedDeviceID != nil
            ? "保存结果待核对，请重新读取设置。不会自动重发。" : message(error)
    }

    func canRemoveAccess(_ phone: BoardBoundDevice) -> Bool {
        guard let me = currentPhone, me.enabled, !me.id.isEmpty else { return false }
        return canManage(phone) && me.id != phone.id && !phone.connected
    }

    func canManage(_ phone: BoardBoundDevice) -> Bool {
        canEditBoard && phone.permissionsKnown && phone.deviceRev > 0
            && devices.contains { $0.id == phone.id && $0.deviceRev == phone.deviceRev }
    }

    func startTrial(confirmed: Bool) async {
        guard confirmed, canEditBoard, let before = status, before.trialState == .unverified,
              before.cloudProvisioned, before.controlReady == true, before.flow?.tripped == false,
              before.targetMatch == .match, record?.pendingCloudOp == nil,
              let target = sessionContext.target else { return }
        let epoch = connectionEpoch
        await perform(.trial) { service in
            let fresh = await currentTargetIdentityFresh()
            guard connectionEpoch == epoch else { return }
            guard fresh == target else {
                status?.targetMatch = .unknown
                errorMessage = "车辆或账号已切换，请重新核对后开始试用。"
                return
            }
            let start = clock()
            do {
                try await sendPolicy(.trial, before: before) {
                    try await service.startTrial(startedAtMs: start)
                }
                guard connectionEpoch == epoch else { return }
                let read = try await verifyHome(before, epoch: epoch)
                guard read.trialState == .active, read.trialStartedAtMs == start else {
                    errorMessage = "未能确认常驻试用的开始时间，请重新核对。"
                    return
                }
                notice = "已开始一个月的常驻试用，请按运营商账期核对用量。"
            } catch {
                await recoverPolicyWrite(error, epoch: epoch, list: false)
            }
        }
    }

    func endTrial() async {
        guard canEditBoard, let before = status, before.trialState == .active else { return }
        let epoch = connectionEpoch
        await perform(.trial) { service in
            do {
                try await sendPolicy(.trial, before: before) {
                    try await service.endTrial()
                }
                guard connectionEpoch == epoch else { return }
                let read = try await verifyHome(before, epoch: epoch)
                guard read.trialState == .ended, read.trialStartedAtMs == before.trialStartedAtMs else {
                    errorMessage = "未能确认试用已结束，请重新核对。"
                    return
                }
                notice = "已结束常驻试用，后续按需联网。流量保护不变。"
            } catch {
                await recoverPolicyWrite(error, epoch: epoch, list: false)
            }
        }
    }

    func acknowledgeQuota() async {
        guard canEditBoard, let before = status, before.flow?.tripped == true else { return }
        let epoch = connectionEpoch
        await perform(.ackQuota) { service in
            do {
                try await sendPolicy(.quota, before: before) {
                    try await service.acknowledgeQuotaTrip()
                }
                guard connectionEpoch == epoch else { return }
                let read = try await verifyHome(before, epoch: epoch)
                guard read.flow?.tripped == false else {
                    errorMessage = "流量仍处于停用状态，请重新核对。"
                    return
                }
                notice = "已核对流量停用解除，运营商套餐额度不变。"
            } catch {
                await recoverPolicyWrite(error, epoch: epoch, list: false)
            }
        }
    }
}
