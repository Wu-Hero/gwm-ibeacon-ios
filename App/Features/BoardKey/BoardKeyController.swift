import CoreBluetooth
import Foundation
import GWMCore
import GWMKit
import Observation
import UIKit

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
            case .connecting: return "连接并鉴权中…"
            case .needsBinding: return "等待绑定管理密钥"
            case .ready: return "已连接"
            case .failed(let message): return "不可用：\(message)"
            }
        }
    }

    var phase: Phase = .idle
    var status: BoardStatus?
    var config: BoardConfig = .recommended
    var draftConfig: BoardConfig = .recommended
    var devices: [BoardBoundDevice] = []
    var logs: [BoardLogItem] = []
    var pairExpiresAtMs: Int64?
    var errorMessage: String?
    var notice: String?
    var busy = false
    var otaProgress = BoardOtaProgress()
    var firmwareImage: BoardFirmwareImage?
    var firmwareVersionInput = ""

    // Batch 4: live RSSI curve + one-tap self-check state
    var rssiSamples: [BoardRssiSample] = [] // oldest first, capped ~180 points
    var selfCheckItems: [BoardSelfCheckItem] = []
    var selfCheckRunning = false

    // Per-phone RSSI calibration (single-iPhone self-calibration via board calibration mode)
    static let calibrationStepTitles = ["1 米 手持/桌面", "3 米 手持", "5 米 手持", "1 米 口袋/遮挡"]
    var calibrationDeviceId: String?
    var calStepIndex = 0
    var calStepMedians: [Int?] = [nil, nil, nil, nil]
    var calLiveRssi: Int?
    var calSampling = false
    var calBusy = false
    var calSuggestedEnter: Int?
    var calSuggestedExit: Int?
    var calNotice: String?

    var currentCalibrationStepTitle: String {
        Self.calibrationStepTitles[min(calStepIndex, Self.calibrationStepTitles.count - 1)]
    }
    var currentCalibrationMedian: Int? {
        calStepMedians.indices.contains(calStepIndex) ? calStepMedians[calStepIndex] : nil
    }
    var calibrationReadingsSummary: String {
        zip(Self.calibrationStepTitles, calStepMedians).map { title, med in
            "\(title)：\(med.map { "\($0) dBm" } ?? "--")"
        }.joined(separator: "\n")
    }

    private let layout: StorageLayout?
    private let store: BoardKeyStore?
    private let makeLink: @Sendable () -> any BoardConnection
    private let clock: @MainActor () -> Int64
    private var service: BoardKeyService?
    private var record: BoardKeyRecord?
    private weak var bleLink: CoreBluetoothBoardConnection?
    var lastEventText: String?

    init(
        layout: StorageLayout?,
        makeLink: @escaping @Sendable () -> any BoardConnection = { CoreBluetoothBoardConnection() },
        clock: @escaping @MainActor () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }
    ) {
        self.layout = layout
        self.store = layout.map { BoardKeyStore(layout: $0) }
        self.makeLink = makeLink
        self.clock = clock
    }

    var connected: Bool { service != nil && phase == .ready }
    var isUiBusy: Bool { busy || calBusy || calSampling } /* batch 3 A7: one flag for all cross-feature buttons */
    var calDeadlineMs: Int64?   /* local estimate of the board's 180 s cal window */
    var calCountdownText: String {
        guard let deadline = calDeadlineMs else { return "--" }
        let remain = max(0, deadline - clock())
        return String(format: "%d:%02d", remain / 60000, (remain / 1000) % 60)
    }
    var exportedLogs: String { logs.map(\.exportLine).joined(separator: "\n") }
    var canProvisionCloud: Bool {
        guard let layout else { return false }
        return ((try? SessionStore(layout: layout).load()) ?? nil)?.status == .active
    }

    /// Creates the BLE link and wires the board event / unexpected-disconnect
    /// sinks (batch 2). Mock links (tests) simply get no sinks.
    private func makeAndBindLink() -> any BoardConnection {
        let link = makeLink()
        if let core = link as? CoreBluetoothBoardConnection {
            bleLink = core
            core.onDisconnected = { [weak self] in
                Task { @MainActor in self?.handleLinkDropped() }
            }
            core.onEvent = { [weak self] event in
                Task { @MainActor in self?.handleBoardEvent(event) }
            }
        }
        return link
    }

    /// The board dropped the link (single slot released). Tear down session and
    /// calibration runtime state so the UI never shows a stale "connected".
    private func handleLinkDropped() {
        guard phase != .idle else { return }
        phase = .idle
        service = nil
        resetCalibration()
        calNotice = nil
        errorMessage = nil
        rssiSamples = []
        selfCheckItems = []
        notice = "与板子的连接已断开（单槽已释放，手机可正常回连）。"
    }

    private func handleBoardEvent(_ event: BoardEvent) {
        switch event.kind {
        case .device:
            if connected, let service {
                Task { if let list = try? await service.devices() { devices = list } }
            }
            lastEventText = "设备：\(event.type ?? "-") \(event.id.map { String($0.suffix(6)) } ?? "")"
        case .proximity:
            lastEventText = "接近判定：\(event.type ?? "-") · \(event.result ?? "-")"
        case .quota:
            if event.tripped == true {
                notice = "4G 流量已触发硬上限熔断，板子停发云指令；可在“云端凭据与流量”区解除熔断。"
            }
            lastEventText = "流量：累计 \(event.total ?? 0) 字节，熔断 \(event.tripped == true ? "是" : "否")"
        case .rssiTrace:
            if let sample = BoardRssiSample(event: event, atMs: clock()) {
                appendRssiSample(sample)
            }
            lastEventText = "RSSI：\(event.state ?? "-") med \(event.med ?? 0) dBm（生效 \(event.enter ?? 0)/\(event.exit ?? 0)，\(event.sim == true ? "注入" : "真实")）"
        }
    }

    // MARK: Connection

    func connect() async {
        guard !busy, phase != .ready else { return }
        guard let store else {
            phase = .failed("存储不可用，无法保存管理密钥。")
            return
        }
        errorMessage = nil
        notice = nil
        busy = true
        defer { busy = false }
        let service = BoardKeyService(link: makeAndBindLink())
        self.service = service
        do {
            phase = .connecting
            try await service.open()
            record = try store.load()
            if let loaded = record {
                try await service.authenticate(adminKeyHex: loaded.adminKeyHex)
                phase = .ready
                try? await service.subscribeEvents(true)
                try await reloadAll()
            } else {
                phase = .needsBinding
                try? await service.subscribeEvents(true)
            }
        } catch {
            let boardError = error as? BoardKeyError
            if boardError?.code == .authRequired {
                // Key mismatch (board reset or re-bound elsewhere): keep the live
                // connection so the user can re-bind without reconnecting.
                record = nil
                try? store.remove()
                phase = .needsBinding
                notice = "管理密钥与板子不匹配（板子可能已重置或被重新绑定）。请按一下 BOOT 键，然后点“绑定这块板子”。"
            } else if boardError?.code == .cancelled {
                phase = .idle
                await service.close()
                self.service = nil
            } else {
                fail(error)
                await service.close()
                self.service = nil
                phase = .failed(message(error))
            }
        }
    }

    func bindNewBoard() async {
        guard !busy, let service, let store else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            let keyHex = BoardKeyAuth.generateAdminKeyHex()
            try await service.bindAdminKey(keyHex)
            let saved = BoardKeyRecord(adminKeyHex: keyHex, updatedAtMs: clock())
            try store.save(saved)
            record = saved
            try await service.authenticate(adminKeyHex: keyHex)
            phase = .ready
            try? await service.subscribeEvents(true)
            notice = "已绑定这块板子，管理密钥保存在 App 存储。"
            try await reloadAll()
        } catch {
            fail(error)
        }
    }

    func disconnect() async {
        await service?.close()
        service = nil
        phase = .idle
        status = nil
        devices = []
        rssiSamples = []
        selfCheckItems = []
        pairExpiresAtMs = nil
    }

    func clearMessages() {
        errorMessage = nil
        notice = nil
    }

    var nowMs: Int64 { clock() } /* batch 4: boot-time estimate anchor */

    // MARK: Batch 4 (rename / RSSI curve / self-check)

    /// Board `devices.update` accepts a label (≤31 chars); renaming only affects
    /// how the phone is displayed in this app and in devices.list.
    func renameDevice(_ device: BoardBoundDevice, to newLabel: String) async {
        let trimmed = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "名称不能为空。"
            return
        }
        await update(device, label: String(trimmed.prefix(31)))
    }

    private func appendRssiSample(_ sample: BoardRssiSample) {
        rssiSamples.append(sample)
        if rssiSamples.count > 180 {
            rssiSamples.removeFirst(rssiSamples.count - 180)
        }
    }

    struct BoardSelfCheckItem: Identifiable, Equatable {
        let id: Int
        let title: String
        let passed: Bool
        let detail: String
    }

    /// Batch 4: read-only self check. Never sends vehicle commands and never
    /// writes config; modem.status is serialized on the board (B9) and may take ~30 s.
    func runSelfCheck() async {
        guard !selfCheckRunning else { return }
        guard connected, let service else {
            selfCheckItems = [BoardSelfCheckItem(id: 0, title: "蓝牙管理与鉴权", passed: false, detail: "请先连接板子并完成鉴权")]
            return
        }
        selfCheckRunning = true
        defer { selfCheckRunning = false }
        var items: [BoardSelfCheckItem] = []
        func append(_ id: Int, _ title: String, _ passed: Bool, _ detail: String) {
            items.append(BoardSelfCheckItem(id: id, title: title, passed: passed, detail: detail))
            selfCheckItems = items
        }
        append(0, "蓝牙管理与鉴权", true, "已连接并完成管理鉴权")
        do {
            let s = try await service.status()
            status = s
            append(1, "状态查询 status.get", true, "固件 \(s.firmwareVersion) · 已运行 \(Int(s.uptimeMs / 1000)) 秒")
        } catch {
            append(1, "状态查询 status.get", false, message(error))
        }
        do {
            let c = try await service.config()
            config = c
            draftConfig = c
            append(2, "策略读取 config.get", c.validationError() == nil, "进入 \(c.enterRssi) / 离开 \(c.exitRssi) dBm")
        } catch {
            append(2, "策略读取 config.get", false, message(error))
        }
        do {
            let list = try await service.devices()
            devices = list
            append(3, "绑定列表 devices.list", !list.isEmpty, "\(list.count) 台绑定手机")
        } catch {
            append(3, "绑定列表 devices.list", false, message(error))
        }
        do {
            try await service.subscribeEvents(true)
            append(4, "事件订阅 event.subscribe", true, "接近/设备/流量/RSSI 推送已开启")
        } catch {
            append(4, "事件订阅 event.subscribe", false, message(error))
        }
        do {
            let out = try await service.modemStatus()
            let hasModel = out.contains("ML307")
            let simReady = out.contains("+CPIN: READY")
            let registered = out.range(of: "+CEREG: \\s*\\d+,\\s*1", options: .regularExpression) != nil
            let passed = hasModel && simReady && registered
            var facts: [String] = []
            facts.append(hasModel ? "模组在位" : "未识别模组")
            facts.append(simReady ? "SIM 就绪" : "SIM 未就绪")
            facts.append(registered ? "已驻网" : "未驻网")
            append(5, "4G 模组 modem.status", passed, facts.joined(separator: " · "))
        } catch {
            append(5, "4G 模组 modem.status", false, message(error))
        }
        do {
            _ = try await service.logs(sinceSeq: 0, limit: 1)
            append(6, "日志通道 log.list", true, "环形日志可读")
        } catch {
            append(6, "日志通道 log.list", false, message(error))
        }
    }

    // MARK: Loading

    private func reloadAll() async throws {
        guard let service else { throw BoardKeyError(code: .transport) }
        status = try await service.status()
        let loaded = try await service.config()
        config = loaded
        draftConfig = loaded
        devices = try await service.devices()
        do {
            let page = try await service.logs(sinceSeq: 0, limit: 50)
            logs = page.items
        } catch {
            logs = [] // 日志读取失败不影响已鉴权连接与其余数据（批次二 A4）
        }
    }

    func refresh() async {
        guard !busy, let service, phase == .ready else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do { try await reloadAll() } catch { fail(error) }
    }

    // MARK: Policy

    func saveConfig() async {
        guard !busy, let service else { return }
        if let invalid = draftConfig.validationError() {
            errorMessage = invalid
            return
        }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            let saved = try await service.setConfig(draftConfig)
            config = saved
            draftConfig = saved
            status = try await service.status()
            notice = "阈值与流量上限已保存。"
        } catch {
            fail(error)
        }
    }

    func resetDraft() {
        draftConfig = .recommended
        notice = "已恢复为推荐值，点“保存策略”后写入板子。"
    }

    // MARK: Bound phones (single-slot race)

    func openPairWindow() async {
        guard let service, !busy else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            pairExpiresAtMs = try await service.pairOpen(seconds: 120)
            notice = "配对窗口已打开 120 秒：请让新手机在系统蓝牙中配对这台板子。"
            devices = try await service.devices()
        } catch {
            fail(error)
        }
    }

    func closePairWindow() async {
        guard let service else { return }
        do {
            try await service.pairStop()
            pairExpiresAtMs = nil
            notice = "配对窗口已关闭。"
        } catch {
            fail(error)
        }
    }

    func update(_ device: BoardBoundDevice, label: String? = nil, enabled: Bool? = nil,
                allowUnlock: Bool? = nil, allowLock: Bool? = nil) async {
        guard let service, !busy else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            let patch = BoardDevicePatch(id: device.id, label: label, enabled: enabled, allowUnlock: allowUnlock, allowLock: allowLock)
            let updated = try await service.updateDevice(patch)
            if let index = devices.firstIndex(where: { $0.id == updated.id }) {
                devices[index] = updated
            }
        } catch {
            fail(error)
        }
    }

    func kick(_ device: BoardBoundDevice) async {
        guard let service, !busy else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            try await service.kick(id: device.id)
            notice = "已要求板子断开当前占槽手机。"
            devices = try await service.devices()
        } catch {
            fail(error)
        }
    }

    func forget(_ device: BoardBoundDevice) async {
        guard let service, !busy else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            try await service.forget(id: device.id)
            devices = try await service.devices()
            notice = "已解绑这台手机，它不再能触发板子。"
        } catch {
            fail(error)
        }
    }

    // MARK: Per-phone RSSI calibration

    func selectCalibrationDevice(_ id: String) {
        if calibrationDeviceId != id {
            calibrationDeviceId = id
            calStepIndex = 0
            calStepMedians = [nil, nil, nil, nil]
            calLiveRssi = nil
            calSuggestedEnter = nil
            calSuggestedExit = nil
            calNotice = nil
        }
    }

    func resetCalibration() {
        /* A7: never clear the in-flight locks — that would let two sample
         * loops run concurrently. Only sample data is reset here. */
        calStepIndex = 0
        calStepMedians = [nil, nil, nil, nil]
        calLiveRssi = nil
        calSuggestedEnter = nil
        calSuggestedExit = nil
        calNotice = nil
    }

    /// A6: keep the calibration target in sync with the device list (forget,
    /// disconnect, refresh all can invalidate the selected id).
    private func reconcileCalibrationSelection() {
        if let id = calibrationDeviceId, devices.contains(where: { $0.id == id }) { return }
        calibrationDeviceId = devices.first?.id
        calStepIndex = 0
        calStepMedians = [nil, nil, nil, nil]
        calLiveRssi = nil
        calSuggestedEnter = nil
        calSuggestedExit = nil
    }

    func beginCalibration(for device: BoardBoundDevice) async {
        guard !calBusy, !calSampling else { return } /* A7 */
        selectCalibrationDevice(device.id)
        guard let service, connected else {
            calNotice = "请先按板上 BOOT 键进入标定模式（约 180 秒），回到本页点“连接”后再开始。"
            return
        }
        do {
            let sample = try await service.calRead()
            if !sample.active {
                calNotice = "板子未处于标定模式：请按板上 BOOT 键，再断开并重新连接本页。"
            } else if let rssi = sample.rssi {
                calLiveRssi = rssi
                calDeadlineMs = clock() + 180_000 /* batch 4: local countdown */
                calNotice = "标定模式已就绪，当前 RSSI \(rssi) dBm。剩余约 \(calCountdownText)，请按提示逐档采样。"
            } else {
                calNotice = "标定模式已就绪，点击“采样当前档”开始。"
            }
        } catch {
            fail(error)
            calNotice = "检查标定模式失败：\(message(error))"
        }
    }

    func sampleCalibrationStep() async {
        guard !calSampling, !calBusy, let service, connected, calibrationDeviceId != nil else { return }
        calSampling = true
        defer { calSampling = false }
        calNotice = "正在采样「\(currentCalibrationStepTitle)」…请保持手机位置不动"
        var values: [Int] = []
        var missed = 0
        for index in 0..<16 {
            do {
                let sample = try await service.calRead()
                if !sample.active {
                    calNotice = "板子已退出标定模式（超时或连接变化）。请重新按 BOOT 键并连接本页后再标定。"
                    return
                }
                if let rssi = sample.rssi {
                    calLiveRssi = rssi
                    values.append(rssi)
                }
            } catch {
                /* A7/批四: single-read hiccups are tolerated (up to 4) instead of
                 * discarding the whole step; the user stays in "sampling" state. */
                missed += 1
                if missed > 4 {
                    fail(error)
                    calNotice = "采样中断（蓝牙抖动）：已采 \(values.count) 个样本未保存，请再点一次重采。"
                    return
                }
            }
            if index < 15 { try? await Task.sleep(nanoseconds: 250_000_000) }
        }
        guard values.count >= 8 else {
            calNotice = "有效样本不足（\(values.count)/16，丢失 \(missed)）：请靠近板子后再点一次重采。"
            return
        }
        let sorted = values.sorted()
        let median: Int
        if sorted.count % 2 == 1 {
            median = sorted[sorted.count / 2]
        } else {
            median = (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
        }
        if calStepMedians.indices.contains(calStepIndex) {
            calStepMedians[calStepIndex] = median
        }
        recomputeCalibrationSuggestion()
        calNotice = "「\(currentCalibrationStepTitle)」中位 RSSI \(median) dBm（\(values.count) 个样本）。位置不满意可重采本档；满意请点“下一步”或“保存阈值”。"
    }

    func nextCalibrationStep() {
        guard calStepIndex + 1 < Self.calibrationStepTitles.count else { return }
        calStepIndex += 1
        calNotice = "请移动到「\(currentCalibrationStepTitle)」，然后采样。"
    }

    private func recomputeCalibrationSuggestion() {
        guard calStepMedians.count >= 3,
              let m1 = calStepMedians[0], let m3 = calStepMedians[1], let m5 = calStepMedians[2] else { return }
        var enter = (m1 + m3) / 2
        var exit = (m3 + m5) / 2
        enter = min(0, max(-120, enter))
        exit = min(0, max(-120, exit))
        if enter - exit < 6 { exit = enter - 6 }
        if exit < -120 {
            exit = -120
            if enter - exit < 6 { enter = -114 }
        }
        calSuggestedEnter = enter
        calSuggestedExit = exit
    }

    func saveCalibration() async {
        guard !calBusy, !calSampling, let service, let id = calibrationDeviceId,
              let enter = calSuggestedEnter, let exit = calSuggestedExit else { return }
        calBusy = true
        defer { calBusy = false }
        do {
            /* A5: cal.set's reply only carries calibration fields — merge them
             * into the existing entry instead of overwriting label/switches. */
            _ = try await service.calSet(id: id, enterRssi: enter, exitRssi: exit)
            if let index = devices.firstIndex(where: { $0.id == id }) {
                devices[index].calibrated = true
                devices[index].enterRssi = enter
                devices[index].exitRssi = exit
            }
            calNotice = "已保存标定：进入 \(enter) dBm / 离开 \(exit) dBm。板子仍在标定模式，请点“结束标定模式并恢复 HID”后才会恢复自动解锁。"
            notice = "该手机已按自身蓝牙 RSSI 保存独立阈值，后续连接将优先使用标定值。"
        } catch {
            fail(error)
            calNotice = "保存失败：\(message(error))"
        }
    }

    /// 结束板端标定模式（cal.end）：板端断开标定连接并恢复 HID 广播，手机随后自动回连。
    func endCalibration() async {
        guard !calBusy, let service else { return }
        calBusy = true
        defer { calBusy = false }
        do {
            try await service.calEnd()
            resetCalibration()
            calNotice = "已结束标定模式，板子恢复 HID 广播；本页连接将由板端断开。"
        } catch {
            fail(error)
        }
    }

    func clearCalibration(for device: BoardBoundDevice) async {
        guard !calBusy, let service else { return }
        calBusy = true
        defer { calBusy = false }
        do {
            try await service.calClear(id: device.id)
            devices = try await service.devices()
            calNotice = "已清除该手机的标定，恢复使用全局阈值。"
        } catch {
            fail(error)
        }
    }

    // MARK: Cloud credentials and flow

    func provisionCloud() async {
        guard !busy, let service, let layout else { return }
        let session = try? SessionStore(layout: layout).load()
        let raw = Bundle.main.object(forInfoDictionaryKey: "GWMControlCredential") as? String
        let placeholder: String? = (raw?.hasPrefix("$(") == true || raw?.hasPrefix("${") == true || raw?.hasPrefix("<") == true) ? nil : raw
        switch BoardCloudProvision.make(session: session ?? nil, controlCredential: placeholder) {
        case .failure(let error):
            errorMessage = error.message
        case .success(let provision):
            busy = true
            errorMessage = nil
            defer { busy = false }
            do {
                try await service.provision(provision)
                notice = "云端凭据已写入板子（仅透传，App 不保留板端副本）。"
                status = try await service.status()
            } catch {
                fail(error)
            }
        }
    }

    func clearCloud() async {
        guard !busy, let service else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            try await service.cloudClear()
            status = try await service.status()
            notice = "板端云端凭据已清除。"
        } catch {
            fail(error)
        }
    }

    func renewNow() async {
        guard !busy, let service else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            _ = try await service.renewNow(kind: "all")
            status = try await service.status()
            notice = "已请求板子立即续期令牌。"
        } catch {
            fail(error)
        }
    }

    func acknowledgeQuota() async {
        guard !busy, let service else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            try await service.acknowledgeQuota()
            status = try await service.status()
            notice = "已解除流量硬上限熔断；板子恢复发送云指令。"
        } catch {
            fail(error)
        }
    }

    // MARK: Logs / maintenance

    func loadLogs() async {
        guard !busy, let service else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            let page = try await service.logs(sinceSeq: 0, limit: 50)
            logs = page.items
        } catch {
            fail(error)
        }
    }

    func factoryReset() async {
        guard !busy, let service, let store else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            try await service.factoryReset()
            try store.remove()
            record = nil
            status = nil
            devices = []
            logs = []
            await service.close()
            self.service = nil
            phase = .idle
            notice = "已恢复出厂，板子正在重启（本机管理密钥已删除）。重启完成后点“连接”，上电 5 分钟内点“绑定这块板子”完成初始化。"
        } catch {
            fail(error)
        }
    }

    // MARK: Firmware update (BLE only)

    /// Returns nil when accepted; otherwise a user-facing error string.
    func prepareFirmware(data: Data) -> String? {
        switch BoardFirmwareOta.validate(data: data, version: firmwareVersionInput) {
        case .success(let image):
            firmwareImage = image
            otaProgress = BoardOtaProgress(phase: .idle, sentBytes: 0, totalBytes: image.data.count)
            return nil
        case .failure(let error):
            firmwareImage = nil
            return error.message
        }
    }

    func startFirmwareUpdate() async {
        guard !busy, let service, let image = firmwareImage else { return }
        busy = true
        errorMessage = nil
        notice = nil
        otaProgress = BoardOtaProgress(phase: .uploading, sentBytes: 0, totalBytes: image.data.count)
        do {
            try await service.uploadFirmware(image: image, progress: { [weak self] progress in
                Task { @MainActor in self?.otaProgress = progress }
            })
            notice = "固件已写入并通过校验，板子重启后请重新连接并靠近车辆解锁。"
            await service.close()
            self.service = nil
            phase = .idle
            status = nil
        } catch {
            otaProgress = BoardOtaProgress(phase: .failed(message(error)), sentBytes: 0, totalBytes: image.data.count)
            fail(error)
        }
        busy = false
    }

    // MARK: Helpers

    private func message(_ error: Error) -> String {
        (error as? BoardKeyError)?.message ?? error.localizedDescription
    }

    private func fail(_ error: Error) {
        errorMessage = message(error)
    }
}

