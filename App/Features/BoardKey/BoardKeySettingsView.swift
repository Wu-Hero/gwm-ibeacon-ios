import GWMCore
import GWMKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct BoardKeySettingsView: View {
    @State private var controller: BoardKeyController
    @State private var showProvisionConfirm = false
    @State private var showResetConfirm = false
    @State private var showFirmwareConfirm = false
    @State private var showFirmwarePicker = false
    @State private var firmwareFileError: String?
    @State private var forgetCandidate: BoardBoundDevice?

    init() {
        let layout = try? AppBootstrap.applicationLayout(
            protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable
        )
        _controller = State(initialValue: BoardKeyController(layout: layout))
    }

    var body: some View {
        List {
            connectionSection
            devicesSection
            policySection
            calibrationSection
            cloudSection
            firmwareSection
            logsSection
            maintenanceSection
        }
        .navigationTitle("蓝牙钥匙（车载板）")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("写入云端凭据？", isPresented: $showProvisionConfirm, titleVisibility: .visible) {
            Button("确认写入") { Task { await controller.provisionCloud() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将把当前账号的 ssoToken、accessToken、securityToken、安防密码密文写入车上板子；板子用它们在 4G 上发起车控并按 7/30 天续期。App 不保留板端副本。")
        }
        .confirmationDialog("恢复出厂？", isPresented: $showResetConfirm, titleVisibility: .visible) {
            Button("恢复出厂", role: .destructive) { Task { await controller.factoryReset() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清除板端所有绑定手机、云端凭据、配置与日志，并删除本机保存的管理密钥。")
        }
        .confirmationDialog("开始固件更新？", isPresented: $showFirmwareConfirm, titleVisibility: .visible) {
            Button("开始更新") { Task { await controller.startFirmwareUpdate() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("升级期间暂停 HID 广播并断开占槽手机，板子停止扫描与车控；固件经蓝牙上传，不消耗 4G 流量；校验失败或中断保持旧固件。")
        }
        .confirmationDialog(
            "解绑这台手机？",
            isPresented: Binding(
                get: { forgetCandidate != nil },
                set: { if !$0 { forgetCandidate = nil } }
            ),
            presenting: forgetCandidate
        ) { device in
            Button("解绑", role: .destructive) { Task { await controller.forget(device) } }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("解除后这台手机不再触发板子的解锁/闭锁。")
        }
        .fileImporter(isPresented: $showFirmwarePicker, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            handleFirmwarePick(result)
        }
        .onDisappear {
            // 离开设置页释放单槽连接，手机才能回连（OTA 进行中除外）。
            if !controller.otaProgress.isActive {
                Task { await controller.disconnect() }
            }
        }
    }

    // MARK: Sections

    private var connectionSection: some View {
        Section("车载板") {
            LabeledContent("状态", value: controller.phase.title)
            if let status = controller.status {
                LabeledContent("固件版本", value: status.firmwareVersion)
                LabeledContent("HID 类型", value: status.hidTitle)
                LabeledContent("占槽手机", value: status.slotDeviceId ?? "无")
                LabeledContent("被拒拉黑", value: "\(status.blockedCount) 台")
                LabeledContent("云端凭据", value: status.tokenSummary)
                if let event = status.lastEvent { LabeledContent("最近事件", value: event) }
                if let command = status.lastCommand { LabeledContent("最近命令", value: command) }
            }
            HStack {
                Button("连接") { Task { await controller.connect() } }
                    .disabled(controller.busy || controller.phase == .connecting || controller.phase == .ready)
                Button("刷新") { Task { await controller.refresh() } }
                    .disabled(!controller.connected || controller.busy)
                Button("断开") { Task { await controller.disconnect() } }
                    .disabled(controller.phase == .idle) // 连接中可点：取消
            }
            if let last = controller.lastEventText {
                LabeledContent("最近事件", value: last)
            }
            if case .needsBinding = controller.phase {
                Button("绑定这块板子") { Task { await controller.bindNewBoard() } }
                    .disabled(controller.busy)
                Text("板子上电后 5 分钟内，或按一下板上 BOOT 键打开的 120 秒窗口内才能绑定；管理密钥保存在 App 存储（不存 Keychain），重装 App 后需重新上电或按 BOOT 键再绑定。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let errorMessage = controller.errorMessage {
                Text(errorMessage).font(.footnote).foregroundStyle(.red)
            }
            if let notice = controller.notice {
                Text(notice).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var devicesSection: some View {
        Section("已绑定手机（同时只连一台）") {
            HStack {
                Button("打开配对窗口（120 秒）") { Task { await controller.openPairWindow() } }
                    .disabled(!controller.connected || controller.busy)
                Button("关闭") { Task { await controller.closePairWindow() } }
                    .disabled(controller.pairExpiresAtMs == nil)
            }
            if let expires = controller.pairExpiresAtMs {
                Text("配对窗口打开至 \(timeText(expires))；窗口内只接受一次成功配对，成功即关窗。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if controller.devices.isEmpty {
                Text(controller.connected ? "还没有绑定手机。" : "连接板子后显示绑定列表。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(controller.devices) { device in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(device.label).font(.body.weight(.medium))
                        Spacer()
                        Text(device.stateText).font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("启用", isOn: Binding(
                        get: { device.enabled },
                        set: { value in Task { await controller.update(device, enabled: value) } }
                    ))
                    Toggle("允许解锁", isOn: Binding(
                        get: { device.allowUnlock },
                        set: { value in Task { await controller.update(device, allowUnlock: value) } }
                    ))
                    Toggle("允许闭锁", isOn: Binding(
                        get: { device.allowLock },
                        set: { value in Task { await controller.update(device, allowLock: value) } }
                    ))
                    Text(device.calibrationSummary)
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("踢出当前连接") { Task { await controller.kick(device) } }
                            .disabled(!device.connected || controller.busy)
                        Spacer()
                        Button("解绑", role: .destructive) { forgetCandidate = device }
                    }
                    .font(.footnote)
                }
            }
        }
    }

    private var policySection: some View {
        Section("阈值与策略") {
            Stepper("进入阈值 \(controller.draftConfig.enterRssi) dBm",
                    value: $controller.draftConfig.enterRssi, in: -100 ... -20)
            Stepper("离开阈值 \(controller.draftConfig.exitRssi) dBm",
                    value: $controller.draftConfig.exitRssi, in: -110 ... -30)
            Stepper("进入保持 \(controller.draftConfig.enterHoldS) 秒",
                    value: $controller.draftConfig.enterHoldS, in: 1 ... 60)
            Stepper("离开保持 \(controller.draftConfig.exitHoldS) 秒",
                    value: $controller.draftConfig.exitHoldS, in: 1 ... 60)
            Stepper("解锁冷却 \(controller.draftConfig.coolDownS) 秒",
                    value: $controller.draftConfig.coolDownS, in: 0 ... 600, step: 5)
            Stepper("解锁窗口上限 \(controller.draftConfig.unlockWindowMax) 次 / 10 分钟",
                    value: $controller.draftConfig.unlockWindowMax, in: 1 ... 10)
            Picker("HID 类型（台架 T1 选定默认）", selection: $controller.draftConfig.hidMode) {
                ForEach(BoardHidMode.allCases, id: \.rawValue) { mode in
                    Text(mode.title).tag(mode.rawValue)
                }
            }
            Stepper("流量软上限 \(controller.draftConfig.flowSoftBytes / 1_048_576) MB",
                    value: Binding(
                        get: { controller.draftConfig.flowSoftBytes / 1_048_576 },
                        set: { controller.draftConfig.flowSoftBytes = $0 * 1_048_576 }
                    ), in: 1 ... 100, step: 5)
            Stepper("流量硬上限 \(controller.draftConfig.flowHardBytes / 1_048_576) MB",
                    value: Binding(
                        get: { controller.draftConfig.flowHardBytes / 1_048_576 },
                        set: { controller.draftConfig.flowHardBytes = $0 * 1_048_576 }
                    ), in: 1 ... 100, step: 5)
            if let invalid = controller.draftConfig.validationError() {
                Text(invalid).font(.footnote).foregroundStyle(.red)
            }
            HStack {
                Button("保存策略") { Task { await controller.saveConfig() } }
                    .disabled(!controller.connected || controller.busy || controller.draftConfig.validationError() != nil)
                Spacer()
                Button("恢复默认") { controller.resetDraft() }
                    .disabled(controller.busy)
            }
            Text("进入阈值必须高于离开阈值（滞回）；闭锁不受解锁频次闸门限制。").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var selectedCalibrationDevice: BoardBoundDevice? {
        if let id = controller.calibrationDeviceId {
            return controller.devices.first(where: { $0.id == id })
        }
        return controller.devices.first
    }

    private var calibrationSection: some View {
        Section("RSSI 标定（按手机分别保存）") {
            Text("1. 按一下板上 BOOT 键进入标定模式（约 180 秒，HID 会断开，广播改为仅管理/标定服务）。\n2. 回到本页点“连接”（App 以唯一 BLE 连接接入，不需要第二台手机）。\n3. 选择要标定的手机，按 1 米 → 3 米 → 5 米 → 口袋/遮挡逐档采样；保存后该手机使用自己的阈值，其他手机继续用全局阈值。")
                .font(.footnote).foregroundStyle(.secondary)
            if controller.devices.isEmpty {
                Text("连接板子后显示可标定的已绑定手机。").font(.footnote).foregroundStyle(.secondary)
            } else {
                Picker("标定对象", selection: Binding(
                    get: { controller.calibrationDeviceId ?? controller.devices.first?.id ?? "" },
                    set: { controller.selectCalibrationDevice($0) }
                )) {
                    ForEach(controller.devices) { device in
                        Text("\(device.label) · \(String(device.id.suffix(6)))").tag(device.id)
                    }
                }
                LabeledContent("当前档位", value: controller.currentCalibrationStepTitle)
                LabeledContent("实时 RSSI", value: controller.calLiveRssi.map { "\($0) dBm" } ?? "--")
                LabeledContent("本档中位", value: controller.currentCalibrationMedian.map { "\($0) dBm" } ?? "--")
                Text(controller.calibrationReadingsSummary)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                if let enter = controller.calSuggestedEnter, let exit = controller.calSuggestedExit {
                    LabeledContent("建议阈值", value: "进入 \(enter) / 离开 \(exit) dBm")
                    Text("计算：进入取 1m 与 3m 中位中点，离开取 3m 与 5m 中位中点，并保证滞回 ≥6 dB；保存前请确认数值合理。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let notice = controller.calNotice {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }
                HStack {
                    Button("检查标定模式") {
                        guard let device = selectedCalibrationDevice else { return }
                        Task { await controller.beginCalibration(for: device) }
                    }
                    .disabled(!controller.connected || controller.busy || controller.calBusy || controller.calSampling)
                    Button("采样当前档（约 4 秒）") {
                        Task { await controller.sampleCalibrationStep() }
                    }
                    .disabled(!controller.connected || controller.busy || controller.calBusy || controller.calSampling || controller.calibrationDeviceId == nil)
                }
                HStack {
                    Button("下一步") { controller.nextCalibrationStep() }
                        .disabled(controller.calSampling || controller.calBusy || controller.currentCalibrationMedian == nil || controller.calStepIndex >= BoardKeyController.calibrationStepTitles.count - 1)
                    Spacer()
                    Button("保存阈值") { Task { await controller.saveCalibration() } }
                        .disabled(!controller.connected || controller.calBusy || controller.calSampling || controller.calSuggestedEnter == nil)
                }
                HStack {
                    Button("清除该手机标定", role: .destructive) {
                        guard let device = selectedCalibrationDevice else { return }
                        Task { await controller.clearCalibration(for: device) }
                    }
                    .disabled(!controller.connected || controller.calBusy || controller.calSampling)
                    Spacer()
                    Button("重置采样") { controller.resetCalibration() }
                        .disabled(controller.calSampling || controller.calBusy)
                }
                .font(.footnote)
                HStack {
                    Button("结束标定模式并恢复 HID") {
                        Task { await controller.endCalibration() }
                    }
                    .disabled(!controller.connected || controller.calBusy || controller.calSampling)
                    Spacer()
                }
                .font(.footnote)
            }
        }
    }

    private var cloudSection: some View {
        Section("云端凭据与 4G 流量") {
            if let flow = controller.status?.flow {
                Text(flow.summary)
                ProgressView(value: flow.fractionUsed)
                if flow.tripped {
                    Text("已触发硬上限熔断：板子停发云指令（HID 仍工作）。")
                        .font(.footnote).foregroundStyle(.red)
                    Button("解除流量熔断") { Task { await controller.acknowledgeQuota() } }
                        .disabled(!controller.connected || controller.busy)
                }
            } else {
                Text("连接板子后显示今日 / 近 30 天 4G 用量。").font(.footnote).foregroundStyle(.secondary)
            }
            Text("4G 卡 100 MB/月：板子只在车控事件与令牌续期时按需激活 PDP，发完即关；不做轮询、遥测、日志上传与 4G OTA。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("写入云端凭据（使用当前 App 会话）") { showProvisionConfirm = true }
                .disabled(!controller.connected || controller.busy || !controller.canProvisionCloud)
            if !controller.canProvisionCloud {
                Text("当前未登录或缺少安防凭据，请先在 App 完成登录并取得车控授权。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            HStack {
                Button("立即续期板端令牌") { Task { await controller.renewNow() } }
                    .disabled(!controller.connected || controller.busy)
                Spacer()
                Button("清除板端凭据", role: .destructive) { Task { await controller.clearCloud() } }
                    .disabled(!controller.connected || controller.busy)
            }
        }
    }

    private var firmwareSection: some View {
        Section("固件更新（经蓝牙，不走 4G）") {
            if let image = controller.firmwareImage {
                Text("已选择：版本 \(image.version) · \(BoardFlowStatus.megabytes(image.data.count)) · SHA-256 \(image.sha256Hex.prefix(12))…")
                    .font(.footnote)
            } else {
                Text("选择 ESP-IDF 应用镜像 .bin（≤1.5 MB，ESP32-C3）。").font(.footnote).foregroundStyle(.secondary)
            }
            TextField("固件版本号（如 4.0.20）", text: $controller.firmwareVersionInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("选择固件文件") { showFirmwarePicker = true }
                .disabled(!controller.connected || controller.busy)
            if let firmwareFileError {
                Text(firmwareFileError).font(.footnote).foregroundStyle(.red)
            }
            Button("开始更新") { showFirmwareConfirm = true }
                .disabled(controller.firmwareImage == nil || !controller.connected || controller.busy || controller.otaProgress.isActive)
            if controller.otaProgress.phase != .idle {
                Text(controller.otaProgress.statusText).font(.footnote)
                if let value = controller.otaProgress.progressValue {
                    ProgressView(value: value)
                }
            }
            Text("升级期间板子暂停 HID 广播并断开占槽手机，不扫描不发车控；上传完成后板子校验 SHA-256 并重启，失败或中断保持旧固件。上传时请保持 App 在前台并靠近板子。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var logsSection: some View {
        Section("板端日志（环形，最多 200 条，脱敏）") {
            Button("重新拉取日志") { Task { await controller.loadLogs() } }
                .disabled(!controller.connected || controller.busy)
            if controller.logs.isEmpty {
                Text("暂无日志").font(.footnote).foregroundStyle(.secondary)
            } else {
                ShareLink(item: controller.exportedLogs) {
                    Label("导出脱敏日志", systemImage: "square.and.arrow.up")
                }
                ForEach(controller.logs) { item in
                    Text(item.exportLine).font(.caption.monospaced()).lineLimit(3)
                }
            }
        }
    }

    private var maintenanceSection: some View {
        Section("维护") {
            Button("恢复出厂（清除绑定、凭据与日志）", role: .destructive) { showResetConfirm = true }
                .disabled(!controller.connected || controller.busy || controller.otaProgress.isActive)
            Text("板子升级或恢复出厂后，绑定手机需重新靠近并通过系统蓝牙回连；重启/换机按基线处理，不立即发指令。配对/重绑也可按板上 BOOT 键打开 120 秒窗口，RESET 键为硬件复位。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    // MARK: Helpers

    private func timeText(_ ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        return date.formatted(date: .omitted, time: .shortened)
    }

    private func handleFirmwarePick(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                if let error = controller.prepareFirmware(data: data) {
                    firmwareFileError = error
                } else {
                    firmwareFileError = nil
                }
            } catch {
                firmwareFileError = "读取固件文件失败：\(error.localizedDescription)"
            }
        case .failure(let error):
            firmwareFileError = error.localizedDescription
        }
    }
}
