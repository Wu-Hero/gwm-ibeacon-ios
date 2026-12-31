import Foundation
import GWMCore
import GWMKit
import Observation

enum BoardPairHandoverStage: Equatable, Sendable {
    case idle
    case windowOpen(deadlineMs: Int64)
    case awaitingReadback
}

@MainActor @Observable
final class BoardKeyController {
    enum Phase: Equatable {
        case idle
        case connecting
        case needsBinding
        case ready
        case failed(String)

        var title: String {
            switch self {
            case .idle: return "未连接"
            case .connecting: return "正在连接…"
            case .needsBinding: return "等待绑定"
            case .ready: return "已连接"
            case .failed(let message): return "不可用：\(message)"
            }
        }
    }

    /// Only one foreground operation may own the management link at a time.
    enum Operation: Equatable, Sendable {
        case connect, bind, refresh
        case provision, clearCloud, ackQuota, cloudReconcile
        case ota, otaVerify, manualExit, localStop
        case config, device, pair, reset, logs, curve
    }

    // MARK: - Observable UI state (all rendering reads in-memory state only, never SessionStore)

    var phase: Phase = .idle
    var managementMode: BoardManagementMode?
    var status: BoardStatus?

    func canUseRecord(_ saved: BoardKeyRecord?) -> Bool {
        guard let saved else { return false }
        return managementMode == .bonded || saved.stagedAdminKeyHex == nil
    }
    var statusReadAtMs: Int64?
    var incompletePolicy = false
    var policyNeedsVerification: Bool { incompletePolicy || record?.pendingPolicy != nil }
    var unverifiedDeviceID: String? {
        guard let pending = record?.pendingPolicy, pending.requiresList else { return nil }
        return pending.deviceId
    }
    var devices: [BoardBoundDevice] = []
    var logPager = BoardLogPager()
    var pairHandoverStage: BoardPairHandoverStage = .idle
    var handoverText: String {
        managementMode == .bonded ? BoardKeyCopy.bondedHandover : BoardKeyCopy.handover
    }
    var pairWindowNote: String?
    var pairExpiresAtMs: Int64? {
        if case .windowOpen(let deadlineMs) = pairHandoverStage { return deadlineMs }
        return nil
    }
    var pairWindowTrackingActive: Bool { pairHandoverStage != .idle }
    var pairPendingReadback: Bool { pairHandoverStage == .awaitingReadback }
    var errorMessage: String?
    var notice: String?
    var activeOperation: Operation?
    var expectedDisconnectNote: String?
    var lastEventText: String?
    @ObservationIgnored var actionRefreshTask: Task<Void, Never>?
    private var actionTarget: BoardCloudTargetIdentity?
    private var targetEpoch = UUID()
    var sessionContext: BoardSessionContext = .signedOut
    var externalIdentity: ProjectionIdentity?
    var lastCloudOutcome: BoardCloudWriteOutcome?
    var bindingSavePending = false

    var otaProgress = BoardOtaProgress()
    var firmwareImage: BoardFirmwareImage?
    var otaNotice: String?
    /// Injectable timing for OTA reconnect polling (tests shorten without sleeping seconds).
    var otaVerifyMaxAttempts = 8
    var otaVerifyIntervalNs: UInt64 = 2_000_000_000

    var rssiCurveState: BoardRssiCurveState = .idle
    var rssiSamples: [BoardRssiSample] = []
    var lastRssiSampleAtPhoneMs: Int64?
    var curveNotice: String?

    var record: BoardKeyRecord?
    var logs: [BoardLogItem] { logPager.items }

    // MARK: - Internals (module-visible for focused extension files)

    let layout: StorageLayout?
    let store: BoardKeyStore?
    let makeLink: @Sendable () -> any BoardConnection
    let clock: @MainActor () -> Int64
    var service: BoardKeyService?
    let controlCredential: String?

    @ObservationIgnored var sessionObservationTask: Task<Void, Never>?
    @ObservationIgnored var otaCancelBox: BoardCancelBox?
    @ObservationIgnored var exitBox = BoardCancelBox()
    @ObservationIgnored var pairBaselineDeviceIds: Set<String> = []
    @ObservationIgnored var sessionReadToken = UUID()
    var snapshotTrusted = true
    var phonesVisible = false
    @ObservationIgnored var connectionEpoch = UUID()
    @ObservationIgnored var isExitingFeature = false
    @ObservationIgnored var timeTracker = BoardTimeTracker()
    @ObservationIgnored var eventRefreshInFlight = false

    init(
        layout: StorageLayout?,
        makeLink: @escaping @Sendable () -> any BoardConnection = { CoreBluetoothBoardConnection() },
        clock: @escaping @MainActor () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
        externalIdentity: ProjectionIdentity? = nil,
        controlCredential: String? = nil
    ) {
        self.layout = layout
        self.store = layout.map { BoardKeyStore(layout: $0) }
        self.makeLink = makeLink
        self.clock = clock
        self.externalIdentity = externalIdentity
        if let controlCredential {
            self.controlCredential = controlCredential
        } else {
            let raw = Bundle.main.object(forInfoDictionaryKey: "GWMControlCredential") as? String
            self.controlCredential = (raw?.hasPrefix("$(") == true || raw?.hasPrefix("${") == true || raw?.hasPrefix("<") == true) ? nil : raw
        }
    }

    // MARK: - Derived in-memory state

    var connected: Bool { service != nil && phase == .ready }
    var isUiBusy: Bool { activeOperation != nil }
    var hasPolicyProtocol: Bool { status?.caps == 3 }
    var hasUpgradeProtocol: Bool { status?.isModernBoard == true }
    var resetPendingVerification: Bool { record?.pendingFactoryReset == true }
    var requiresRePairing: Bool {
        resetPendingVerification || (record?.pendingOta?.firstInstall == true && record?.pendingOta?.otaEndSent == true)
    }
    var canBeginMaintenance: Bool { canManageCurrentBinding && record?.pendingCloudOp == nil }
    private var canManageCurrentBinding: Bool {
        connected && !isUiBusy && !bindingSavePending && !isExitingFeature && !requiresRePairing
            && record?.boardId != nil && status?.boardId == record?.boardId && canUseRecord(record)
            && record?.pendingOta == nil && record?.pendingInstallAck == nil && !policyNeedsVerification
    }
    var canCancelPair: Bool {
        canBeginMaintenance && status?.hasCompletePolicy == true && status?.storageState == .ok
            && (status?.maintenance == .normal || status?.maintenance == .pair)
            && pairExpiresAtMs != nil
    }
    var canEditBoard: Bool { canEditPhone && record?.pendingCloudOp == nil }
    var canEditPhone: Bool {
        canManageCurrentBinding && status?.hasCompletePolicy == true && status?.storageState == .ok
            && status?.maintenance == .normal && currentPhone?.enabled == true && currentPhone?.blocked == false
            && !pairWindowTrackingActive
    }