// MARK: - CoreBluetooth transport (GATT management service, contract v1)

final class CoreBluetoothBoardConnection: NSObject, BoardConnection, @unchecked Sendable {
    /* CBUUID is immutable after creation; nonisolated(unsafe) satisfies Swift 6
     * strict concurrency for these process-wide constants. */
    nonisolated(unsafe) static let serviceUUID = CBUUID(string: "67774D4B-4B45-5931-8000-000000000001")
    nonisolated(unsafe) static let authUUID = CBUUID(string: "67774D4B-4B45-5931-8000-000000000002")
    nonisolated(unsafe) static let commandUUID = CBUUID(string: "67774D4B-4B45-5931-8000-000000000003")
    nonisolated(unsafe) static let notifyUUID = CBUUID(string: "67774D4B-4B45-5931-8000-000000000004")
    nonisolated(unsafe) static let dataUUID = CBUUID(string: "67774D4B-4B45-5931-8000-000000000005")

    private let queue = DispatchQueue(label: "com.gwm.ibeacon.boardkey.ble")
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var authChar: CBCharacteristic?
    private var commandChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?
    private var dataChar: CBCharacteristic?
    private var buffer = Data()
    private var poweredOn = false
    private var scanned = false
    private var openContinuation: CheckedContinuation<Void, Error>?
    private var pending: (id: UUID, continuation: CheckedContinuation<Data, Error>)?
    private var expectation: (id: Double, cmd: String)?
    private var opInFlight = false
    private var opQueue: [() -> Void] = []
    private var timeoutWork: DispatchWorkItem?
    private var openTimeoutWork: DispatchWorkItem?
    var onEvent: (@Sendable (BoardEvent) -> Void)?
    var onDisconnected: (@Sendable () -> Void)?

