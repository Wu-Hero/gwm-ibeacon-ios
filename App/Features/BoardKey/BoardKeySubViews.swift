import Charts
import GWMCore
import GWMKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 1. Phones & pairing

struct BoardKeyPhonesView: View {
    let controller: BoardKeyController

    @State private var forgetCandidate: BoardBoundDevice?
    @State private var renameCandidate: BoardBoundDevice?
    @State private var renameText = ""

    var body: some View {
        List {
            Section("如何配对") {
                Text(BoardKeyCopy.bootBindingGuide(status: controller.status))
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                Text(BoardKeyCopy.firstPairSteps)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(BoardKeyCopy.singleSlotGuide)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("配对窗口") {
                TimelineView(.periodic(from: Date(), by: 1)) { _ in
                    if let deadline = controller.pairExpiresAtMs, deadline > controller.nowMs {
                        Text("剩余 \(controller.pairCountdownText)，配对成功后自动关闭。")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.orange)
                    } else {
                        Text("配对窗口已关闭。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    Button("打开配对窗口（120 秒）") {
                        Task {
                            await controller.openPairWindow(seconds: 120)
                        }
                    }
                    .disabled(!controller.canEditBoard)
                    .accessibilityIdentifier("boardkey.pair.open")

                    Button("关闭配对窗口") {
                        Task {
                            await controller.closePairWindow()
                        }
                    }
                    .disabled(!controller.canEditBoard || controller.pairExpiresAtMs == nil)
                }
                .buttonStyle(.bordered)
                if let note = controller.pairWindowNote {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("已绑定手机") {
                if controller.devices.isEmpty {
                    Text(controller.connected ? "还没有绑定手机。" : "连接板子后显示绑定列表。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(controller.devices) { device in
                    deviceCard(device)
                }
                if let error = controller.errorMessage {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
                if let notice = controller.notice {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("手机与配对")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "解绑这台手机？",
            isPresented: Binding(
                get: { forgetCandidate != nil },
                set: { isPresented in
                    if !isPresented {
                        forgetCandidate = nil
                    }
                }
            ),
            presenting: forgetCandidate
        ) { device in
            Button("解绑", role: .destructive) {
                Task {
                    await controller.forget(device)
                }
            }
            Button("取消", role: .cancel) {}
        } message: { device in
            Text("解绑后，“\(device.label)”将无法再触发自动解闭锁。解绑本身不会锁车。")
        }
        .alert(
            "重命名手机",
            isPresented: Binding(
                get: { renameCandidate != nil },
                set: { isPresented in
                    if !isPresented {
                        renameCandidate = nil
                    }
                }
            ),
            presenting: renameCandidate
        ) { device in
            TextField("手机名称", text: $renameText)
            Button("保存") {
                Task {
                    await controller.renameDevice(device, to: renameText)
                }
            }
            .disabled(BoardDeviceLabel.validationError(for: renameText) != nil)
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("已用 \(renameText.utf8.count)/31 字节。一个汉字通常占 3 字节。")
        }
    }

    private func deviceCard(_ device: BoardBoundDevice) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(device.label)（标识尾号 \(String(device.id.suffix(4)))）")
                .font(.body.weight(.medium))
            Text("\(device.stateText) · \(device.permissionSummary)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(device.calibrationSummary)
                .font(.caption)
                .foregroundStyle(.secondary)

            if device.permissionsKnown {
                Toggle("启用", isOn: Binding(
                    get: { device.enabled },
                    set: { value in
                        Task {
                            await controller.update(device, enabled: value)
                        }
                    }
                ))
                .disabled(!controller.canEditBoard)
                Toggle("允许解锁", isOn: Binding(
                    get: { device.allowUnlock },
                    set: { value in
                        Task {
                            await controller.update(device, allowUnlock: value)
                        }
                    }
                ))
                .disabled(!controller.canEditBoard)
                Toggle("允许闭锁", isOn: Binding(
                    get: { device.allowLock },
                    set: { value in
                        Task {
                            await controller.update(device, allowLock: value)
                        }
                    }
                ))
                .disabled(!controller.canEditBoard)
            } else {
                Text("暂时无法确认权限，请刷新后重试。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            VStack(alignment: .leading, spacing: 10) {
                Button("断开此手机") {
                    Task {
                        await controller.kick(device)
                    }
                }
                .disabled(!controller.canEditBoard || (!device.connected && device.id != controller.status?.slotDeviceId))

                Button("重命名") {
                    renameText = BoardDeviceLabel.repairedLabel(device.label, fallbackID: device.id)
                    renameCandidate = device
                }
                .disabled(!controller.canEditBoard)

                Button("解绑这台手机", role: .destructive) {
                    forgetCandidate = device
                }
                .disabled(!controller.canEditBoard)
            }
            .buttonStyle(.bordered)
            .font(.footnote)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - 2. Distance, policy & calibration

struct BoardKeyDistanceView: View {
    let controller: BoardKeyController

    @State private var showClearCalConfirm = false

    private func draftBinding<T>(_ keyPath: WritableKeyPath<BoardConfig, T>) -> Binding<T> {
        Binding(
            get: { controller.draftConfig[keyPath: keyPath] },
            set: { value in
                controller.updateDraft { config in
                    config[keyPath: keyPath] = value
                }
            }
        )
    }

    var body: some View {
        List {
            policySection
            calibrationSection
        }
        .navigationTitle("距离与标定")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("清除所选手机的独立标定？", isPresented: $showClearCalConfirm, titleVisibility: .visible) {
            Button("清除标定", role: .destructive) {
                if let device = controller.selectedCalibrationDevice {
                    Task {
                        await controller.clearCalibration(for: device)
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清除后，这台手机将使用通用距离设置。")
        }
    }

    private var policySection: some View {
        Section("通用距离设置") {
            if let saved = controller.savedConfig {
                BoardSummaryRow(
                    title: "已保存",
                    value: "靠近 \(saved.enterRssi) / 离开 \(saved.exitRssi) dBm，保持 \(saved.enterHoldS)/\(saved.exitHoldS) 秒，冷却 \(saved.coolDownS) 秒，每 10 分钟最多解锁 \(saved.unlockWindowMax) 次，\(saved.hidTitle)"
                )
            } else {
                Text("连接后可查看已保存的设置。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let status = controller.status {
                let effText = status.effectiveThresholds.map { "进入 \($0.enterRssi) / 离开 \($0.exitRssi) dBm" } ?? "未报告"
                BoardSummaryRow(
                    title: "当前生效",
                    value: "\(effText) · \(status.thresholdSource?.title ?? "来源未知") · \(status.activeHidTitle)\(status.pendingRestart == true ? "（更改将在重启后生效）" : "")"
                )
            }
            if let migration = controller.policyMigrationNotice {
                Text(migration).font(.footnote).foregroundStyle(.orange)
            }

            Stepper("进入阈值 \(controller.draftConfig.enterRssi) dBm", value: draftBinding(\.enterRssi), in: -120 ... 0)
            Stepper("离开阈值 \(controller.draftConfig.exitRssi) dBm", value: draftBinding(\.exitRssi), in: -120 ... 0)
            Stepper("进入保持 \(controller.draftConfig.enterHoldS) 秒", value: draftBinding(\.enterHoldS), in: 1 ... 60)
            Stepper("离开保持 \(controller.draftConfig.exitHoldS) 秒", value: draftBinding(\.exitHoldS), in: 1 ... 60)
            Stepper("解锁冷却 \(controller.draftConfig.coolDownS) 秒", value: draftBinding(\.coolDownS), in: 0 ... 600, step: 5)
            Stepper("解锁上限 \(controller.draftConfig.unlockWindowMax) 次 / 10 分钟", value: draftBinding(\.unlockWindowMax), in: 1 ... 4)
            Picker("蓝牙设备类型（重启后生效）", selection: draftBinding(\.hidMode)) {
                ForEach(BoardHidMode.allCases, id: \.rawValue) { mode in
                    Text(mode.title).tag(mode.rawValue)
                }
            }
            Stepper("流量提醒值 \(controller.draftConfig.flowSoftBytes / 1_048_576) MB", value: draftFlowBinding(isSoft: true), in: 1 ... 100, step: 5)
            Stepper("流量停用值 \(controller.draftConfig.flowHardBytes / 1_048_576) MB", value: draftFlowBinding(isSoft: false), in: 1 ... 100, step: 5)

            Text(controller.draftDirty ? "修改尚未保存，刷新不会覆盖。" : "与已保存的设置一致。")
                .font(.caption)
                .foregroundStyle(controller.draftDirty ? .orange : .secondary)
            if let invalid = controller.draftConfig.validationError() {
                Text(invalid).font(.footnote).foregroundStyle(.red)
            }

            VStack(alignment: .leading, spacing: 10) {
                Button("保存设置") {
                    Task {
                        await controller.saveConfig()
                    }
                }
                .disabled(!controller.canEditBoard || controller.draftConfig.validationError() != nil)
                .accessibilityIdentifier("boardkey.policy.save")

                Button("填入推荐值") {
                    controller.resetDraft()
                }
                .disabled(controller.isUiBusy)

                Button("刷新已保存的设置") {
                    Task {
                        await controller.refresh()
                    }
                }
                .disabled(!controller.connected || controller.isUiBusy)
            }
            .buttonStyle(.bordered)
            if let notice = controller.notice {
                Text(notice).font(.footnote).foregroundStyle(.secondary)
            }
            if let error = controller.errorMessage {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
    }

    private func draftFlowBinding(isSoft: Bool) -> Binding<Int> {
        Binding(
            get: {
                let bytes = isSoft ? controller.draftConfig.flowSoftBytes : controller.draftConfig.flowHardBytes
                return max(1, bytes / 1_048_576)
            },
            set: { mb in
                controller.updateDraft { config in
                    if isSoft {
                        config.flowSoftBytes = mb * 1_048_576
                    } else {
                        config.flowHardBytes = mb * 1_048_576
                    }
                }
            }
        )
    }

    private var calibrationSection: some View {
        Section("按手机标定距离") {
            Text(BoardKeyCopy.bootCalibrationGuide(status: controller.status))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TimelineView(.periodic(from: Date(), by: 1)) { _ in
                Text("标定剩余：\(controller.calCountdownText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Picker("标定对象", selection: Binding(
                get: { controller.calibrationDeviceId ?? "" },
                set: { value in
                    controller.selectCalibrationDevice(value.isEmpty ? nil : value)
                }
            )) {
                Text("请选择手机").tag("")
                ForEach(controller.devices) { device in
                    Text("\(device.label) · 尾号 \(String(device.id.suffix(4)))").tag(device.id)
                }
            }
            .accessibilityIdentifier("boardkey.cal.target")

            Text(controller.calibrationTargetSummary).font(.footnote)

            Toggle("已核对名称和尾号，确认是本机", isOn: Binding(
                get: { controller.calibrationTargetConfirmed },
                set: { value in
                    controller.setCalibrationTargetConfirmed(value)
                }
            ))
            .disabled(controller.calibrationDeviceId == nil || controller.isUiBusy)

            if let slot = controller.status?.slotDeviceId,
               let target = controller.calibrationDeviceId, slot != target {
                Text("当前连接的手机与所选手机不一致。请确认选择的是手中这台手机，避免把标定结果保存到其他手机。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if controller.devices.isEmpty {
                Text(controller.connected
                     ? "还没有绑定手机。你仍可直接结束标定。"
                     : "连接车载板后，请选择要标定的手机。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            BoardSummaryRow(title: "当前采样位置", value: controller.currentCalibrationStepTitle)
            BoardSummaryRow(title: "实时蓝牙信号", value: controller.calLiveRssi.map { "\($0) dBm" } ?? "--")
            Text(controller.calibrationReadingsSummary)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            if let enter = controller.calSuggestedEnter, let exit = controller.calSuggestedExit {
                BoardSummaryRow(title: "建议阈值", value: "进入 \(enter) / 离开 \(exit) dBm")
            }
            if let anomaly = controller.calAnomalyWarning {
                Text(anomaly).font(.footnote).foregroundStyle(.red)
            }
            if let pocket = controller.calPocketNotice {
                Text(pocket).font(.caption).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 10) {
                Button("检查标定模式") {
                    Task {
                        await controller.beginCalibration()
                    }
                }
                .disabled(!controller.connected || controller.isUiBusy)

                Button("在此位置采样（约 4 秒）") {
                    Task {
                        await controller.sampleCalibrationStep()
                    }
                }
                .disabled(!controller.canSampleCalibration)
                .accessibilityIdentifier("boardkey.cal.sample")

                Button("上一档") {
                    controller.previousCalibrationStep()
                }
                .disabled(controller.calStepIndex == 0 || controller.isUiBusy)

                Button("下一档") {
                    controller.nextCalibrationStep()
                }
                .disabled(controller.calStepIndex >= BoardKeyController.calibrationStepTitles.count - 1 || controller.isUiBusy)

                Button("保存标定结果") {
                    Task {
                        await controller.saveCalibration()
                    }
                }
                .disabled(!controller.canSaveCalibration)
                .accessibilityIdentifier("boardkey.cal.save")

                Button("重置采样结果") {
                    controller.resetCalibration()
                }
                .disabled(controller.isUiBusy)

                Button("清除所选手机标定", role: .destructive) {
                    showClearCalConfirm = true
                }
                .disabled(!controller.canEditBoard || controller.selectedCalibrationDevice == nil)
            }
            .buttonStyle(.bordered)

            // Always available outside device-empty checks: empty device list can still end calibration.
            Button("结束标定并恢复钥匙") {
                Task {
                    await controller.endCalibration()
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(controller.isUiBusy)
            .accessibilityIdentifier("boardkey.cal.end")

            if let notice = controller.calNotice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - 3. Cloud credentials, renewal & flow

struct BoardKeyCloudView: View {
    let controller: BoardKeyController

    @State private var confirmation: BoardKeyController.CloudConfirmation?
    @State private var showProvisionConfirm = false
    @State private var showClearConfirm = false
    @State private var showAckQuotaConfirm = false
    @State private var showDismissPendingConfirm = false

    var body: some View {
        List {
            Section("车辆配置") {
                BoardSummaryRow(title: "车载板上的车辆", value: controller.vehicleTargetSummary)
                BoardSummaryRow(title: "App 当前车辆", value: controller.sessionContext.maskedSummary)
                if let status = controller.status {
                    if let last = status.lastCommit {
                        BoardSummaryRow(title: "最近配置", value: last.result == .cleared ? "已清除" : "已写入 · 第 \(last.rev) 版")
                    }
                }
                Text("切换 App 中的车辆不会自动修改车载板。请核对两边的车辆，确认写入完成后再使用自动钥匙。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 10) {
                    Button("写入当前车辆配置") {
                        confirmation = controller.cloudConfirmation
                        showProvisionConfirm = confirmation != nil
                    }
                    .disabled(!controller.canProvisionCloud || controller.isUiBusy)
                    .accessibilityIdentifier("boardkey.cloud.provision")

                    Button("核对当前车辆") {
                        Task {
                            await controller.verifyCurrentTargetReadOnly()
                        }
                    }
                    .disabled(!controller.connected || controller.isUiBusy)

                    if controller.record?.pendingCloudOp != nil {
                        Button("核对上次写入结果") {
                            Task {
                                await controller.reconcilePendingCloud()
                            }
                        }
                        .disabled(!controller.connected || controller.isUiBusy)
                        Button("已人工核实，清除本机待核对记录", role: .destructive) {
                            showDismissPendingConfirm = true
                        }
                        .disabled(controller.isUiBusy)
                        Text("仅在人工核实设备状态后清除本机元数据，不会向板端发送命令。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .buttonStyle(.bordered)

                if let reason = controller.provisionBlockReason {
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("清除配置") {
                Button("清除车载板凭据", role: .destructive) {
                    confirmation = controller.cloudConfirmation
                    showClearConfirm = confirmation != nil
                }
                .buttonStyle(.bordered)
                .disabled(!controller.canClearCloud)
                .accessibilityIdentifier("boardkey.cloud.clear")
                Text("仅清除车载板上的云端凭据，不会解绑手机。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("云端授权") {
                Text(controller.status?.tokenSummary ?? "连接后显示授权有效期")
                    .font(.callout)
                Button("立即续期") {
                    Task {
                        await controller.renewNow()
                    }
                }
                .buttonStyle(.bordered)
                .disabled(!controller.connected || controller.isUiBusy || controller.status?.isModernBoard != true)
                Text("续期会使用车载板的 4G 流量，两类授权结果会分别显示。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            flowSection

            if let error = controller.errorMessage {
                Section("当前提示") {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
            if let notice = controller.notice {
                Section("反馈") {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("云服务与流量")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("写入当前车辆配置？", isPresented: $showProvisionConfirm, titleVisibility: .visible) {
            Button("确认写入") {
                Task {
                    if let confirmation { await controller.provisionCloud(confirmed: confirmation) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将把\(confirmation?.targetSummary ?? "当前车辆")的配置写入车载板。当前板端车辆尾号：\(confirmation?.hint ?? "无")。写入期间自动控制暂停，结果不明时请先核对。")
        }
        .confirmationDialog("清除车载板上的车辆凭据？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("确认清除", role: .destructive) {
                Task {
                    if let confirmation { await controller.clearCloud(confirmed: confirmation) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清除后将停用自动解闭锁，已绑定手机会保留。")
        }
        .confirmationDialog("解除流量限制？", isPresented: $showAckQuotaConfirm, titleVisibility: .visible) {
            Button("确认解除") {
                Task {
                    await controller.acknowledgeQuota()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("解除后重新累计本轮用量，保留近 30 天记录。不补发旧指令。调高上限不会自动解除停用。")
        }
        .confirmationDialog("清除本机待核对记录？", isPresented: $showDismissPendingConfirm, titleVisibility: .visible) {
            Button("确认清除本机记录", role: .destructive) {
                Task {
                    await controller.dismissCloudPendingRecord()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅清除本机保存的未完成写入元数据，不会向车载板发送任何命令，也不会改变板端配置或凭据。请确认已人工核对设备实际状态。")
        }
    }

    @ViewBuilder
    private var flowSection: some View {
        Section("4G 流量估算") {
            if let flow = controller.status?.flow {
                BoardSummaryRow(title: "近 30 天估算", value: BoardFlowStatus.megabytes(flow.windowBytes))
                BoardSummaryRow(
                    title: "本轮用量",
                    value: flow.sinceAckBytes.map { BoardFlowStatus.megabytes($0) } ?? "暂时无法获取"
                )
                BoardSummaryRow(title: "剩余额度", value: "\(BoardFlowStatus.megabytes(flow.remainingBytes)) / \(BoardFlowStatus.megabytes(flow.hardBytes))")
                BoardSummaryRow(
                    title: "用量提醒",
                    value: "\(flow.softExceeded ? "已达到" : "未达到") \(BoardFlowStatus.megabytes(flow.softBytes))"
                )
                BoardSummaryRow(title: "使用状态", value: flow.stateText)
                ProgressView(value: flow.fractionUsed)
                    .accessibilityLabel("本轮流量使用比例")
                Text("流量仅为估算，实际用量以运营商账单为准。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button("解除流量限制", role: .destructive) {
                    showAckQuotaConfirm = true
                }
                .buttonStyle(.bordered)
                .disabled(!controller.canEditBoard || !flow.tripped)
            } else {
                Text("连接板子后显示近 30 天估算、本轮累计与剩余额度。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - 4. Diagnostics & field verification

struct BoardKeyDiagnosticsView: View {
    let controller: BoardKeyController

    @State private var logCategory: BoardLogCategory = .all
    @State private var logReverseOrder = true

    var body: some View {
        List {
            fieldVerifySection
            curveLinkSection
            selfCheckSection
            logsSection
        }
        .navigationTitle("诊断与现场验证")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var fieldVerifySection: some View {
        Section("现场三步验证") {
            Picker("验证目标手机", selection: Binding(
                get: { controller.fieldTargetDeviceId ?? "" },
                set: { value in
                    controller.setFieldTargetDevice(value.isEmpty ? nil : value)
                }
            )) {
                Text("请选择验证手机").tag("")
                ForEach(controller.devices) { device in
                    Text("\(device.label) · 尾号 \(String(device.id.suffix(4)))").tag(device.id)
                }
            }

            stepRow(1, satisfied: controller.fieldVerify?.step1Done == true)
            stepRow(2, satisfied: controller.fieldVerify?.step2Done == true)
            stepRow(3, satisfied: controller.fieldVerify?.step3Done == true)

            Text(controller.fieldVerify?.progressText ?? "尚未开始本轮验证。")
                .font(.footnote)
            Text(BoardFieldVerification.evidenceNotice)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let notice = controller.fieldVerifyNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 10) {
                Button("开始新一轮验证") {
                    Task {
                        await controller.startFieldVerification()
                    }
                }
                .disabled(!controller.connected || controller.isUiBusy || controller.status?.isModernBoard != true)
                .accessibilityIdentifier("boardkey.verify.start")

                Button("刷新验证进度") {
                    Task {
                        await controller.refreshFieldVerification()
                    }
                }
                .disabled(!controller.connected || controller.isUiBusy || controller.fieldVerify == nil)

                Button("结束本轮验证") {
                    controller.cancelFieldVerification()
                }
                .disabled(controller.fieldVerify == nil)
            }
            .buttonStyle(.bordered)

            if controller.status?.isModernBoard == false {
                Text("旧固件无法区分验证轮次，仅可查看最近 50 条日志。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func stepRow(_ index: Int, satisfied: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: satisfied ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(satisfied ? Color.green : Color.secondary)
                .padding(.top, 2)
                .accessibilityHidden(true)
            Text(BoardFieldVerification.stepTitles[index - 1])
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var curveLinkSection: some View {
        Section("实时信号") {
            NavigationLink {
                BoardKeyRssiCurveView(controller: controller)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text("查看蓝牙信号曲线").font(.body.weight(.medium))
                    Text("约每秒更新一次，离开页面后停止。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var selfCheckSection: some View {
        Section("设备自检") {
            Button(controller.selfCheckRunning ? "自检中…" : "开始自检") {
                Task {
                    await controller.runSelfCheck()
                }
            }
            .buttonStyle(.bordered)
            .disabled(!controller.connected || controller.isUiBusy)
            .accessibilityIdentifier("boardkey.selfcheck")

            if let report = controller.selfCheckReport {
                Text(report.summaryText)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(report.allPassed ? Color.green : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(controller.selfCheckItems) { item in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: iconName(for: item.level))
                        .foregroundStyle(iconColor(for: item.level))
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title).font(.subheadline)
                        Text(item.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Text("仅检查连接、配置和网络，约需 10–30 秒。不会发车控指令、改设置或续期。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func iconName(for level: BoardSelfCheckLevel) -> String {
        switch level {
        case .pass: return "checkmark.circle.fill"
        case .warn: return "exclamationmark.triangle.fill"
        case .fail: return "xmark.circle.fill"
        }
    }

    private func iconColor(for level: BoardSelfCheckLevel) -> Color {
        switch level {
        case .pass: return .green
        case .warn: return .orange
        case .fail: return .red
        }
    }

    private var logsSection: some View {
        Section("板端日志") {
            if let boot = controller.bootSummaryText {
                Text(boot).font(.caption).foregroundStyle(.secondary)
            }
            Text(controller.logPager.summaryText)
                .font(.footnote)
                .foregroundStyle(controller.logPager.gap ? Color.orange : Color.secondary)
            if let error = controller.logPager.lastError {
                Text("读取失败：\(error) 已保留之前的记录。")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Picker("筛选", selection: $logCategory) {
                ForEach(BoardLogCategory.allCases, id: \.self) { category in
                    Text(category.title).tag(category)
                }
            }
            Toggle("最新在前", isOn: $logReverseOrder)

            VStack(alignment: .leading, spacing: 10) {
                Button("刷新记录") {
                    Task {
                        await controller.loadLogs()
                    }
                }
                .disabled(!controller.connected || controller.isUiBusy)

                Button("查看更早记录") {
                    Task {
                        await controller.loadOlderLogs()
                    }
                }
                .disabled(!controller.connected || controller.isUiBusy || !controller.logPager.hasMore || controller.logPager.isLegacy)
            }
            .buttonStyle(.bordered)

            ShareLink(item: controller.diagnosticExportJSON) {
                Label("导出诊断记录", systemImage: "square.and.arrow.up")
            }
            Text("导出的诊断记录已脱敏，不包含账号、车辆识别码和登录凭据。")
                .font(.caption)
                .foregroundStyle(.secondary)

            if filteredLogs.isEmpty {
                Text(controller.logs.isEmpty ? "暂无记录。" : "没有符合条件的记录。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(filteredLogs) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.displayLine(anchor: controller.timeTracker.anchor, nowMs: controller.nowMs, pageBootId: controller.logPager.bootId))
                            .font(.caption.monospaced())
                            .fixedSize(horizontal: false, vertical: true)
                        if let rawDeviceId = item.deviceId,
                           let matched = controller.devices.first(where: { $0.id == rawDeviceId }) {
                            Text("相关手机：\(matched.label)（仅本机可见）")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var filteredLogs: [BoardLogItem] {
        var items = controller.logPager.items.filter { logCategory == .all || $0.displayCategory == logCategory }
        if logReverseOrder {
            items.reverse()
        }
        return items
    }
}

// MARK: - RSSI curve leaf page (starts on user action, always stops on leaving)

struct BoardKeyRssiCurveView: View {
    let controller: BoardKeyController

    var body: some View {
        List {
            Section("信号采集") {
                TimelineView(.periodic(from: Date(), by: 1)) { _ in
                    let status = BoardRssiCurveEvaluator.evaluate(
                        state: controller.rssiCurveState,
                        lastSampleAtPhoneMs: controller.lastRssiSampleAtPhoneMs,
                        nowMs: controller.nowMs,
                        samples: controller.rssiSamples
                    )
                    VStack(alignment: .leading, spacing: 6) {
                        Text(status.label)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(status.isHealthy ? Color.green : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if status.isSimulated {
                            Text("包含模拟信号，不能用于判断实际距离。")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }

                if !controller.rssiSamples.isEmpty {
                    rssiChart
                    let latest = controller.rssiSamples.last
                    BoardSummaryRow(
                        title: "最近信号中位数",
                        value: latest.map { "\($0.med) dBm · 状态 \($0.state ?? "--")" } ?? "--"
                    )
                    if let latest,
                       let thresholds = latest.enter != nil && latest.exit != nil
                        ? BoardThresholds(enterRssi: latest.enter!, exitRssi: latest.exit!)
                        : controller.status?.effectiveThresholds {
                        BoardSummaryRow(title: "当前生效阈值", value: "进入 \(thresholds.enterRssi) / 离开 \(thresholds.exitRssi) dBm")
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    Button("开始采集") {
                        Task {
                            await controller.startRssiCurve()
                        }
                    }
                    .disabled(!controller.connected || controller.isUiBusy || controller.rssiCurveState == .live || controller.rssiCurveState == .waiting)
                    .accessibilityIdentifier("boardkey.curve.start")

                    Button("停止采集") {
                        Task {
                            await controller.stopRssiCurve()
                        }
                    }
                    .disabled(controller.rssiCurveState != .live && controller.rssiCurveState != .waiting)
                    .accessibilityIdentifier("boardkey.curve.stop")
                }
                .buttonStyle(.bordered)

                if let notice = controller.curveNotice {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }
                Text("退出页面或断开管理连接后停止采集。距离标定使用独立采样。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("蓝牙信号曲线")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            Task {
                await controller.stopRssiCurve()
            }
        }
    }

    private var rssiChart: some View {
        let samples = Array(controller.rssiSamples.suffix(120))
        let last = samples.last
        let enter = last?.enter ?? controller.status?.effectiveThresholds?.enterRssi
        let exit = last?.exit ?? controller.status?.effectiveThresholds?.exitRssi
        let values = samples.map(\.med) + [enter].compactMap { $0 } + [exit].compactMap { $0 }
        let low = Double(values.min() ?? -100) - 5
        let high = Double(values.max() ?? -40) + 5
        return Chart {
            ForEach(samples.indices, id: \.self) { index in
                LineMark(
                    x: .value("样本点", index),
                    y: .value("RSSI", samples[index].med)
                )
                .foregroundStyle(.blue)
                .interpolationMethod(.catmullRom)
            }
            if let enter {
                RuleMark(y: .value("进入阈值", enter))
                    .foregroundStyle(.green)
            }
            if let exit {
                RuleMark(y: .value("离开阈值", exit))
                    .foregroundStyle(.orange)
            }
        }
        .chartYScale(domain: low ... max(low + 10, high))
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4))
        }
        .frame(height: 180)
        .accessibilityLabel("最近的蓝牙信号强度变化")
    }
}

// MARK: - 5. Upgrade & maintenance

struct BoardKeyUpgradeView: View {
    let controller: BoardKeyController

    @State private var showFirmwareConfirm = false
    @State private var showFirmwarePicker = false
    @State private var showResetConfirm = false
    @State private var firmwareFileError: String?

    var body: some View {
        List {
            Section("选择固件") {
                if let image = controller.firmwareImage {
                    Text("版本 \(image.version) · \(BoardFlowStatus.megabytes(image.data.count)) · \(image.buildId.prefix(12))…")
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("请选择适用于 GWM-Key C3 的 .bin 固件，大小不超过 1.5 MiB。导入后会自动校验。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("选择固件文件") {
                    showFirmwarePicker = true
                }
                .buttonStyle(.bordered)
                .disabled(!controller.connected || controller.isUiBusy)
                if let error = firmwareFileError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }

            Section("升级进度") {
                BoardSummaryRow(title: "当前阶段", value: controller.otaProgress.statusText)
                if let value = controller.otaProgress.progressValue {
                    ProgressView(value: value)
                }
                if let status = controller.status {
                    BoardSummaryRow(
                        title: "当前固件",
                        value: "\(status.firmwareVersion) · \(status.runningBuildId.map { String($0.prefix(12)) + "…" } ?? "构建未知")"
                    )
                }

                VStack(alignment: .leading, spacing: 10) {
                    Button("开始固件更新") {
                        showFirmwareConfirm = true
                    }
                    .disabled(!controller.canUpgradeNow)
                    .accessibilityIdentifier("boardkey.ota.start")

                    Button("取消上传") {
                        controller.cancelFirmwareUpload()
                    }
                    .disabled(!controller.otaProgress.canCancelTransfer)

                    Button("核对升级结果") {
                        Task {
                            await controller.verifyPendingOta()
                        }
                    }
                    .disabled(!controller.connected || controller.isUiBusy)

                    if controller.record?.pendingOta != nil {
                        Button("已人工核实，清除本机记录") {
                            Task {
                                await controller.dismissOtaPendingRecord()
                            }
                        }
                        .disabled(controller.isUiBusy)
                    }
                }
                .buttonStyle(.bordered)

                if let notice = controller.otaNotice {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("上传完成后会重启并自动核对实际版本。如果断开连接，请先重新连接并核对，不要重复上传。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let error = controller.errorMessage {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }

            Section("设备维护") {
                if controller.status?.isModernBoard == false {
                    Text(BoardKeyCopy.migrationGuide)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("恢复出厂设置", role: .destructive) {
                    showResetConfirm = true
                }
                .buttonStyle(.bordered)
                .disabled(!controller.canFactoryReset)
                .accessibilityIdentifier("boardkey.factoryreset")
                if controller.resetPendingVerification || controller.record?.pendingFactoryReset == true {
                    Text("重置结果待确认。请重新连接，确认重置成功后才会删除本机绑定。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
        .navigationTitle("升级与维护")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showFirmwarePicker, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            handleFirmwarePick(result)
        }
        .confirmationDialog("开始固件更新？", isPresented: $showFirmwareConfirm, titleVisibility: .visible) {
            Button("开始更新") {
                Task {
                    await controller.startFirmwareUpdate()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("升级期间暂停自动控制。请保持 App 在前台并靠近车载板，蓝牙传输不消耗 4G 流量。")
        }
        .confirmationDialog("恢复出厂设置？", isPresented: $showResetConfirm, titleVisibility: .visible) {
            Button("恢复出厂", role: .destructive) {
                Task {
                    await controller.factoryReset()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清除所有已绑定手机、车辆凭据、配置和日志并重启。之后需要重新配对和绑定。")
        }
    }

    private func handleFirmwarePick(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            Task {
                let accessed = url.startAccessingSecurityScopedResource()
                defer {
                    if accessed {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                let error = await controller.loadFirmwareFile(from: url)
                firmwareFileError = error
            }
        case .failure:
            firmwareFileError = "选择固件文件失败或已取消。"
        }
    }
}