    var nowMs: Int64 { clock() }

    var canProvisionCloud: Bool {
        canEditBoard && sessionContext.canProvisionCredentials && cloudConfirmation != nil
            && status?.maintenance == .normal && record?.pendingCloudOp == nil
    }

    var provisionBlockReason: String? {
        if !connected { return "请先连接车载板。" }
        if !hasPolicyProtocol { return "当前固件不支持新版设置，请先查看升级说明。" }
        if record?.pendingCloudOp != nil { return "请先核对上次写入结果。" }
        if !sessionContext.isActive { return "App 当前未登录，请先在 App 完成登录。" }
        if !sessionContext.hasVehicle { return "请先在 App 中选择车辆。" }
        if !sessionContext.canProvisionCredentials { return "车辆授权不完整，请重新登录并完成车控授权。" }
        if let maintenance = status?.maintenance, maintenance != .normal { return "板端处于\(maintenance.title)维护状态，暂不能写入。" }
        if status?.storageState == .degraded { return "设备存储异常，已暂停写入。" }
        return nil
    }

    var canClearCloud: Bool {
        canEditBoard && cloudConfirmation != nil && status?.maintenance == .normal && record?.pendingCloudOp == nil
    }

    var canFactoryReset: Bool {
        canEditBoard && status?.hasUpgradeBaseline == true && record?.pendingInstallAck == nil
    }

    var canUpgradeNow: Bool {
        canBeginMaintenance && hasUpgradeProtocol && status?.hasUpgradeBaseline == true
            && firmwareImage != nil && record?.pendingInstallAck == nil
    }

    var pairCountdownText: String {
        guard let deadline = pairExpiresAtMs else { return "--" }
        let remain = max(0, deadline - clock())
        return String(format: "%d:%02d", remain / 60000, (remain / 1000) % 60)
    }

    var vehicleTargetSummary: String {
        guard let s = status else { return "未读取板端车辆配置状态" }
        if !s.isModernBoard {
            return s.cloudProvisioned ? "旧固件报告已写入凭据（无法可靠核对目标车）" : "旧固件未写入云端凭据"
        }
        let hint = s.vehicleHint.map { "（尾号 \($0)）" } ?? ""
        guard s.cloudProvisioned else { return "尚未写入车辆配置" }
        switch s.targetMatch {
        case .match: return "与当前车辆一致\(hint)"
        case .mismatch: return "与当前车辆不一致\(hint)"
        case .unknown, .none: return "尚未核对\(hint)"
        }
    }

    var currentPhoneSummary: String {
        if policyNeedsVerification { return "手机待核对" }
        guard let phone = currentPhone else { return connected ? "手机待核对" : "未连接" }
        return "\(phone.label) · 尾号 \(phone.id.suffix(4))"
    }

    var autoControlAllowed: Bool {
        connected && status?.hasCompletePolicy == true && currentPhone?.autoEnabled == true
            && currentPhone?.enabled == true && currentPhone?.blocked == false && !requiresRePairing
            && record?.pendingOta == nil && record?.pendingCloudOp == nil && !pairWindowTrackingActive
            && status?.pdpOnline == true && status?.hasCurrentAuthorizations == true
            && status?.maintenance == .normal && status?.storageState == .ok
            && status?.cloudProvisioned == true && status?.controlReady == true
            && status?.targetMatch == .match && status?.flow?.tripped == false
            && !policyNeedsVerification && confirmedDistances != nil && !distancePendingActivation
    }

    var flowProtectionWarning: String? {
        guard status?.flow?.tripped == true else { return nil }
        return "流量保护已暂停自动解闭锁，请立即确认车门。核对运营商余量后再解除。"
    }

    var autoControlSummary: String {
        guard connected, let s = status else { return "连接后可核对" }
        if !hasPolicyProtocol { return "当前固件不支持新版设置" }
        if s.flow?.tripped == true { return flowProtectionWarning ?? "流量保护已暂停自动解闭锁，请立即确认车门。" }
        if localAutoStopConfirmed { return "本机自动权限已读回确认关闭；升级/重置核对仍待处理。" }
        if localAutoStopPendingOrUncertain { return "本机自动权限关闭结果待核对；请确认车门，不会自动重发。" }
        if resetPendingVerification || record?.pendingOta != nil { return "维护结果待核对，请查看固件与重置。" }
        if record?.pendingCloudOp != nil { return "车辆写入待核对，请查看连接与车辆。" }
        if policyNeedsVerification { return "上次设置待核对，不会自动重发。" }
        if s.maintenance != .normal { return "维护中，自动控制暂停" }
        if s.storageState != .ok { return "存储状态异常或未知" }
        if confirmedDistances == nil { return "距离设置待核对" }
        if distancePendingActivation { return "距离已保存，等待生效" }
        guard let phone = currentPhone else { return "当前手机权限待核对" }
        if !phone.enabled { return "当前手机已停用" }
        if !s.cloudProvisioned { return "请先在设备管理中写入车辆配置。" }
        if s.targetMatch != .match { return "请先核对车辆，开关不会随 App 换车。" }
        if !phone.autoEnabled { return "本机自动解闭锁已关闭" }
        if s.pdpOnline == false { return "4G 当前离线，请检查信号和套餐。" }
        if !s.hasCurrentAuthorizations { return "自动功能已开启，板端授权待核对" }
        return autoControlAllowed ? "靠近解锁，离开闭锁" : "自动功能已开启，当前暂不可用"
    }

    private var networkVisit: UUID?
    private var networkRequest: UUID?
    private var networkVerified = false
    var networkReading: Bool { networkRequest != nil }
    var networkPageCurrent: Bool { connected && networkVerified && !networkReading }

    func enterNetworkPage(_ visit: UUID) async {
        guard !Task.isCancelled, networkVisit != visit else { return }
        networkVisit = visit
        networkRequest = nil
        await refreshNetworkPage(visit)
    }

    func leaveNetworkPage(_ visit: UUID) {
        guard networkVisit == visit else { return }
        networkVisit = nil
        networkRequest = nil
        networkVerified = false
    }