    func open() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.openContinuation = continuation
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.openContinuation != nil else { return }
                    self.central?.stopScan()
                    if let peripheral = self.peripheral { self.central?.cancelPeripheralConnection(peripheral) }
                    self.finishOpen(.failure(BoardKeyError(code: .timeout, message: "查找/连接板子超时，请靠近板子后重试。")))
                }
                self.openTimeoutWork = work
                self.queue.asyncAfter(deadline: .now() + 25, execute: work)
                if self.central == nil {
                    self.central = CBCentralManager(delegate: self, queue: self.queue)
                } else {
                    self.beginIfReady()
                }
            }
        }
    }

    func close() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.openTimeoutWork?.cancel()
                self.failPending(BoardKeyError(code: .cancelled))
                self.finishOpen(.failure(BoardKeyError(code: .cancelled)))
                self.opQueue = []
                self.opInFlight = false
                self.expectation = nil
                self.central?.stopScan()
                if let peripheral = self.peripheral { self.central?.cancelPeripheralConnection(peripheral) }
                self.peripheral = nil
                self.authChar = nil
                self.commandChar = nil
                self.notifyChar = nil
                self.dataChar = nil
                self.scanned = false
                self.buffer = Data()
                continuation.resume()
            }
        }
    }

    func setAdminKey(_ keyHex: String) async throws {
        let object: [String: Any] = [
            "id": Int.random(in: 1...999_999), "version": 1, "cmd": "setAdminKey", "params": ["key": keyHex],
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [])
        let reply = try await writeJSON(data, auth: true)
        try Self.ensureOK(reply)
    }

    func perform(_ requestJSON: Data) async throws -> Data {
        let object = (try? JSONSerialization.jsonObject(with: requestJSON)) as? [String: Any]
        let cmd = object?["cmd"] as? String ?? ""
        let usesAuthCharacteristic = ["hello", "auth", "setAdminKey"].contains(cmd)
        return try await writeJSON(requestJSON, auth: usesAuthCharacteristic)
    }

    func writeFrame(_ frame: Data) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            queue.async {
                guard let peripheral = self.peripheral, let dataChar = self.dataChar else {
                    continuation.resume(throwing: BoardKeyError(code: .transport, message: "尚未连接板子的管理服务。"))
                    return
                }
                self.enqueueOp {
                    // Frame acks arrive with id 0 (ota.chunk / cloud.field).
                    self.expectation = (0, "")
                    self.beginPending(continuation, timeout: 15)
                    peripheral.writeValue(frame, for: dataChar, type: .withResponse)
                }
            }
        }
    }

    private func writeJSON(_ data: Data, auth: Bool) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            queue.async {
                guard let peripheral = self.peripheral else {
                    continuation.resume(throwing: BoardKeyError(code: .transport, message: "尚未连接板子。"))
                    return
                }
                guard let characteristic = auth ? self.authChar : self.commandChar else {
                    continuation.resume(throwing: BoardKeyError(code: .transport, message: "管理特征尚未就绪。"))
                    return
                }
                let maxWrite = min(512, peripheral.maximumWriteValueLength(for: .withResponse))
                guard data.count <= maxWrite else {
                    continuation.resume(throwing: BoardKeyError(code: .invalid, message: "命令负载超过单次写入上限。"))
                    return
                }
                let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let id = (object?["id"] as? NSNumber)?.doubleValue ?? 0
                let cmd = object?["cmd"] as? String ?? ""
                self.enqueueOp {
                    self.expectation = (id, cmd)
                    self.beginPending(continuation, timeout: Self.timeoutSeconds(for: cmd))
                    peripheral.writeValue(data, for: characteristic, type: .withResponse)
                }
            }
        }
    }

    // MARK: Serialized operation queue + response matching (batch 2, audit A2)

    private func enqueueOp(_ op: @escaping () -> Void) {
        opQueue.append(op)
        pumpOps()
    }

    private func pumpOps() {
        guard !opInFlight, let next = opQueue.first else { return }
        opQueue.removeFirst()
        opInFlight = true
        next()
    }

    private func finishOp() {
        opInFlight = false
        pumpOps()
    }

    private func beginPending(_ continuation: CheckedContinuation<Data, Error>, timeout: Double) {
        let id = UUID()
        pending = (id, continuation)
        let work = DispatchWorkItem { [weak self] in
            guard let self, let pending = self.pending, pending.id == id else { return }
            self.pending = nil
            self.expectation = nil
            self.buffer = Data() // stale bytes must not poison the next request
            self.finishOp()
            pending.continuation.resume(throwing: BoardKeyError(code: .timeout))
        }
        timeoutWork = work
        queue.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    private func failPending(_ error: Error) {
        guard let pending = pending else { return }
        timeoutWork?.cancel()
        self.pending = nil
        expectation = nil
        buffer = Data()
        finishOp()
        pending.continuation.resume(throwing: error)
    }

    /// Byte length of the first complete top-level JSON object in data (brace
    /// depth counted outside strings), or nil when incomplete/malformed. This
    /// frames concatenated notifications correctly (events between responses).
    private static func firstJSONObjectLength(in data: Data) -> Int? {
        var depth = 0
        var inString = false
        var escaped = false
        var started = false
        for (index, byte) in data.enumerated() {
            if inString {
                if escaped { escaped = false }
                else if byte == 0x5C { escaped = true }
                else if byte == 0x22 { inString = false }
                continue
            }
            switch byte {
            case 0x22: inString = true
            case 0x7B, 0x5B:
                if !started && byte == 0x5B { return nil } // responses always start with '{'
                started = true
                depth += 1
            case 0x7D, 0x5D:
                guard started, depth > 0 else { return nil }
                depth -= 1
                if depth == 0 { return index + 1 }
            default:
                break
            }
        }
        return nil
    }

    private static func timeoutSeconds(for cmd: String) -> Double {
        switch cmd {
        case "cloud.renewNow", "cloud.testSend": return 60
        case "modem.status": return 45
        case "ota.end": return 30
        default: return 15
        }
    }

    private func finishOpen(_ result: Result<Void, Error>) {
        openTimeoutWork?.cancel()
        openTimeoutWork = nil
        guard let continuation = openContinuation else { return }
        openContinuation = nil
        switch result {
        case .success: continuation.resume()
        case .failure(let error): continuation.resume(throwing: error)
        }
    }

    private func beginIfReady() {
        guard poweredOn, openContinuation != nil else { return }
        if let peripheral {
            switch peripheral.state {
            case .connected:
                if peripheral.services?.contains(where: { $0.uuid == Self.serviceUUID }) != true {
                    peripheral.discoverServices([Self.serviceUUID])
                }
            case .disconnected:
                central?.connect(peripheral, options: nil)
            default:
                break
            }
        } else if !scanned {
            scanned = true
            central?.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        }
    }

    private static func ensureOK(_ reply: Data) throws {
        guard let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
            throw BoardKeyError(code: .transport, message: "板端返回内容无法解析。")
        }
        if let ok = object["ok"] as? Bool, ok == false {
            let code = (object["error"] as? String).flatMap(BoardKeyErrorCode.init(rawValue:)) ?? .transport
            throw BoardKeyError(code: code, message: object["message"] as? String)
        }
    }
}

