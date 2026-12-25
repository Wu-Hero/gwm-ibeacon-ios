import Foundation
import GWMCore
import GWMKit
import Observation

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

    /// Single mutex token: self-check, calibration, upload, cloud writes, refresh etc. are mutually exclusive.
    enum Operation: Equatable, Sendable {
        case connect, bind, refresh, selfCheck
        case calibration, calSampling, calEnd
        case provision, clearCloud, renew, ackQuota, cloudReconcile
        case ota, otaVerify
        case config, device, pair, reset, logs, fieldVerify, curve
    }

    static let calibrationStepTitles = BoardCalibrationMath.stepTitles

    // MARK: - Observable UI state (all rendering reads in-memory state only, never SessionStore)

    var phase: Phase = .idle
    var status: BoardStatus?
    var savedConfig: BoardConfig?
    var draftConfig: BoardConfig = .recommended
    var draftDirty = false
    var policyMigrationNotice: String?
    var devices: [BoardBoundDevice] = []
    var logPager = BoardLogPager()
    var pairExpiresAtMs: Int64?
    var pairWindowNote: String?
    var errorMessage: String?
    var notice: String?
    var activeOperation: Operation?
    var lastSnapshotAtMs: Int64?
    var expectedDisconnectNote: String?
    var lastEventText: String?
    var sessionContext: BoardSessionContext = .signedOut
    var externalIdentity: ProjectionIdentity?
    var lastCloudOutcome: BoardCloudWriteOutcome?
    var resetPendingVerification = false
    var bindingSavePending = false

    var otaProgress = BoardOtaProgress()
    var firmwareImage: BoardFirmwareImage?
    var otaNotice: String?
    /// Injectable timing for OTA reconnect polling (tests shorten without sleeping seconds).
    var otaVerifyMaxAttempts = 8
    var otaVerifyIntervalNs: UInt64 = 2_000_000_000

    var selfCheckReport: BoardSelfCheckReport?

    var rssiCurveState: BoardRssiCurveState = .idle
    var rssiSamples: [BoardRssiSample] = []
    var lastRssiSampleAtPhoneMs: Int64?
    var curveNotice: String?

    var calibrationDeviceId: String?
    var calibrationTargetConfirmed = false
    var calModeActive = false
    var calDeadlineMs: Int64?
    var calStepIndex = 0
    var calStepMedians: [Int?] = [nil, nil, nil, nil]
    var calLiveRssi: Int?
    var calSuggestedEnter: Int?
    var calSuggestedExit: Int?
    var calAnomalyWarning: String?
    var calPocketNotice: String?
    var calNotice: String?

    var fieldVerify: BoardFieldVerification?
    var fieldTargetDeviceId: String?
    var fieldVerifyNotice: String?

    var record: BoardKeyRecord?
    var logs: [BoardLogItem] { logPager.items }
    var selfCheckItems: [BoardSelfCheckItem] { selfCheckReport?.items ?? [] }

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
    @ObservationIgnored var pairWindowTrackingActive = false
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
    var canEditBoard: Bool { connected && status?.isModernBoard == true && status?.storageState == .ok && !isUiBusy }
    var calSampling: Bool { activeOperation == .calSampling }
    var selfCheckRunning: Bool { activeOperation == .selfCheck }

    var nowMs: Int64 { clock() }

    var canProvisionCloud: Bool {
        canEditBoard && sessionContext.canProvisionCredentials && cloudConfirmation != nil
            && status?.maintenance == .normal && record?.pendingCloudOp == nil
    }

    var provisionBlockReason: String? {
        if !connected { return "请先连接车载板。" }
        if status?.isModernBoard != true { return "旧固件只支持查看，请先阅读升级与维护说明。" }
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
        canEditBoard && status?.maintenance == .normal
    }

    var canUpgradeNow: Bool {
        canEditBoard && status?.maintenance == .normal && firmwareImage != nil && record?.pendingOta == nil
    }

    var pairCountdownText: String {
        guard let deadline = pairExpiresAtMs else { return "--" }
        let remain = max(0, deadline - clock())
        return String(format: "%d:%02d", remain / 60000, (remain / 1000) % 60)
    }

    var calCountdownText: String {
        guard let deadline = calDeadlineMs else { return "--" }
        let remain = max(0, deadline - clock())
        let suffix = remain == 0 ? "（已到期）" : ""
        return String(format: "%d:%02d", remain / 60000, (remain / 1000) % 60) + suffix
    }

    var currentCalibrationStepTitle: String {
        Self.calibrationStepTitles[min(max(0, calStepIndex), Self.calibrationStepTitles.count - 1)]
    }

    var calibrationReadingsSummary: String {
        zip(Self.calibrationStepTitles, calStepMedians).map { title, med in
            "\(title)：\(med.map { "\($0) dBm" } ?? "--")"
        }.joined(separator: "\n")
    }

    var selectedCalibrationDevice: BoardBoundDevice? {
        guard let id = calibrationDeviceId else { return nil }
        return devices.first(where: { $0.id == id })
    }

    var calibrationTargetSummary: String {
        guard let device = selectedCalibrationDevice else { return "请选择要标定的手机" }
        let suffix = String(device.id.suffix(4))
        return "\(device.label) · 标识尾号 \(suffix)\(calibrationTargetConfirmed ? "（已确认本机目标）" : "（待确认本机目标）")"
    }

    var canSampleCalibration: Bool {
        connected && calibrationDeviceId != nil && calibrationTargetConfirmed
            && !isUiBusy && calModeActive
    }

    var canSaveCalibration: Bool {
        canEditBoard && calModeActive && (calDeadlineMs ?? 0) > clock()
            && selectedCalibrationDevice != nil && calibrationTargetConfirmed
            && calSuggestedEnter != nil && calSuggestedExit != nil && calAnomalyWarning == nil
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
        guard connected else { return "未连接" }
        guard let id = status?.slotDeviceId, !id.isEmpty else {
            return status?.maintenance == .calibration ? "正在标定，请确认目标手机" : "暂无手机连接"
        }
        guard let phone = devices.first(where: { $0.id == id }) else { return "手机信息待刷新" }
        return "\(phone.label) · 尾号 \(id.suffix(4))"
    }

    var autoControlAllowed: Bool {
        guard connected, let s = status, s.isModernBoard,
              let phone = devices.first(where: { $0.id == s.slotDeviceId }),
              phone.permissionsKnown, phone.connected, phone.enabled, phone.allowUnlock, phone.allowLock else { return false }
        return s.maintenance == .normal
            && s.storageState == .ok
            && s.cloudProvisioned
            && s.controlReady == true
            && s.targetMatch == .match
            && s.flow?.tripped == false
    }

    var autoControlSummary: String {
        guard connected, let s = status else { return "连接后可核对" }
        if !s.isModernBoard { return "旧固件无法核实" }
        if s.maintenance != .normal { return "维护中，自动控制暂停" }
        if s.storageState != .ok { return "存储状态异常或未知" }
        if !s.cloudProvisioned { return "尚未配置车辆" }
        if s.targetMatch != .match { return "请先核对车辆" }
        if s.flow?.tripped == true { return "已达流量上限，自动控制暂停" }
        guard let phone = devices.first(where: { $0.id == s.slotDeviceId }), phone.connected, phone.permissionsKnown else { return "当前手机权限待核对" }
        if !phone.enabled { return "当前手机已停用" }
        if s.controlReady != true || s.flow?.tripped != false { return "暂不可用，请运行自检" }
        if autoControlAllowed { return "解锁和闭锁均已就绪，请以实际车门状态为准" }
        return phone.allowLock ? "仅允许自动闭锁" : phone.allowUnlock ? "仅允许自动解锁" : "自动控制已关闭"
    }

    var nextStepText: String {
        if phase == .needsBinding { return "请按下方说明打开绑定窗口，再点“绑定这块板子”。" }
        if phase == .connecting { return "请保持手机靠近车载板。" }
        if !connected {
            if case .failed = phase { return "请打开蓝牙，靠近设备，确认其他手机已断开后重试。" }
            return "点“连接板子”。如有其他手机已连接，请先在那台手机的蓝牙设置中断开。"
        }
        if status?.isModernBoard != true { return "请先查看“升级与维护”里的旧固件说明，勿直接清除或重置。" }
        if status?.maintenance == .calibration { return "前往“距离与标定”完成或结束标定，恢复钥匙功能。" }
        if status?.maintenance != .normal { return "请等待设备维护结束。" }
        if !sessionContext.isActive { return "请先登录并选择车辆。" }
        if status?.targetMatch != .match || status?.cloudProvisioned == false {
            return "前往“云服务与流量”核对或写入当前车辆配置。"
        }
        if !autoControlAllowed { return "请前往“诊断与现场验证”运行自检。" }
        return "请按现场三步验证钥匙功能，并核对实际车门状态。"
    }

    var bootSummaryText: String? {
        timeTracker.bootSummary(nowMs: clock())
    }

    var snapshotBannerText: String? {
        guard !connected, let stamp = lastSnapshotAtMs else { return nil }
        let time = Date(timeIntervalSince1970: Double(stamp) / 1000.0).formatted(date: .omitted, time: .standard)
        return "已断开。以下是 \(time) 收到的状态，不会实时更新。"
    }

    var diagnosticExportJSON: String {
        let appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0.0"
        let curveStatus = BoardRssiCurveEvaluator.evaluate(
            state: rssiCurveState, lastSampleAtPhoneMs: lastRssiSampleAtPhoneMs,
            nowMs: clock(), samples: rssiSamples
        )
        let input = BoardDiagnosticExportInput(
            appVersion: appVersion, status: status, devices: devices,
            fieldVerify: fieldVerify, samples: rssiSamples, curveHealthy: curveStatus.isHealthy,
            selfCheck: selfCheckReport, logs: logPager.items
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
            core.preferredPeripheralIdentifier = record?.peripheralId
            core.onDisconnected = { [weak self, weak core] in
                Task { @MainActor in
                    guard let self, let core, (self.service?.link as? CoreBluetoothBoardConnection) === core else { return }
                    self.handleLinkDropped()
                }
            }
            core.onEvent = { [weak self, weak core] event in
                Task { @MainActor in
                    guard let self, let core, (self.service?.link as? CoreBluetoothBoardConnection) === core else { return }
                    self.handleBoardEvent(event)
                }
            }
        }
        return link
    }

    func handleLinkDropped() {
        guard phase != .idle || service != nil else { return }
        connectionEpoch = UUID()
        service = nil
        if status != nil || !logPager.items.isEmpty {
            lastSnapshotAtMs = clock()
        }
        resetCalibrationRuntime()
        calModeActive = false
        calDeadlineMs = nil
        pairExpiresAtMs = nil
        pairWindowTrackingActive = false
        rssiCurveState = .stopped
        lastRssiSampleAtPhoneMs = nil
        if case .failed = phase {
            // 连接失败原因已给出，保留 .failed，不覆盖成误导性的“未连接”。
            expectedDisconnectNote = nil
            return
        }
        phase = .idle
        if let expected = expectedDisconnectNote {
            notice = expected
        } else {
            notice = "连接已断开。重新连接后会自动核对未完成的操作。"
        }
        expectedDisconnectNote = nil
    }

    /// 后台重连（OTA/云对账/恢复出厂）失败时同步控制器状态，避免仍显示“已连接”但队列已关闭。
    func handleBackgroundReconnectFailure(service svc: BoardKeyService, epoch: UUID, message text: String) async {
        guard connectionEpoch == epoch, service != nil, !isExitingFeature else { return }
        await svc.close()
        connectionEpoch = UUID()
        service = nil
        if phase != .idle { phase = .idle }
        if status != nil { lastSnapshotAtMs = clock() }
        resetCalibrationRuntime()
        calModeActive = false
        calDeadlineMs = nil
        pairExpiresAtMs = nil
        pairWindowTrackingActive = false
        rssiCurveState = .stopped
        lastRssiSampleAtPhoneMs = nil
        expectedDisconnectNote = nil
        notice = "重新连接车载板失败：\(text)。请靠近设备后重新连接，不会自动重传写入。"
    }

    func handleBoardEvent(_ event: BoardEvent) {
        switch event.kind {
        case .device:
            lastEventText = "设备事件：\(event.type ?? "-")"
            schedulePassiveDeviceRefresh()
        case .proximity:
            lastEventText = "接近判定：\(event.type ?? "-") · \(event.result ?? "-")"
        case .quota:
            if let tripped = event.tripped { status?.flow?.tripped = tripped }
            if event.tripped == true {
                notice = "已达 4G 流量上限，自动控制暂停。请在“云服务与流量”手动解除限制。"
            }
            lastEventText = "累计流量 \(event.total ?? 0) 字节，\(event.tripped == true ? "已停用" : "使用中")"
        case .rssiTrace:
            guard rssiCurveState == .waiting || rssiCurveState == .live else { return }
            let stamp = clock()
            if let sample = BoardRssiSample(event: event, atMs: stamp) {
                appendRssiSample(sample)
                lastRssiSampleAtPhoneMs = stamp
                rssiCurveState = .live
            }
            lastEventText = "蓝牙信号：\(event.med.map(String.init) ?? "--") dBm"
        }
    }

    private func appendRssiSample(_ sample: BoardRssiSample) {
        rssiSamples.append(sample)
        if rssiSamples.count > 180 {
            rssiSamples.removeFirst(rssiSamples.count - 180)
        }
    }

    private func schedulePassiveDeviceRefresh() {
        guard connected, activeOperation == nil, !eventRefreshInFlight, let svc = service else { return }
        eventRefreshInFlight = true
        let epoch = connectionEpoch
        Task { [weak self] in
            let list = try? await svc.devices()
            guard let self else { return }
            self.eventRefreshInFlight = false
            guard self.connectionEpoch == epoch, self.phase == .ready, let list else { return }
            self.devices = list
            self.evaluatePairWindowProgress()
        }
    }

    // MARK: - Connection lifecycle

    func connect() async {
        guard activeOperation == nil, phase != .ready else { return }
        guard let store else {
            phase = .failed("存储不可用，无法保存管理密钥。")
            errorMessage = phase.title
            return
        }
        isExitingFeature = false
        exitBox = BoardCancelBox()
        expectedDisconnectNote = nil
        errorMessage = nil
        notice = nil
        activeOperation = .connect
        defer { activeOperation = nil }

        do {
            record = try store.load()
        } catch {
            phase = .failed("本机板子绑定记录读取失败（未删除原记录）。")
            errorMessage = "本机板子绑定记录读取失败，请检查本机存储后重试；不会自动删除原记录。"
            return
        }

        let rawLink = makeAndBindLink()
        let svc = BoardKeyService(link: rawLink)
        service = svc
        do {
            phase = .connecting
            try await svc.open()
            connectionEpoch = UUID()
            timeTracker.reset()
            if let saved = record {
                try await svc.authenticate(adminKeyHex: saved.adminKeyHex)
                phase = .ready
                lastSnapshotAtMs = nil
                do {
                    try await BoardKeyController.subscribeEventsWithRetry(svc)
                } catch {
                    errorMessage = "已连接，但事件订阅失败；设备事件和信号曲线可能不会自动刷新。"
                }
                let firstRead = try await reloadAll()
                persistRecordMetadataAfterVerifiedConnection()
                await reconcilePersistedMetadataIfNeeded(firstRead)
            } else {
                phase = .needsBinding
            }
        } catch {
            let boardError = error as? BoardKeyError
            if boardError?.code == .authRequired, record != nil {
                if record?.pendingFactoryReset == true, boardError?.isBoardErrorReply == true,
                   let expected = record?.peripheralId, svc.link.connectedPeripheralIdentifier == expected {
                    do {
                        try store.remove()
                        record = nil
                        resetPendingVerification = false
                        phase = .needsBinding
                        notice = "已确认设备重置，本机旧绑定已删除。请重新绑定。"
                    } catch {
                        phase = .needsBinding
                        errorMessage = "板端已拒绝旧密钥，但删除本机旧记录失败，请检查本机存储后手动处理。"
                    }
                } else {
                    // Never delete the stored binding record automatically on failure.
                    phase = .needsBinding
                    notice = "绑定信息不匹配，原记录已保留。确认是自己的设备后再重新绑定。"
                }
            } else if boardError?.code == .cancelled {
                phase = .idle
                await svc.close()
                service = nil
            } else {
                await svc.close()
                service = nil
                phase = .failed(message(error))
                errorMessage = message(error)
            }
        }
    }

    func bindNewBoard() async {
        guard activeOperation == nil, let service, let store, phase == .needsBinding else { return }
        activeOperation = .bind
        defer { activeOperation = nil }
        errorMessage = nil
        do {
            let keyHex = BoardKeyAuth.generateAdminKeyHex()
            try await service.bindAdminKey(keyHex)
            try await service.authenticate(adminKeyHex: keyHex)
            let previous = record
            let saved = BoardKeyRecord(
                adminKeyHex: keyHex,
                peripheralId: previous?.peripheralId,
                label: previous?.label ?? "车载蓝牙钥匙",
                updatedAtMs: clock(),
                boardId: nil,
                pendingCloudOp: previous?.pendingCloudOp,
                pendingOta: previous?.pendingOta,
                pendingFactoryReset: false
            )
            do {
                try store.save(saved)
                record = saved
                bindingSavePending = false
            } catch {
                record = saved
                bindingSavePending = true
                phase = .ready
                errorMessage = "设备已绑定，但本机未能保存绑定信息。请勿退出 App，先点“重试保存绑定信息”。"
                return
            }
            phase = .ready
            connectionEpoch = UUID()
            timeTracker.reset()
            do {
                try await BoardKeyController.subscribeEventsWithRetry(service)
            } catch {
                errorMessage = "已绑定，但事件订阅失败；设备事件和信号曲线可能不会自动刷新。"
            }
            let firstRead = try await reloadAll()
            persistRecordMetadataAfterVerifiedConnection()
            let oldBoardId = previous?.boardId ?? previous?.pendingCloudOp?.boardId ?? previous?.pendingOta?.boardId
            let newBoardId = status?.boardId
            let hadPending = previous?.pendingCloudOp != nil || previous?.pendingOta != nil
            var droppedOldPending = false
            if hadPending, let oldBoardId, let newBoardId, oldBoardId != newBoardId {
                // 不同板子的未完成核对记录不能沿用到新板；明确告知而不是静默保留/丢弃。
                try? store.update { record in
                    record.pendingCloudOp = nil
                    record.pendingOta = nil
                }
                await refreshRecordFromStore()
                droppedOldPending = true
            }
            let keptSameBoardPending = hadPending && !droppedOldPending
                && oldBoardId != nil && oldBoardId == newBoardId
            let keptUnknownBoardPending = hadPending && !droppedOldPending && !keptSameBoardPending
            await reconcilePersistedMetadataIfNeeded(firstRead)
            let stillPending = record?.pendingCloudOp != nil || record?.pendingOta != nil
            if droppedOldPending {
                notice = "已绑定新设备；与原设备关联的未完成核对记录已清除。管理密钥保存在本机 App 内。"
            } else if keptSameBoardPending {
                notice = stillPending
                    ? "已重新绑定；原待核对记录仍待只读核对，不会自动重写。管理密钥保存在本机 App 内。"
                    : "已重新绑定，原待核对记录已处理。管理密钥保存在本机 App 内。"
            } else if keptUnknownBoardPending {
                notice = "已重新绑定；原未完成核对记录已保留，请稍后只读核对。管理密钥保存在本机 App 内。"
            } else if errorMessage == nil {
                notice = "已绑定，管理密钥保存在本机 App 内。"
            }
        } catch {
            fail(error)
        }
    }

    func retrySaveBinding() async {
        guard bindingSavePending, let store, let saved = record else { return }
        do {
            try store.save(saved)
            bindingSavePending = false
            errorMessage = nil
            notice = "绑定信息已保存到本机。"
            if let firstRead = try? await reloadAll() {
                persistRecordMetadataAfterVerifiedConnection()
                await reconcilePersistedMetadataIfNeeded(firstRead)
            }
        } catch {
            errorMessage = "绑定信息仍未保存：\(message(error))。请检查本机存储后重试。"
        }
    }

    nonisolated static func subscribeEventsWithRetry(_ svc: BoardKeyService) async throws {
        var lastError: Error = BoardKeyError(code: .transport, message: "事件订阅失败。")
        for _ in 0..<2 {
            do {
                try await svc.subscribeEvents(true)
                return
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    func disconnect() async {
        exitBox.cancel()
        otaCancelBox?.cancel()
        connectionEpoch = UUID()
        let old = service
        service = nil
        phase = .idle
        status = nil
        devices = []
        lastSnapshotAtMs = nil
        rssiCurveState = .stopped
        rssiSamples = []
        lastRssiSampleAtPhoneMs = nil
        pairExpiresAtMs = nil
        pairWindowTrackingActive = false
        fieldVerify?.interrupt("用户主动断开连接，本轮现场验证已终止")
        resetCalibrationRuntime()
        calModeActive = false
        calDeadlineMs = nil
        expectedDisconnectNote = nil
        await old?.close()
        notice = "管理连接已断开。若要换手机，请同时在系统蓝牙中断开。"
    }

    // MARK: - Root session ownership (child pushes never disconnect; leaving root does)

    func rootAppeared() {
        isExitingFeature = false
        exitBox = BoardCancelBox()
        startSessionObservationIfNeeded()
        Task { [weak self] in
            await self?.refreshSessionContext()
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
        connectionEpoch = UUID()
        pairExpiresAtMs = nil
        pairWindowTrackingActive = false
        resetCalibrationRuntime()
        rssiCurveState = .stopped

        if case .uploading = otaProgress.phase {
            // Pre-commit upload cancelled via cancel box + link close; service will send ota.abort (link still open briefly).
            otaProgress = BoardOtaProgress(phase: .failed("已离开页面并取消上传（未确认完成）"), sentBytes: otaProgress.sentBytes, totalBytes: otaProgress.totalBytes)
        } else if otaProgress.isActive {
            otaProgress = BoardOtaProgress(
                phase: .pendingVerification("设备可能仍在重启，重新连接后请核对升级结果。"),
                sentBytes: otaProgress.sentBytes, totalBytes: otaProgress.totalBytes
            )
        }

        let closingService = service
        service = nil
        if phase != .idle { phase = .idle }
        if status != nil { lastSnapshotAtMs = clock() }
        activeOperation = nil
        Task {
            await closingService?.close()
        }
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
        externalIdentity = identity
        Task { [weak self] in
            await self?.handleObservedSessionChange()
        }
    }

    func handleObservedSessionChange() async {
        let oldKey = sessionIdentityKey(sessionContext)
        await refreshSessionContext()
        let newKey = sessionIdentityKey(sessionContext)
        if oldKey != newKey {
            status?.targetMatch = .unknown
            if fieldVerify != nil {
                fieldVerify?.interrupt("App 会话车辆或账号已变化，本轮现场验证作废，请重新开始")
            }
            if connected {
                notice = "账号或车辆已切换，车载板上的配置未改变。请重新核对车辆。"
            }
        }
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
        let loaded = await Task.detached { () -> SessionFile? in
            try? SessionStore(layout: layout).load()
        }.value
        sessionContext = BoardSessionContext.make(session: loaded, controlCredential: controlCredential)
    }

    // MARK: - Loading & status application

    func applyStatusSnapshot(_ s: BoardStatus) {
        var incoming = s
        let incomingUnknown = incoming.targetMatch == nil || incoming.targetMatch == .unknown
        if let old = status, old.isModernBoard, incoming.isModernBoard,
           let oldBoardId = old.boardId, !oldBoardId.isEmpty, incoming.boardId == oldBoardId,
           old.cloudRev == incoming.cloudRev,
           old.cloudProvisioned == incoming.cloudProvisioned,
           old.vehicleHint == incoming.vehicleHint,
           incomingUnknown,
           let oldMatch = old.targetMatch, oldMatch != .unknown,
           sessionContext.isActive, sessionContext.target != nil {
            // 无目标参数的 status.get 不代表目标已变化：同板同配置代次时保留上次已核对结果。
            incoming.targetMatch = oldMatch
        }
        status = incoming
        timeTracker.record(status: incoming, receivedAtMs: clock())
        if incoming.isModernBoard, let remaining = incoming.pairRemainingMs {
            if remaining <= 0 && pairWindowTrackingActive { pairWindowNote = "配对窗口已关闭。" }
            updatePairDeadline(remainingMs: remaining)
        }
        calModeActive = incoming.maintenance == .calibration && (incoming.calRemainingMs ?? 0) > 0
        if let remaining = incoming.calRemainingMs { calDeadlineMs = remaining > 0 ? clock() + Int64(remaining) : nil }
        if incoming.maintenance == .normal { expectedDisconnectNote = nil }
        evaluatePairWindowProgress()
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
        await refreshSessionContext()
        let target = sessionContext.target
        let s = try await service.status(expectedVin: target?.vin, expectedAccountId: target?.accountId)
        if let expectedEpoch, expectedEpoch != connectionEpoch { return s }
        let current = await currentTargetIdentityFresh()
        if current?.digest != target?.digest {
            // 会话目标在请求期间变化：保留最新板端数据，但旧的 match/mismatch 结论必须清除。
            status?.targetMatch = .unknown
            var cleared = s
            cleared.targetMatch = .unknown
            applyStatusSnapshot(cleared)
        } else {
            applyStatusSnapshot(s)
        }
        return s
    }

    @discardableResult
    private func reloadAll() async throws -> (status: BoardStatus, comparedTo: BoardCloudTargetIdentity?) {
        guard let service else { throw BoardKeyError(code: .transport) }
        let epoch = connectionEpoch
        await refreshSessionContext()
        let target = sessionContext.target
        let s = try await service.status(expectedVin: target?.vin, expectedAccountId: target?.accountId)
        guard connectionEpoch == epoch, !isExitingFeature else { throw BoardKeyError(code: .cancelled) }
        if let bound = record?.boardId, bound != s.boardId, s.isModernBoard {
            throw BoardKeyError(code: .invalid, message: "当前连接的不是已绑定的车载板，请核对设备。")
        }
        applyStatusSnapshot(s)
        let loaded = try await service.config()
        savedConfig = loaded
        if !draftDirty {
            applySavedConfigToDraft(loaded)
        }
        try await reloadDevices(using: service)
        await readLogs(using: service)
        guard connectionEpoch == epoch, !isExitingFeature else { throw BoardKeyError(code: .cancelled) }
        return (s, target)
    }

    func applySavedConfigToDraft(_ loaded: BoardConfig) {
        let migrated = loaded.migratingUnlockWindow()
        draftConfig = migrated.config
        if let old = migrated.migratedFrom {
            policyMigrationNotice = "原设置为每 10 分钟解锁 \(old) 次，已调至支持的上限 4 次。点“保存设置”后生效。"
            draftDirty = true
        } else {
            policyMigrationNotice = nil
            draftDirty = false
        }
    }

    /// Only ordinary foreground actions use this scope. Transfers and recovery own their lifetimes.
    func perform(_ operation: Operation, _ action: @MainActor (BoardKeyService) async throws -> Void) async {
        guard !isUiBusy, !isExitingFeature, connected, let service else { return }
        activeOperation = operation
        defer { if activeOperation == operation { activeOperation = nil } }
        errorMessage = nil
        notice = nil
        do {
            try await action(service)
        } catch {
            fail(error)
        }
    }

    func refresh() async {
        await perform(.refresh) { _ in
            try await reloadAll()
            notice = draftDirty ? "已刷新，未保存的修改已保留。" : "设备状态已刷新。"
        }
    }

    // MARK: - Policy draft / saved / effective

    func updateDraft(_ mutate: (inout BoardConfig) -> Void) {
        mutate(&draftConfig)
        draftDirty = true
    }

    func resetDraft() {
        draftConfig = .recommended
        draftDirty = true
        policyMigrationNotice = nil
        notice = "已填入推荐值，请点“保存设置”使其生效。"
    }

    func saveConfig() async {
        guard canEditBoard else { return }
        guard status?.maintenance == .normal else {
            errorMessage = "设备正在维护中，请等待维护结束或先结束标定后再保存设置。"
            return
        }
        guard let expectedRev = status?.configRev else {
            errorMessage = "无法确认设备配置版本，请刷新后重试，未写入设置。"
            return
        }
        await perform(.config) { service in
            let requested = draftConfig
            _ = try await service.setConfig(requested, expectedRev: expectedRev)
            let readback = try await service.config()
            savedConfig = readback
            guard readback.matchesSavedValues(requested) else {
                errorMessage = "设备返回的设置与修改不一致，请刷新后重试。"
                draftDirty = true
                return
            }
            draftConfig = readback
            draftDirty = false
            policyMigrationNotice = nil
            let s = try await refreshStatusForCurrentTarget(service)
            let needsRestart = s.pendingRestart == true || (s.activeHidMode != nil && s.activeHidMode != readback.hidMode)
            notice = needsRestart ? "设置已保存，蓝牙设备类型将在重启后生效。" : "设置已保存并核对。"
        }
    }

    // MARK: - Bound phones & pair window

    private func updatePairDeadline(remainingMs: Int) {
        pairExpiresAtMs = remainingMs > 0 ? clock() + Int64(remainingMs) : nil
        if remainingMs <= 0 { pairWindowTrackingActive = false }
    }

    private func evaluatePairWindowProgress() {
        guard pairWindowTrackingActive, pairExpiresAtMs != nil,
              let added = devices.first(where: { !pairBaselineDeviceIds.contains($0.id) }) else { return }
        updatePairDeadline(remainingMs: 0)
        pairWindowNote = "已配对“\(added.label)”，配对窗口已关闭。"
    }

    private func reloadDevices(using service: BoardKeyService) async throws {
        let epoch = connectionEpoch
        let list = try await service.devices()
        guard connectionEpoch == epoch, !isExitingFeature else { throw BoardKeyError(code: .cancelled) }
        devices = list
        reconcileCalibrationTargetAfterListChange()
        evaluatePairWindowProgress()
    }

    func openPairWindow(seconds: Int = 120) async {
        guard canEditBoard else { return }
        guard status?.maintenance == .normal else {
            errorMessage = "设备正在维护中，请等待维护结束或先结束标定后再打开配对窗口。"
            return
        }
        await perform(.pair) { service in
            // Compare the pre-open baseline with the post-open list, not a stale status.get countdown.
            let baseline = try await service.devices()
            let window = try await service.pairOpen(seconds: seconds)
            pairBaselineDeviceIds = Set(baseline.map(\.id))
            pairWindowTrackingActive = window.remainingMs > 0
            updatePairDeadline(remainingMs: window.remainingMs)
            pairWindowNote = pairWindowTrackingActive ? "请在新手机的系统蓝牙中配对。" : "配对窗口已关闭。"
            try await reloadDevices(using: service)
        }
    }

    func closePairWindow() async {
        guard canEditBoard else { return }
        await perform(.pair) { service in
            try await service.pairStop()
            updatePairDeadline(remainingMs: 0)
            pairWindowNote = "已请求关闭配对窗口。"
            await refreshStatusIfAvailable(service)
        }
    }

    func renameDevice(_ device: BoardBoundDevice, to newLabel: String) async {
        await update(device, label: newLabel.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func update(_ device: BoardBoundDevice, label: String? = nil, enabled: Bool? = nil,
                allowUnlock: Bool? = nil, allowLock: Bool? = nil) async {
        guard canEditBoard else { return }
        await perform(.device) { service in
            let patch = BoardDevicePatch(id: device.id, label: label, enabled: enabled, allowUnlock: allowUnlock, allowLock: allowLock)
            _ = try await service.updateDevice(patch)
            try await reloadDevices(using: service)
            guard let updated = devices.first(where: { $0.id == device.id }),
                  label == nil || label == updated.label, enabled == nil || enabled == updated.enabled,
                  allowUnlock == nil || (updated.permissionsKnown && allowUnlock == updated.allowUnlock),
                  allowLock == nil || (updated.permissionsKnown && allowLock == updated.allowLock) else {
                errorMessage = "未能确认手机设置已保存，请刷新后核对。"
                return
            }
            notice = label != nil ? "名称已保存。" : "手机设置已更新。"
        }
    }

    func kick(_ device: BoardBoundDevice) async {
        guard canEditBoard else { return }
        await perform(.device) { service in
            try await service.kick(id: device.id)
            try await reloadDevices(using: service)
            await refreshStatusIfAvailable(service)
            notice = "已请求断开这台手机，不会触发闭锁。手机可能自动重连。"
        }
    }

    func forget(_ device: BoardBoundDevice) async {
        guard canEditBoard else { return }
        await perform(.device) { service in
            try await service.forget(id: device.id)
            try await reloadDevices(using: service)
            guard !devices.contains(where: { $0.id == device.id }) else {
                errorMessage = "手机仍在绑定列表中，请刷新后核对。"
                return
            }
            if fieldTargetDeviceId == device.id { setFieldTargetDevice(nil) }
            notice = "已解绑，这台手机不能再触发自动解闭锁。"
        }
    }

    // MARK: - Internal record / error helpers (used across extension files)

    func persistRecordMetadataAfterVerifiedConnection() {
        guard let store, var base = record else { return }
        // Never overwrite normal peripheral identity with a calibration temporary address.
        if status?.maintenance != .calibration, let peripheralID = currentPeripheralUUIDString(), !peripheralID.isEmpty {
            base.peripheralId = peripheralID
        }
        if let boardID = status?.boardId, !boardID.isEmpty {
            base.boardId = boardID
        }
        do {
            try store.save(base)
            record = base
            if bindingSavePending {
                bindingSavePending = false
                errorMessage = nil
            }
        } catch {
            notice = "未能在本机保存最新绑定信息，仍可查看设备状态。"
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