    func refreshNetworkPage(_ visit: UUID) async {
        guard networkVisit == visit, !networkReading else { return }
        networkVerified = false
        guard connected, !isUiBusy, !isExitingFeature, !Task.isCancelled else { return }
        let request = UUID()
        networkRequest = request
        defer { if networkRequest == request { networkRequest = nil } }
        guard let read = try? await lightStatus(), networkRequest == request, networkVisit == visit,
              !Task.isCancelled, read.hasCompletePolicy, read.maintenance == .normal else { return }
        applyStatusSnapshot(read)
        if read.targetMatch != .match || read.lastAction == nil { clearPersistedSnapshotLastAction() }
        if let pending = record?.pendingPolicy, pending.scope == .quota {
            guard settlePolicy(pending, read: read) else { return }
        }
        networkVerified = true
    }

    var networkModeSummary: String? {
        guard networkPageCurrent, !policyNeedsVerification, let status else { return nil }
        return status.networkMode == .resident ? "常驻" : "未报告联网模式，请升级固件"
    }

    var networkStatusSummary: String {
        if networkVisit != nil && !networkPageCurrent {
            return networkReading ? "正在读取设备状态…" : "网络状态待核对，请重新读取"
        }
        guard connected, !policyNeedsVerification, let s = status, let online = s.pdpOnline else { return "未知，待核对" }
        let connection = online ? "数据连接在线" : "数据连接离线"
        if s.flow?.tripped == true { return "\(connection) · 已触发流量保护" }
        return online ? connection : "\(connection)，请检查信号和套餐"
    }

    var nextStepText: String {
        if requiresRePairing { return "换代或重置待核对，请连接原板；仅在系统配对失效时重新配对。" }
        if phase == .needsBinding { return "旧版车载板需要管理绑定，请先核对实物。" }
        if phase == .connecting { return "请保持手机靠近车载板。" }
        if !connected { return "请开启蓝牙并靠近已配对的车载板。" }
        if !hasPolicyProtocol { return "请先查看设备管理中的固件升级说明。" }
        return autoControlSummary
    }

    var bootSummaryText: String? {
        timeTracker.bootSummary(nowMs: clock())
    }

    var offlineSnapshot: BoardHomeSnapshot? {
        guard !connected, phase != .needsBinding, snapshotTrusted, !bindingSavePending, !policyNeedsVerification,
              let record, !requiresRePairing, canUseRecord(record),
              record.pendingCloudOp == nil, let cached = record.snapshot, cached.distances.isValid,
              cached.receivedAtMs > 0, cached.receivedAtMs <= clock(),
              cached.boardId == record.boardId, cached.phoneId == record.phoneId else { return nil }
        guard sessionContext.isActive, let target = sessionContext.target,
              cached.actionTargetDigest == target.digest else { return cached.clearingLastAction() }
        return cached
    }

    var diagnosticExportJSON: String {
        let appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0.0"
        let curveStatus = BoardRssiCurveEvaluator.evaluate(
            state: rssiCurveState, lastSampleAtPhoneMs: lastRssiSampleAtPhoneMs,
            nowMs: clock(), samples: rssiSamples
        )
        let input = BoardDiagnosticExportInput(
            appVersion: appVersion, status: status, devices: devices,
            samples: rssiSamples, curveHealthy: curveStatus.isHealthy, logs: logPager.items,
            capturedAtMs: clock(), statusReadAtMs: statusReadAtMs,
            pagerHasMore: logPager.hasMore, pagerGap: logPager.gap,
            pagerBootId: logPager.bootId, pagerOldestSeq: logPager.oldestSeq,
            pagerSnapshotSeq: logPager.snapshotSeq, devicesLoaded: phonesVisible
        )
        return BoardDiagnosticExport.makeJSON(input: input)
    }

    // MARK: - Link creation & events

    func currentPeripheralUUIDString() -> String? {
        service?.link.connectedPeripheralIdentifier
    }

    func makeAndBindLink() -> any BoardConnection {
        let link = makeLink()
        if let core = link as? CoreBluetoothBoardConnection {
            let epoch = connectionEpoch
            core.preferredPeripheralIdentifier = requiresRePairing ? nil : record?.peripheralId
            core.onDisconnected = { [weak self, weak core] in
                Task { @MainActor in
                    guard let self, let core, self.connectionEpoch == epoch, (self.service?.link as? CoreBluetoothBoardConnection) === core else { return }
                    self.handleLinkDropped()
                }
            }
            core.onEvent = { [weak self, weak core] event in
                Task { @MainActor in
                    guard let self, let core, self.connectionEpoch == epoch, self.connected, (self.service?.link as? CoreBluetoothBoardConnection) === core else { return }
                    self.handleBoardEvent(event, epoch: epoch)
                }
            }
        }
        return link
    }

    func handleLinkDropped() {
        guard service != nil else { return }
        let expected = expectedDisconnectNote
        if activeOperation == .ota || activeOperation == .otaVerify {
            otaProgress.phase = .pendingVerification("升级中断，请重新连接核对，不会自动重传。")
        }
        if let store, let updated = try? store.load() { record = updated }
        releaseSession(preservePairHandover: pairHandoverStage != .idle)
        notice = expected ?? "连接已断开。请重新连接核对，不会自动重传写入。"
    }

    func handleBackgroundReconnectFailure(service svc: BoardKeyService, epoch: UUID, message text: String) async {
        guard connectionEpoch == epoch, service != nil, !isExitingFeature else { return }
        let handoverFailed = pairHandoverStage != .idle
        handleLinkDropped()
        if handoverFailed {
            resetPairHandover(note: "未确认新增手机：重新连接失败，未核对名单。")
            notice = "未确认新增手机：重新连接失败，未核对名单。"
        } else {
            notice = "重新连接失败：\(text)。请重新连接核对，不会自动重传写入。"
        }
        await svc.close()
    }

    var liveActionSummary: String? {
        guard connected, !policyNeedsVerification, !bindingSavePending, !requiresRePairing,
              record?.pendingCloudOp == nil, record?.pendingOta == nil,
              let s = status, s.hasCompletePolicy, s.storageState == .ok, s.maintenance == .normal,
              s.boardId == record?.boardId, s.slotDeviceId == record?.phoneId,
              s.targetMatch == .match, s.cloudProvisioned, sessionContext.isActive,
              let target = sessionContext.target, target == actionTarget, let action = s.lastAction else { return nil }
        return lastEventText ?? action.summary
    }