extension CoreBluetoothBoardConnection: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        poweredOn = central.state == .poweredOn
        if poweredOn {
            beginIfReady()
        } else if central.state != .unknown && central.state != .resetting {
            finishOpen(.failure(BoardKeyError(code: .transport, message: "蓝牙不可用，请在系统设置中开启蓝牙后重试。")))
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let advertisedName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        guard advertisedName == "GWM-Key C3" else { return }
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        self.peripheral = nil
        scanned = false
        finishOpen(.failure(BoardKeyError(code: .transport, message: "连接板子失败，请靠近后重试。")))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        self.peripheral = nil
        authChar = nil
        commandChar = nil
        notifyChar = nil
        dataChar = nil
        scanned = false
        buffer = Data()
        expectation = nil
        opQueue = []
        opInFlight = false
        timeoutWork?.cancel()
        failPending(BoardKeyError(code: .transport, message: "与板子的连接已断开。"))
        finishOpen(.failure(BoardKeyError(code: .transport, message: "与板子的连接已断开。")))
        onDisconnected?()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            finishOpen(.failure(error))
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            finishOpen(.failure(BoardKeyError(code: .transport, message: "板子未提供管理服务。")))
            return
        }
        peripheral.discoverCharacteristics([Self.authUUID, Self.commandUUID, Self.notifyUUID, Self.dataUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            finishOpen(.failure(error))
            return
        }
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case Self.authUUID: authChar = characteristic
            case Self.commandUUID: commandChar = characteristic
            case Self.notifyUUID: notifyChar = characteristic
            case Self.dataUUID: dataChar = characteristic
            default: break
            }
        }
        guard let notify = notifyChar else {
            finishOpen(.failure(BoardKeyError(code: .transport, message: "管理特征不完整。")))
            return
        }
        peripheral.setNotifyValue(true, for: notify)
        if notify.isNotifying { finishOpen(.success(())) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            finishOpen(.failure(error))
            return
        }
        if characteristic.isNotifying { finishOpen(.success(())) }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error { failPending(BoardKeyError(code: .transport, message: "写入板子失败。")) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            failPending(BoardKeyError(code: .transport))
            return
        }
        guard characteristic.uuid == Self.notifyUUID, let value = characteristic.value else { return }
        buffer.append(value)
        // Incremental framing: peel off complete top-level JSON objects so an
        // event pushed between two responses (or concatenated messages) never
        // corrupts request/response matching (audit A2).
        while let length = Self.firstJSONObjectLength(in: buffer) {
            let message = buffer.subdata(in: 0..<length)
            buffer.removeSubrange(0..<length)
            guard let object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any] else { continue }
            if object["event"] != nil {
                // Board-initiated event (a device event's "id" is a peer hash,
                // NOT a request id): dispatch and keep waiting for the response.
                if let event = BoardJSON.event(object) { onEvent?(event) }
                continue
            }
            let replyId = (object["id"] as? NSNumber)?.doubleValue ?? 0
            let replyCmd = object["cmd"] as? String ?? ""
            guard let expectation, replyId == expectation.id || (replyId == 0 && expectation.id == 0) else {
                continue // stale response from a superseded request: drop it
            }
            self.expectation = nil
            timeoutWork?.cancel()
            let pending = self.pending
            self.pending = nil
            finishOp()
            pending?.continuation.resume(returning: message)
        }
        if buffer.count > 8192 {
            buffer = Data()
            failPending(BoardKeyError(code: .transport, message: "板子返回内容过长，无法解析。"))
        }
    }
}