    // Events carry no target. They may prompt one local read, never provide the displayed result.
    private func scheduleActionRead() {
        guard liveActionReadAllowed, actionRefreshTask == nil, !isUiBusy, !networkReading else { return }
        let epoch = connectionEpoch, identity = targetEpoch
        actionRefreshTask = Task { [weak self] in
            guard let self, epoch == self.connectionEpoch, identity == self.targetEpoch else { return }
            defer { if epoch == self.connectionEpoch && identity == self.targetEpoch { self.actionRefreshTask = nil } }
            guard let read = try? await self.lightStatus(), self.liveActionReadAllowed else { return }
            self.applyStatusSnapshot(read)
            self.lastEventText = self.status?.lastAction?.summary
            if read.hasCompletePolicy { self.persistVerifiedSnapshot(read) }
            else { self.clearPersistedSnapshotLastAction() }
        }
    }

    private var liveActionReadAllowed: Bool {
        connected && !policyNeedsVerification && !bindingSavePending && sessionContext.isActive
            && sessionContext.target != nil && status?.targetMatch == .match && status?.cloudProvisioned == true
            && status?.maintenance == .normal && record?.pendingCloudOp == nil && record?.pendingOta == nil
            && !requiresRePairing
    }

    /// One BLE read only. The caller owns presentation; this cannot settle any journal entry.
    func lightStatus() async throws -> BoardStatus {
        guard connected, !isUiBusy, !isExitingFeature, let service, let before = status,
              let saved = record, saved.boardId == before.boardId, let board = before.boardId,
              let phone = before.slotDeviceId, phone == saved.phoneId, let generation = before.initGeneration
        else { throw BoardKeyError(code: .busy) }
        let epoch = connectionEpoch, identity = targetEpoch, target = sessionContext.target
        var read = try await service.status(expectedVin: target?.vin, expectedAccountId: target?.accountId)
        guard epoch == connectionEpoch, !isExitingFeature, !Task.isCancelled else { throw BoardKeyError(code: .cancelled) }
        let current = await currentTargetIdentityFresh()
        guard epoch == connectionEpoch, identity == targetEpoch, target == current, connected,
              !isUiBusy, !Task.isCancelled, !isExitingFeature, record == saved, status == before,
              read.boardId == board, read.slotDeviceId == phone, read.initGeneration == generation,
              let cloud = read.cloudRev, cloud >= (before.cloudRev ?? 0),
              read.bootId == before.bootId, read.initialized, read.storageState == .ok else {
            throw BoardKeyError(code: .cancelled)
        }
        if target == nil { read.targetMatch = .unknown }
        if read.targetMatch != .match { read.lastAction = nil }
        return read
    }

    func handleBoardEvent(_ event: BoardEvent, epoch: UUID? = nil) {
        guard epoch == nil || epoch == connectionEpoch else { return }
        switch event.kind {
        case .device:
            schedulePassiveDeviceRefresh()
        case .proximity:
            scheduleActionRead()
        case .quota:
            if let tripped = event.tripped { status?.flow?.tripped = tripped }
            if event.tripped == true {
                notice = flowProtectionWarning ?? "流量保护已暂停自动解闭锁，请立即确认车门。核对运营商余量后再解除。"
            }
        case .rssiTrace:
            guard rssiCurveState == .waiting || rssiCurveState == .live else { return }
            let stamp = clock()
            if let sample = BoardRssiSample(event: event, atMs: stamp) {
                appendRssiSample(sample)
                lastRssiSampleAtPhoneMs = stamp
                rssiCurveState = .live
            }
        }
    }

    private func appendRssiSample(_ sample: BoardRssiSample) {
        rssiSamples.append(sample)
        if rssiSamples.count > 180 {
            rssiSamples.removeFirst(rssiSamples.count - 180)
        }
    }

    private func schedulePassiveDeviceRefresh() {
        guard connected, activeOperation == nil, !eventRefreshInFlight, let svc = service,
              phonesVisible, hasPolicyProtocol, !pairWindowTrackingActive, !devices.isEmpty else { return }
        eventRefreshInFlight = true
        let epoch = connectionEpoch
        let prior = record
        Task { [weak self] in
            let list = try? await svc.devices()
            guard let self, self.connectionEpoch == epoch else { return }
            self.eventRefreshInFlight = false
            guard self.connectionEpoch == epoch, self.phase == .ready, !self.isUiBusy,
                  !self.pairWindowTrackingActive, self.record == prior, prior?.pendingPolicy == nil, let list else { return }
            self.devices = list
        }
    }

    // MARK: - Connection lifecycle

    func connect() async {
        guard activeOperation == nil, phase != .ready, !isExitingFeature else { return }
        guard let store else {
            phase = .failed("无法保存车载板记录，请检查本机存储。")
            return
        }
        if service != nil {
            let old = releaseSession()
            Task { await old?.close() }
        }
        connectionEpoch = UUID()
        let epoch = connectionEpoch
        exitBox = BoardCancelBox()
        bindingSavePending = false
        errorMessage = nil
        notice = nil
        activeOperation = .connect
        defer { if epoch == connectionEpoch { activeOperation = nil } }
        do {
            record = try store.load()
        } catch {
            phase = .failed("本机车载板记录读取失败，未删除原记录。")
            errorMessage = phase.title
            snapshotTrusted = false
            return
        }
        let svc = BoardKeyService(link: makeAndBindLink())
        service = svc
        phase = .connecting
        do {
            try await svc.open()
            guard epoch == connectionEpoch else { return }
            let mode = try await svc.beginManagement(record: record)
            guard epoch == connectionEpoch, !isExitingFeature else { return }
            managementMode = mode
            if mode == .needsLegacyBinding {
                snapshotTrusted = false
                phase = .needsBinding
                if pairHandoverStage != .idle {
                    resetPairHandover(note: "未确认新增手机：旧板认证未通过，未核对名单。")
                }
                notice = "旧版车载板需要管理绑定。请核对实物，原记录会保留。"
                return
            }
            try await finishAuthentication(svc, epoch: epoch)
        } catch {
            await failConnection(error, epoch: epoch)
        }
    }

    private func failConnection(_ error: Error, epoch: UUID) async {
        guard epoch == connectionEpoch else { return }
        let hadHandover = pairHandoverStage != .idle
        let old = releaseSession()
        phase = .failed(message(error))
        errorMessage = message(error)
        if hadHandover { pairWindowNote = "未确认新增手机：重新连接失败，未核对名单。" }
        await old?.close()
    }

    /// User has just confirmed the physical board. Persist the candidate BEFORE setAdminKey,
    /// so loss of its reply (or app termination) only requires authentication, not another write.
    func bindNewBoard() async {
        guard !isUiBusy, !isExitingFeature, let service, let store, phase == .needsBinding, managementMode == .needsLegacyBinding else { return }
        let epoch = connectionEpoch
        activeOperation = .bind
        defer { if epoch == connectionEpoch { activeOperation = nil } }
        errorMessage = nil
        snapshotTrusted = false
        do {
            var staged = record ?? BoardKeyRecord(updatedAtMs: clock())
            let key = staged.stagedAdminKeyHex ?? BoardKeyAuth.generateAdminKeyHex()
            staged.stagedAdminKeyHex = key
            try store.replace(record, with: staged)
            record = staged
            try await service.bindAdminKey(key)
            guard epoch == connectionEpoch else { return }
            let mode = try await service.beginManagement(record: staged)
            guard epoch == connectionEpoch, !isExitingFeature else { return }
            guard mode == .legacy else { throw BoardKeyError(code: .authRequired) }
            managementMode = mode
            try await finishAuthentication(service, epoch: epoch)
        } catch {
            await failConnection(error, epoch: epoch)
        }
    }

    private func finishAuthentication(_ svc: BoardKeyService, epoch: UUID) async throws {
        let read = try await readHomeStatus()
        guard epoch == connectionEpoch else { return }
        let s = read.status
        if managementMode == .bonded, record == nil {
            guard let store, let snapshot = BoardHomeSnapshot(status: s, receivedAtMs: clock(),
                    actionTargetDigest: actionTarget?.digest) else {
                throw BoardKeyError(code: .invalid, message: "未读到完整设备状态，未创建本机记录。")
            }
            var first = BoardKeyRecord(peripheralId: currentPeripheralUUIDString(), updatedAtMs: clock(),
                                       boardId: snapshot.boardId)
            first.phoneId = snapshot.phoneId
            first.snapshot = snapshot
            try store.replace(nil, with: first)
            record = first
        } else if managementMode == .legacy, let key = record?.stagedAdminKeyHex {
            try saveVerifiedBinding(s, legacyKey: key)
        } else if managementMode == .bonded,
                  (record?.pendingOta?.firstInstall == true && record?.pendingOta?.otaEndSent == true) ||
                  (resetPendingVerification && s.initGeneration != record?.resetGeneration) {
            try saveVerifiedBinding(s, legacyKey: nil)
        } else if let current = record, current.boardId == nil, let board = read.status.boardId,
                let store, read.status.hasUpgradeBaseline,
                current.pendingCloudOp?.boardId == board || read.status.caps == 2 {
            // Legacy records can establish the board now, but not the phone used for an old send.
            var bound = current
            bound.boardId = board
            try store.replace(current, with: bound)
            record = bound
        } else if record?.pendingPolicy == nil, record?.pendingCloudOp == nil {
            persistVerifiedSnapshot(read.status)
        }
        phase = .ready
        snapshotTrusted = !bindingSavePending && record?.pendingPolicy == nil
        if read.status.caps == 3, read.status.maintenance != .pair {
            do { try await svc.subscribeEventsWithRetry() }
            catch {
                guard epoch == connectionEpoch else { return }
                errorMessage = "事件订阅失败，请重新连接。"
            }
        }
        guard epoch == connectionEpoch else { return }
        await reconcilePersistedMetadataIfNeeded(read)
        guard epoch == connectionEpoch, !isExitingFeature else { return }
        await resolvePairHandover(svc, status: read.status, epoch: epoch)
    }

    /// Invalidate synchronously before suspending; an old operation can never release a newer owner's lock.
    @discardableResult
    private func releaseSession(preservePairHandover: Bool = false) -> BoardKeyService? {
        networkRequest = nil
        networkVerified = false
        actionRefreshTask?.cancel()
        actionRefreshTask = nil
        actionTarget = nil
        connectionEpoch = UUID()
        exitBox.cancel()
        otaCancelBox?.cancel()
        otaCancelBox = nil
        let old = service
        service = nil
        managementMode = nil
        phase = .idle
        activeOperation = nil
        status = nil
        devices = []
        logPager = BoardLogPager()
        lastCloudOutcome = nil
        lastEventText = nil
        timeTracker.reset()
        rssiCurveState = .stopped
        rssiSamples = []
        lastRssiSampleAtPhoneMs = nil
        curveNotice = nil
        eventRefreshInFlight = false
        if !preservePairHandover || isExitingFeature || pairHandoverStage == .idle {
            pairHandoverStage = .idle
            pairBaselineDeviceIds.removeAll()
            pairWindowNote = nil
        }
        expectedDisconnectNote = nil
        return old
    }

    func disconnect() async {
        let hadHandover = pairHandoverStage != .idle
        let old = releaseSession()
        if hadHandover { pairWindowNote = "未确认新增手机：已断开连接，未核对名单。" }
        await old?.close()
    }

    // MARK: - Root session ownership (child pushes never disconnect; leaving root does)

    func rootAppeared() {
        guard sessionObservationTask == nil else { return }
        isExitingFeature = false
        startSessionObservationIfNeeded()
        guard phase == .idle, record == nil, let store else { return }
        do { record = try store.load() } catch {
            phase = .failed("本机车载板记录读取失败，请检查存储。")
            return
        }
        guard record != nil, !requiresRePairing else { return }
        let epoch = connectionEpoch
        Task { [weak self] in
            guard let self, epoch == self.connectionEpoch, !self.isExitingFeature else { return }
            await self.connect()
        }
    }

    func rootNavigationEvent(leftRoot: Bool) {
        if leftRoot {
            exitBoardKeyFeature()
        }
        // Pushing a child route (leftRoot == false) never disconnects.
    }

    func exitBoardKeyFeature() {
        guard !isExitingFeature else { return }
        isExitingFeature = true
        exitBox.cancel()
        otaCancelBox?.cancel()
        sessionObservationTask?.cancel()
        sessionObservationTask = nil

        if case .uploading = otaProgress.phase {
            // Pre-commit upload cancelled via cancel box + link close; service will send ota.abort (link still open briefly).
            otaProgress = BoardOtaProgress(phase: .failed("已离开页面并取消上传（未确认完成）"), sentBytes: otaProgress.sentBytes, totalBytes: otaProgress.totalBytes)
        } else if otaProgress.isActive {
            otaProgress = BoardOtaProgress(
                phase: .pendingVerification("设备可能仍在重启，重新连接后请核对升级结果。"),
                sentBytes: otaProgress.sentBytes, totalBytes: otaProgress.totalBytes
            )
        }

        let closingService = releaseSession()
        Task { await closingService?.close() }
    }

    func startSessionObservationIfNeeded() {
        guard sessionObservationTask == nil else { return }
        sessionObservationTask = Task { [weak self] in
            for await _ in VehicleObservationService.changes() {
                if Task.isCancelled { break }
                await self?.handleObservedSessionChange()
            }
        }
    }

    func updateExternalIdentity(_ identity: ProjectionIdentity?) {
        if externalIdentity != identity { invalidateActionIdentity() }
        externalIdentity = identity
        Task { [weak self] in
            await self?.handleObservedSessionChange()
        }
    }

    func handleObservedSessionChange() async {
        let epoch = connectionEpoch
        let oldKey = sessionIdentityKey(sessionContext)
        await refreshSessionContext()
        guard epoch == connectionEpoch, !isExitingFeature else { return }
        let newKey = sessionIdentityKey(sessionContext)
        if oldKey != newKey {
            if connected {
                notice = "账号或车辆已切换，车载板上的配置未改变。请重新核对车辆。"
            }
        }
    }

    private func invalidateActionIdentity() {
        networkVerified = false
        networkRequest = nil
        targetEpoch = UUID()
        actionRefreshTask?.cancel()
        actionRefreshTask = nil
        actionTarget = nil
        lastEventText = nil
        status?.targetMatch = .unknown
        status?.lastAction = nil
        clearPersistedSnapshotLastAction()
    }

    private func sessionIdentityKey(_ context: BoardSessionContext) -> String {
        "\(context.identityEpoch)|\(context.currentVin ?? "")|\(context.currentAccountId ?? "")|\(context.isActive)"
    }

    /// Refreshes cached session capability off the render path (detached disk read).
    func refreshSessionContext() async {
        guard let layout else {
            sessionContext = .signedOut
            return
        }
        let epoch = connectionEpoch
        let token = UUID()
        sessionReadToken = token
        let loaded = await Task.detached { () -> SessionFile? in
            try? SessionStore(layout: layout).load()
        }.value
        guard epoch == connectionEpoch, !isExitingFeature, token == sessionReadToken else { return }
        let next = BoardSessionContext.make(session: loaded, controlCredential: controlCredential)
        if sessionIdentityKey(sessionContext) != sessionIdentityKey(next) {
            if sessionContext.target != nil { invalidateActionIdentity() }
            else { targetEpoch = UUID() }
        }
        sessionContext = next
    }

    // MARK: - Loading & status application

    func applyStatusSnapshot(_ s: BoardStatus) {
        var incoming = s
        let incomingUnknown = incoming.targetMatch == nil || incoming.targetMatch == .unknown
        if let old = status, old.isModernBoard, incoming.isModernBoard,
           let oldBoardId = old.boardId, !oldBoardId.isEmpty, incoming.boardId == oldBoardId,
            old.bootId == incoming.bootId, old.slotDeviceId == incoming.slotDeviceId, old.initGeneration == incoming.initGeneration,
           old.cloudRev == incoming.cloudRev,
           old.cloudProvisioned == incoming.cloudProvisioned,
           old.vehicleHint == incoming.vehicleHint,
           incomingUnknown,
           let oldMatch = old.targetMatch, oldMatch != .unknown,
           sessionContext.isActive, sessionContext.target != nil {
            // 无目标参数的 status.get 不代表目标已变化：同板同配置代次时保留上次已核对结果。
            incoming.targetMatch = oldMatch
        }
        if status?.bootId != incoming.bootId || status?.slotDeviceId != incoming.slotDeviceId || status?.cloudRev != incoming.cloudRev {
            devices = []
        }
        let matched = s.targetMatch == .match && s.cloudProvisioned && s.hasCompletePolicy
            && s.storageState == .ok && s.maintenance == .normal && sessionContext.isActive
            && (record?.boardId == nil || s.boardId == record?.boardId)
            && (record?.phoneId == nil || s.slotDeviceId == record?.phoneId)
        if !matched || sessionContext.target == nil {
            incoming.lastAction = nil
            actionTarget = nil
        } else { actionTarget = sessionContext.target }
        if incoming.lastAction == nil || status?.lastAction != incoming.lastAction || status?.bootId != incoming.bootId
            || status?.initGeneration != incoming.initGeneration
            || status?.slotDeviceId != incoming.slotDeviceId { lastEventText = nil }
        if status?.bootId != incoming.bootId { logPager = BoardLogPager() }
        status = incoming
        statusReadAtMs = clock()
        timeTracker.record(status: incoming, receivedAtMs: clock())
        if incoming.isModernBoard, let remaining = incoming.pairRemainingMs {
            updatePairDeadline(remainingMs: remaining)
        }
        if incoming.maintenance == .normal && pairExpiresAtMs == nil { expectedDisconnectNote = nil }
    }

    func refreshStatusIfAvailable(_ service: BoardKeyService) async {
        let epoch = connectionEpoch
        do {
            _ = try await refreshStatusForCurrentTarget(service, expectedEpoch: epoch)
        } catch {
            // 仅后台状态刷新失败：保留现有快照，不覆盖用户正在进行的操作提示。
        }
    }

    /// 读取板端状态并携带当前会话目标比对；目标在请求期间变化时不应用旧目标结论。
    @discardableResult
    func refreshStatusForCurrentTarget(_ service: BoardKeyService, expectedEpoch: UUID? = nil) async throws -> BoardStatus {
        let epoch = expectedEpoch ?? connectionEpoch
        await refreshSessionContext()
        guard epoch == connectionEpoch, !isExitingFeature else { throw BoardKeyError(code: .cancelled) }
        let target = sessionContext.target
        guard epoch == connectionEpoch else { throw BoardKeyError(code: .cancelled) }
        var incoming = try await service.status(expectedVin: target?.vin, expectedAccountId: target?.accountId)
        let current = await currentTargetIdentityFresh()
        guard epoch == connectionEpoch, !isExitingFeature else { throw BoardKeyError(code: .cancelled) }
        let ids = [record?.boardId, record?.pendingOta?.boardId, record?.pendingCloudOp?.boardId].compactMap { $0 }
        if incoming.isModernBoard, ids.contains(where: { $0 != incoming.boardId }) {
            incompletePolicy = true
            snapshotTrusted = false
            status = nil
            throw BoardKeyError(code: .invalid, message: "连接的不是已绑定的车载板，请核对设备。")
        }
        if current != target, record?.pendingPolicy != nil {
            throw BoardKeyError(code: .cancelled, message: "账号或车辆已变化，请重新核对设置。")
        }
        if current != target || target == nil {
            status?.targetMatch = .unknown
            incoming.targetMatch = .unknown
            incoming.lastAction = nil
        }
        applyStatusSnapshot(incoming)
        return incoming
    }

    /// The home screen never triggers config.get, device enumeration or log paging.
    @discardableResult
    func readHomeStatus() async throws -> (status: BoardStatus, comparedTo: BoardCloudTargetIdentity?) {
        guard let service else { throw BoardKeyError(code: .transport) }
        let epoch = connectionEpoch
        let pending = record?.pendingPolicy
        let read = try await refreshStatusForCurrentTarget(service, expectedEpoch: epoch)
        guard epoch == connectionEpoch, pending == record?.pendingPolicy else { throw BoardKeyError(code: .cancelled) }
        incompletePolicy = read.caps == 3 && !read.hasCompletePolicy
        if let pending {
            if !pending.requiresList && !settlePolicy(pending, read: read) {
                errorMessage = "上次设置仍待核对，请连接原设备重新读取。不会自动重发。"
            }
        } else if phase == .ready { persistVerifiedSnapshot(read) }
        return (read, sessionContext.target)
    }

    /// Only ordinary foreground actions use this scope. Transfers and recovery own their lifetimes.
    func perform(_ operation: Operation, _ action: @MainActor (BoardKeyService) async throws -> Void) async {
        guard !isUiBusy, !isExitingFeature, connected, let service else { return }
        let epoch = connectionEpoch
        activeOperation = operation
        defer { if epoch == connectionEpoch, activeOperation == operation { activeOperation = nil } }
        errorMessage = nil
        notice = nil
        do {
            try await action(service)
        } catch {
            if epoch == connectionEpoch { fail(error) }
        }
    }

    func refresh() async {
        await perform(.refresh) { _ in
            try await readHomeStatus()
            if !policyNeedsVerification && !bindingSavePending { notice = "设备状态已核对。" }
        }
    }

    // MARK: - Bound phones & pair window

    private func updatePairDeadline(remainingMs: Int) {
        guard pairHandoverStage != .idle else { return }
        if remainingMs > 0 {
            let wasAwaiting = pairHandoverStage == .awaitingReadback
            pairHandoverStage = .windowOpen(deadlineMs: clock() + Int64(remainingMs))
            if wasAwaiting {
                pairWindowNote = handoverText
                expectedDisconnectNote = pairWindowNote
            }
        } else {
            switch pairHandoverStage {
            case .windowOpen(_):
                pairHandoverStage = .awaitingReadback
                pairWindowNote = "配对窗口已关闭，待回连核对新增手机名单。"
                expectedDisconnectNote = nil
            case .awaitingReadback:
                expectedDisconnectNote = nil
            case .idle:
                break
            }
        }
    }

    private func resetPairHandover(note: String?) {
        pairHandoverStage = .idle
        pairBaselineDeviceIds.removeAll()
        pairWindowNote = note
        expectedDisconnectNote = nil
    }

    private func settlePairHandover(with list: [BoardBoundDevice], cancelled: Bool = false) {
        guard pairHandoverStage == .awaitingReadback else { return }
        devices = list
        let note: String
        if pairBaselineDeviceIds.isEmpty {
            note = cancelled ? "未确认新增手机：已取消配对窗口，添加前未读取手机名单。"
                             : "未确认新增手机：添加前未读取手机名单，无法核对。"
        } else if let added = list.first(where: { !pairBaselineDeviceIds.contains($0.id) }) {
            note = "已配对“\(added.label)”，配对窗口已关闭。"
        } else {
            note = cancelled ? "未确认新增手机：已取消配对窗口，名单无新增。"
                             : "未确认新增手机：配对窗口已关闭，名单无新增。"
        }
        resetPairHandover(note: note)
    }

    private func resolvePairHandover(_ svc: BoardKeyService, status: BoardStatus, epoch: UUID) async {
        guard epoch == connectionEpoch, !isExitingFeature, pairHandoverStage == .awaitingReadback,
              hasPolicyProtocol, status.maintenance != .pair else { return }
        do {
            let list = try await svc.devices()
            guard epoch == connectionEpoch, !isExitingFeature else { return }
            settlePairHandover(with: list)
        } catch {
            guard epoch == connectionEpoch, !isExitingFeature else { return }
            pairWindowNote = "未确认新增手机，名单待核对；请点击核对配对结果。"
        }
    }

    func loadPhones() async {
        guard hasPolicyProtocol else { return }
        await perform(.refresh) { service in
            if pairWindowTrackingActive {
                let epoch = connectionEpoch
                let read = try await readHomeStatus()
                await resolvePairHandover(service, status: read.status, epoch: epoch)
            } else {
                try await reloadDevices(using: service)
            }
        }
    }

    func reloadDevices(using service: BoardKeyService) async throws {
        let epoch = connectionEpoch
        let pending = record?.pendingPolicy
        let read = pending?.requiresList == true ? try await readHomeStatus().status : nil
        guard epoch == connectionEpoch, !isExitingFeature else { throw BoardKeyError(code: .cancelled) }
        let list = try await service.devices()
        guard connectionEpoch == epoch, !isExitingFeature, pending == record?.pendingPolicy else {
            throw BoardKeyError(code: .cancelled)
        }
        if let pending, pending.requiresList {
            guard let read, settlePolicy(pending, read: read, list: list) else {
                throw BoardKeyError(code: .busy, message: "请连接原设备重新核对完整手机名单。")
            }
        }
        devices = list
    }

    func addPhone() async {
        guard canEditBoard, pairHandoverStage == .idle, devices.count < 12 else { return }
        let epoch = connectionEpoch
        await perform(.pair) { service in
            pairBaselineDeviceIds = Set(devices.map(\.id))
            pairHandoverStage = .awaitingReadback
            pairWindowNote = "添加请求待核对，若连接释放请在新手机上配对。退出前请核对车门。"
            expectedDisconnectNote = pairWindowNote
            do {
                let window = try await service.pairAdd()
                guard epoch == connectionEpoch else { return }
                updatePairDeadline(remainingMs: window.remainingMs)
                pairWindowNote = handoverText
                expectedDisconnectNote = pairWindowNote
                // The board releases this connection. No reads or automatic reconnection here.
            } catch {
                guard epoch == connectionEpoch else { return }
                if (error as? BoardKeyError)?.isBoardErrorReply == true {
                    resetPairHandover(note: "未确认新增手机：板端拒绝交接请求。")
                } else {
                    pairHandoverStage = .awaitingReadback
                    pairWindowNote = "添加结果待核对：连接异常，请回连核对手机名单。"
                    expectedDisconnectNote = pairWindowNote
                }
                throw error
            }
        }
    }

    func closePairWindow() async {
        guard canCancelPair else { return }
        let epoch = connectionEpoch
        await perform(.pair) { service in
            do {
                try await service.pairStop()
            } catch {
                guard epoch == connectionEpoch else { return }
                pairWindowNote = "取消配对窗口未成功，请重新核对窗口状态。"
                throw error
            }
            guard epoch == connectionEpoch else { return }
            if case .windowOpen(_) = pairHandoverStage { pairHandoverStage = .awaitingReadback }
            do {
                let read = try await readHomeStatus()
                guard epoch == connectionEpoch, !isExitingFeature else { return }
                if pairHandoverStage == .awaitingReadback, read.status.maintenance != .pair {
                    let list = try await service.devices()
                    guard epoch == connectionEpoch, !isExitingFeature else { return }
                    settlePairHandover(with: list, cancelled: true)
                }
            } catch {
                guard epoch == connectionEpoch, !isExitingFeature else { return }
                if pairHandoverStage != .idle {
                    let note = pairBaselineDeviceIds.isEmpty
                        ? "未确认新增手机：已取消配对窗口，未能核对名单。"
                        : "未确认新增手机：已取消配对窗口，名单未确认。"
                    resetPairHandover(note: note)
                }
                throw error
            }
        }
    }

    func renameDevice(_ device: BoardBoundDevice, to newLabel: String) async {
        await update(device, label: newLabel.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func kick(_ device: BoardBoundDevice) async {
        guard canManage(device), device.connected, device.id == currentPhone?.id else { return }
        let epoch = connectionEpoch
        await perform(.device) { service in
            try await service.kick(id: device.id)
            guard epoch == connectionEpoch else { return }
            notice = "已请求释放连接，不会触发闭锁。手机可能自动重连。"
        }
    }

    func forget(_ device: BoardBoundDevice) async {
        guard canRemoveAccess(device) else {
            errorMessage = "请先用另一台可管理的手机连接并核对，再解绑本机。"
            return
        }
        guard let before = status, let cloud = before.cloudRev else { return }
        let epoch = connectionEpoch
        await perform(.device) { service in
            do {
                try await sendPolicy(.forget, before: before, deviceId: device.id, revision: device.deviceRev) {
                    try await service.forget(id: device.id, expectedDeviceRev: device.deviceRev, expectedCloudRev: cloud)
                }
                guard epoch == connectionEpoch else { return }
                try await reloadDevices(using: service)
                guard epoch == connectionEpoch else { return }
                guard !devices.contains(where: { $0.id == device.id }) else {
                    errorMessage = "手机仍在绑定列表中，请重新核对。"
                    return
                }
                notice = "已确认解绑。解绑不会锁车，请核对车门。"
            } catch {
                await recoverPolicyWrite(error, epoch: epoch, list: true)
            }
        }
    }

    // MARK: - Internal record / error helpers (used across extension files)

    @discardableResult
    func persistVerifiedSnapshot(_ status: BoardStatus, settling pending: BoardPendingPolicy? = nil) -> Bool {
        guard let store, let current = record, current.pendingPolicy == pending, canUseRecord(current),
              current.pendingCloudOp == nil || (current.pendingCloudOp?.phoneId ?? current.phoneId) == status.slotDeviceId,
              !current.pendingFactoryReset, current.pendingOta?.firstInstall != true,
              status.isModernBoard, let boardId = status.boardId, !boardId.isEmpty,
              current.boardId == nil || current.boardId == boardId,
              let snapshot = BoardHomeSnapshot(status: status, receivedAtMs: clock(),
                  actionTargetDigest: actionTarget?.digest) else { return false }
        let peripheral = status.maintenance == .normal ? currentPeripheralUUIDString() : nil
        var updated: BoardKeyRecord?
        do {
            try store.update { disk in
                guard disk == current else { throw BoardKeyError(code: .busy) }
                disk.pendingPolicy = nil
                disk.boardId = boardId
                disk.snapshot = snapshot
                disk.phoneId = snapshot.phoneId
                if let peripheral { disk.peripheralId = peripheral }
                updated = disk
            }
            if let updated { record = updated }
            bindingSavePending = false
            snapshotTrusted = true
            return true
        } catch {
            invalidateSnapshotAfterSaveFailure(boardId: current.boardId ?? boardId)
            return false
        }
    }

    /// A failed local snapshot write must never leave the previous target/switch state
    /// displayable offline. Disable trust in memory and best-effort scrub the stored snapshot.
    func invalidateSnapshotAfterSaveFailure(boardId: String?) {
        snapshotTrusted = false
        bindingSavePending = true
        errorMessage = "无法保存最新绑定状态，已停止展示旧离线快照；请检查本机存储后重新连接。"
        guard let original = record else { return }
        record?.snapshot = nil
        guard let store, let boardId, original.boardId == boardId else { return }
        try? store.update { disk in
            guard disk == original else { throw BoardKeyError(code: .busy) }
            disk.snapshot = nil
        }
    }

    /// Remove only the previous target's action tip from the persisted offline snapshot.
    func clearPersistedSnapshotLastAction() {
        guard var saved = record, let snapshot = saved.snapshot, snapshot.lastAction != nil else { return }
        let cleared = snapshot.clearingLastAction()
        saved.snapshot = cleared
        saved.phoneId = cleared.phoneId
        guard let store else {
            record = saved
            return
        }
        do {
            try store.replace(record, with: saved)
            record = saved
        } catch {
            if var current = record {
                current.snapshot = cleared
                record = current
            }
            invalidateSnapshotAfterSaveFailure(boardId: record?.boardId)
        }
    }

    func message(_ error: Error) -> String {
        (error as? BoardKeyError)?.message ?? error.localizedDescription
    }

    func fail(_ error: Error) {
        if isExitingFeature { return }
        errorMessage = message(error)
    }

}
