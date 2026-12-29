import Charts
import Foundation
import GWMCore
import GWMKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct BoardFeedback: View {
    let controller: BoardKeyController

    var body: some View {
        if let error = controller.errorMessage {
            Text(error).font(.footnote).foregroundStyle(.red)
        } else if let notice = controller.notice {
            Text(notice).font(.footnote).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Phones and single-slot handover

struct BoardKeyPhonesView: View {
    let controller: BoardKeyController

    @State private var showAddConfirm = false
    @State private var forgetCandidate: BoardBoundDevice?
    @State private var disableCandidate: BoardBoundDevice?
    @State private var renameCandidate: BoardBoundDevice?
    @State private var renameText = ""

    private var canAdd: Bool {
        controller.canEditBoard && controller.pairExpiresAtMs == nil && !controller.devices.isEmpty
            && controller.devices.count < 12
    }

    var body: some View {
        List {
            handoverSection
            Section("已绑定手机") {
                Text("停用后不能连接，重新启用不恢复自动权限。本机开关在首页，其他手机可在此单独授权。")
                    .font(.footnote).foregroundStyle(.secondary)
                if controller.connected {
                    if controller.devices.isEmpty || controller.unverifiedDeviceID != nil
                        || controller.devices.contains(where: { !$0.permissionsKnown }) {
                        Button("重新核对手机名单") { Task { await controller.loadPhones() } }
                            .disabled(controller.isUiBusy || !controller.hasPolicyProtocol)
                    }
                    ForEach(controller.devices) { device in deviceCard(device) }
                } else {
                    Text("连接后核对手机名单和授权。")
                }
                BoardFeedback(controller: controller)
            }
        }
        .navigationTitle("手机管理")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { controller.phonesVisible = true }
        .onDisappear { controller.phonesVisible = false }
        .task {
            if controller.connected && controller.devices.isEmpty && (!controller.pairWindowTrackingActive || controller.pairPendingReadback) {
                await controller.loadPhones()
            }
        }
        .confirmationDialog("添加手机并让出连接？", isPresented: $showAddConfirm, titleVisibility: .visible) {
            Button("暂停自动动作并添加") { Task { await controller.addPhone() } }
                .disabled(!canAdd)
        } message: {
            Text(BoardKeyCopy.handover)
        }
        .confirmationDialog("停用此手机？", isPresented: Binding(
            get: { disableCandidate != nil }, set: { if !$0 { disableCandidate = nil } }
        ), titleVisibility: .visible, presenting: disableCandidate) { device in
            Button("停用", role: .destructive) { Task { await controller.update(device, enabled: false) } }
        } message: { device in
            Text("“\(device.label)”（尾号 \(device.id.suffix(4))）将失去连接和自动权限。停用不会锁车，请检查车门。")
        }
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
            titleVisibility: .visible, presenting: forgetCandidate
        ) { device in
            Button("解绑", role: .destructive) {
                Task {
                    await controller.forget(device)
                }
            }
            Button("取消", role: .cancel) {}
        } message: { device in
            Text("解绑后，“\(device.label)”（尾号 \(device.id.suffix(4))）将不能再连接或触发自动解闭锁。解绑不会锁车，请检查车门。")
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

    private var handoverSection: some View {
        Section("添加手机") {
            if let note = controller.pairWindowNote {
                Text(note).font(.footnote).foregroundStyle(.orange)
            } else {
                Text("无需先断开系统蓝牙。添加期间暂停自动动作，配对不等于授权，也不会替换管理密钥。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let deadline = controller.pairExpiresAtMs {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(deadline > controller.nowMs ? "预计剩余 \(controller.pairCountdownText) · 配对成功即关闭窗口" : "预计窗口已到期，请核对结果。")
                        .font(.callout)
                }
            }
            if controller.connected {
                if controller.pairExpiresAtMs != nil {
                    Button("取消配对窗口") { Task { await controller.closePairWindow() } }
                        .disabled(!controller.canCancelPair)
                    Button("核对配对结果") {
                        Task {
                            await controller.refresh()
                            if controller.connected { await controller.loadPhones() }
                        }
                    }
                    .disabled(controller.isUiBusy)
                } else if controller.pairPendingReadback {
                    Button("核对配对结果") {
                        Task {
                            await controller.refresh()
                            if controller.connected { await controller.loadPhones() }
                        }
                    }
                    .disabled(controller.isUiBusy)
                } else {
                    Button("添加手机") { showAddConfirm = true }
                        .disabled(!canAdd)
                        .accessibilityIdentifier("boardkey.pair.add")
                    if controller.devices.count >= 12 { Text("名单已满，请先解绑不再使用的手机。") }
                }
            } else if controller.pairWindowTrackingActive {
                Text(controller.pairPendingReadback
                    ? "配对窗口已关闭，待回连核对新增手机名单。"
                    : "新手机配对后用本机回连。无法回连时等待窗口超时，不要重复发起添加。")
                    .font(.footnote)
                Button("管理员回连核对") {
                    Task {
                        await controller.connect()
                        if controller.connected && controller.phonesVisible && !controller.pairWindowTrackingActive {
                            await controller.loadPhones()
                        }
                    }
                }
                .disabled(controller.isUiBusy || controller.phase == .needsBinding)
                .accessibilityIdentifier("boardkey.pair.reconnect")
            }
        }
    }

    private func deviceCard(_ device: BoardBoundDevice) -> some View {
        let current = device.id == controller.currentPhone?.id
        let target = "\(device.label) · 尾号 \(device.id.suffix(4))"
        return VStack(alignment: .leading, spacing: 8) {
            Text(target).font(.body.weight(.medium))
            if device.permissionsKnown && controller.unverifiedDeviceID != device.id && !controller.policyNeedsVerification {
                Text("\(device.stateText) · \(device.permissionSummary)")
                    .font(.caption).foregroundStyle(.secondary)
                if !current && device.enabled {
                    Toggle("自动解闭锁", isOn: Binding(
                        get: { device.autoEnabled },
                        set: { enabled in Task { await controller.update(device, autoEnabled: enabled) } }
                    ))
                    .disabled(!controller.canChangeAutomatic(device))
                    .accessibilityLabel("\(target)，自动解闭锁")
                }
                Group {
                    if current && device.connected {
                        Button("主动释放本机连接") { Task { await controller.kick(device) } }
                        Text("释放不会锁车，手机可能自动回连。请核对车门。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button("重命名") {
                        renameText = BoardDeviceLabel.repairedLabel(device.label, fallbackID: device.id)
                        renameCandidate = device
                    }
                    if !controller.canRemoveAccess(device) {
                        Text("停用或解绑本机前，请用另一台可管理的手机连接并核对。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if device.enabled {
                        Button("停用此手机", role: .destructive) { disableCandidate = device }
                    } else {
                        Button("重新启用连接") { Task { await controller.update(device, enabled: true) } }
                            .disabled(controller.status?.targetMatch != .match)
                    }
                    Button("解绑这台手机", role: .destructive) { forgetCandidate = device }
                        .disabled(!controller.canRemoveAccess(device))
                }
                .disabled(!controller.canManage(device))
                .buttonStyle(.bordered)
                .font(.footnote)
            } else {
                Text("权限待核对，请重新读取后再操作。")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Connection, physical confirmation and vehicle credentials

struct BoardKeyCloudView: View {
    let controller: BoardKeyController

    @State private var confirmation: BoardKeyController.CloudConfirmation?
    @State private var bindingConnection: UUID?
    @State private var showProvisionConfirm = false
    @State private var showClearConfirm = false
    @State private var cloudEnd: BoardKeyController.CloudEnd?
    @State private var showCloudEnd = false
    @State private var manualExitPrompt: BoardManualExitPrompt?
    @State private var showManualExit = false
    @State private var showStopLocal = false

    private var needsCheck: Bool {
        controller.policyNeedsVerification || controller.distancePendingActivation || controller.errorMessage != nil
            || controller.status?.hasCompletePolicy != true || controller.status?.storageState != .ok
            || controller.status?.maintenance != .normal
            || (controller.status?.cloudProvisioned == true && controller.status?.targetMatch != .match)
    }

    var body: some View {
        List {
            connectionSection
            if controller.connected && controller.hasPolicyProtocol && !controller.requiresRePairing {
                if controller.canStopLocalAutomatic || controller.canPrepareManualExit ||
                    controller.localAutoStopConfirmed || controller.localAutoStopPendingOrUncertain {
                    Section("本机安全出口") {
                        Text("仅处理本机本次待核对记录或只关闭当前手机自动权限；不改其他手机、车辆目标或绑定，不会重发。关闭不等于车门已锁，请人工确认车门。")
                            .font(.footnote).foregroundStyle(.secondary)
                        if controller.canStopLocalAutomatic {
                            Button("仅关闭本机自动权限", role: .destructive) { showStopLocal = true }
                        }
                        if controller.localAutoStopConfirmed {
                            Text("本机自动权限已读回确认关闭；升级/重置核对仍待处理。")
                                .font(.footnote).foregroundStyle(.orange)
                        } else if controller.localAutoStopPendingOrUncertain {
                            Text("本机自动权限关闭结果待核对；不会自动重发。")
                                .font(.footnote).foregroundStyle(.orange)
                        }
                        if controller.canPrepareManualExit {
                            Button("仅结束本机核对（不写板、不重发）") {
                                Task {
                                    if let prompt = await controller.prepareManualExit() {
                                        manualExitPrompt = prompt
                                        showManualExit = true
                                    }
                                }
                            }
                        }
                    }
                }
                vehicleSection
            }
        }
        .navigationTitle("连接与车辆")
        .navigationBarTitleDisplayMode(.inline)
        .alert("确认是手边这块车载板？", isPresented: Binding(
            get: { bindingConnection != nil }, set: { if !$0 { bindingConnection = nil } }
        ), presenting: bindingConnection) { epoch in
            Button("已核对实物，绑定管理") {
                Task {
                    guard controller.connectionEpoch == epoch else { return }
                    await controller.bindNewBoard()
                }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("请确认刚刚短按 BOOT 的实物与系统配对的设备一致。将写入管理密钥。若换代或重置，只有核验同板初始化结果后才替换本机旧绑定。不能确认请取消。")
        }
        .confirmationDialog("确认写入或更换车辆？", isPresented: $showProvisionConfirm, titleVisibility: .visible, presenting: confirmation) { snapshot in
            Button("确认写入") { Task { await controller.provisionCloud(confirmed: snapshot) } }
                .disabled(!controller.canProvisionCloud)
        } message: { snapshot in
            Text("将写入当前账号下\(snapshot.targetSummary)的凭据。板端原车辆尾号：\(snapshot.hint ?? "未知")。更换车辆或绑定账号会关闭所有手机的自动解闭锁；仅更新同一目标凭据则保留开关。")
        }
        .confirmationDialog("只结束本机核对？", isPresented: $showCloudEnd, titleVisibility: .visible, presenting: cloudEnd) { checked in
            Button("确认结束本机核对", role: .destructive) {
                confirmation = nil
                Task { _ = await controller.checkCloudEnd(confirming: checked); cloudEnd = nil }
            }
            Button("取消", role: .cancel) { cloudEnd = nil }
        } message: { checked in
            Text(checked.summary + "上次结果仍未知。只结束本机核对，不改车载板，不重发。")
        }
        .confirmationDialog("清除板端车辆凭据？", isPresented: $showClearConfirm, titleVisibility: .visible, presenting: confirmation) { snapshot in
            Button("确认清除", role: .destructive) { Task { await controller.clearCloud(confirmed: snapshot) } }
                .disabled(!controller.canClearCloud)
        } message: { _ in
            Text("清除后所有手机的自动解闭锁均关闭，手机配对和管理绑定会保留。")
        }
        .confirmationDialog("仅结束本机核对？", isPresented: $showManualExit, titleVisibility: .visible, presenting: manualExitPrompt) { prompt in
            Button("确认结束本机核对", role: .destructive) {
                let pending = prompt
                manualExitPrompt = nil
                Task { _ = await controller.confirmManualExit(pending) }
            }
            Button("取消", role: .cancel) { manualExitPrompt = nil }
        } message: { prompt in
            Text(prompt.summary)
        }
        .confirmationDialog("仅关闭本机自动权限？", isPresented: $showStopLocal, titleVisibility: .visible) {
            Button("确认关闭本机自动权限", role: .destructive) {
                Task { await controller.stopLocalAutomatic() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只会向当前手机提交一次 autoEnabled=false，并读回确认；不改其他手机、车辆目标或绑定，不会重发。关闭不等于车门已锁，请人工确认车门。")
        }
    }

    private var connectionSection: some View {
        Section("管理连接") {
            Text(controller.phase.title)
            if controller.requiresRePairing {
                Text(controller.resetPendingVerification ? BoardKeyCopy.resetPending : "首次换代待核验，请继续隔离真实车控。")
                    .foregroundStyle(.orange)
                if !controller.resetPendingVerification {
                    Text(BoardKeyCopy.rePair).font(.footnote)
                }
                if controller.canStopLocalAutomatic {
                    Button("仅关闭本机自动权限", role: .destructive) { showStopLocal = true }
                }
                if controller.localAutoStopConfirmed {
                    Text("本机自动权限已读回确认关闭；车门实际状态未核实，请确认车门。")
                        .font(.footnote).foregroundStyle(.orange)
                } else if controller.localAutoStopPendingOrUncertain {
                    Text("本机自动权限关闭结果待核对；不会自动重发。")
                        .font(.footnote).foregroundStyle(.orange)
                }
                if controller.canPrepareManualExit {
                    Button("仅结束本机核对（不写板、不重发）") {
                        Task {
                            if let prompt = await controller.prepareManualExit() {
                                manualExitPrompt = prompt
                                showManualExit = true
                            }
                        }
                    }
                }
            } else if !controller.connected {
                Text(BoardKeyCopy.firstPairSteps).font(.footnote)
            } else if !controller.hasPolicyProtocol {
                Text("当前固件不支持新版设置，请到「固件与重置」查看升级说明。")
            }
            if let readAt = controller.statusReadAtMs, controller.connected {
                Text("状态读取于 \(BoardKeyCopy.dateText(readAt))")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if controller.phase == .needsBinding {
                Button(controller.record == nil ? "绑定管理" : "重新绑定并核验") {
                    bindingConnection = controller.connectionEpoch
                }
                .disabled(controller.isUiBusy)
                .accessibilityIdentifier("boardkey.bind.physical")
            } else if !controller.connected {
                Button("连接车载板") { Task { await controller.connect() } }
                    .disabled(controller.isUiBusy)
                    .accessibilityIdentifier("boardkey.connect")
            } else if controller.bindingSavePending || controller.requiresRePairing || controller.record?.pendingInstallAck != nil {
                Button(controller.resetPendingVerification ? "重新连接并核对重置" : "重新连接并核对绑定") {
                    Task {
                        await controller.disconnect()
                        await controller.connect()
                    }
                }
                .disabled(controller.isUiBusy)
            } else if controller.hasPolicyProtocol && needsCheck && controller.record?.pendingCloudOp == nil {
                Button("重新核对") { Task { await controller.refresh() } }
                    .disabled(controller.isUiBusy)
                    .accessibilityHint("只读取当前设置与车辆状态，不会重发写入")
            }
            BoardFeedback(controller: controller)
        }
    }

    private var vehicleSection: some View {
        Section("车辆配置") {
            BoardSummaryRow(title: "车载板", value: controller.status?.cloudStateKnown == true ? controller.vehicleTargetSummary : "待核对")
            BoardSummaryRow(title: "App 当前车辆", value: controller.sessionContext.maskedSummary)
            Text("尾号仅作提示。切换 App 账号或车辆不会修改车载板，原绑定仍有效。")
                .font(.footnote).foregroundStyle(.secondary)
            if controller.record?.pendingCloudOp != nil {
                Button("核对上次写入结果") { Task { await controller.reconcilePendingCloud() } }
                    .disabled(controller.isUiBusy)
                if controller.record?.pendingCloudOp?.commitSent == true {
                    Button("重新连接并检查能否结束本次核对") {
                        Task {
                            cloudEnd = await controller.checkCloudEnd()
                            showCloudEnd = cloudEnd != nil
                        }
                    }.disabled(controller.isUiBusy || !controller.connected)
                }
                Text("仅读取结果，不会重发或丢弃待核对记录。")
                    .font(.footnote).foregroundStyle(.orange)
            } else {
                Button("写入当前车辆配置") {
                    confirmation = controller.cloudConfirmation
                    showProvisionConfirm = confirmation != nil
                }
                .disabled(!controller.canProvisionCloud)
                .accessibilityIdentifier("boardkey.cloud.provision")
                if let reason = controller.provisionBlockReason {
                    Text(reason).font(.footnote).foregroundStyle(.secondary)
                }
                if let status = controller.status, status.cloudStateKnown, status.cloudProvisioned {
                    BoardSummaryRow(title: "板端授权", value: status.tokenSummary)
                    Text("新版固件在每次蓝牙连接通过验证后分别检查登录授权和车控授权，临近到期时自动续期，无需打开 App。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("清除车辆凭据", role: .destructive) {
                        confirmation = controller.cloudConfirmation
                        showClearConfirm = confirmation != nil
                    }
                    .disabled(!controller.canClearCloud)
                    .accessibilityIdentifier("boardkey.cloud.clear")
                }
            }
        }
    }
}

// MARK: - Network and data usage

struct BoardKeyNetworkView: View {
    @State private var visit = UUID()
    let controller: BoardKeyController
    @State private var showAck = false

    var body: some View {
        List {
            Section("4G 网络") {
                if let mode = controller.networkModeSummary {
                    BoardSummaryRow(title: "联网模式", value: mode)
                }
                BoardSummaryRow(title: "当前状态", value: controller.networkStatusSummary)
                if let readAt = controller.statusReadAtMs {
                    Text("状态读取于 \(BoardKeyCopy.dateText(readAt))")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if controller.connected {
                    if controller.activeOperation == .ackQuota {
                        ProgressView("正在核对板端结果…")
                    }
                    Button("重新核对网络状态") {
                        let current = visit
                        Task { await controller.refreshNetworkPage(current) }
                    }
                    .disabled(controller.isUiBusy || controller.networkReading)
                } else {
                    Text("请先到「连接与车辆」连接车载板。")
                }
                BoardFeedback(controller: controller)
            }
            flowSection
        }
        .navigationTitle("网络与流量")
        .task { await controller.enterNetworkPage(visit) }
        .onDisappear {
            controller.leaveNetworkPage(visit)
            visit = UUID()
        }
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("已核对运营商实际余量？", isPresented: $showAck, titleVisibility: .visible) {
            Button("已核对，解除流量停用") { Task { await controller.acknowledgeQuota() } }
                .disabled(!controller.canEditBoard || controller.status?.flow?.tripped != true)
        } message: {
            Text("请确认账期和剩余额度足够。解除后重新累计本轮用量，保留近 30 天记录，不增加运营商额度，不补发旧指令。")
        }
    }

    private func usage(_ bytes: Int) -> String {
        String(format: "%.1f MiB", Double(bytes) / 1_048_576)
    }

    private var flowSection: some View {
        Section("板端业务流量估算") {
            Text("SIM 套餐为 100 MB／账期。下方仅是车载板估算，不是套餐余额。实际流量以运营商账单为准。")
                .font(.footnote).foregroundStyle(.secondary)
            if controller.networkPageCurrent, !controller.policyNeedsVerification, let flow = controller.status?.flow {
                BoardSummaryRow(title: "近 30 天", value: usage(flow.windowBytes))
                BoardSummaryRow(title: "本轮累计 / 硬停用上限", value: "\(flow.sinceAckBytes.map(usage) ?? "未知") / \(usage(flow.hardBytes))")
                if flow.sinceAckBytes != nil {
                    ProgressView(value: flow.fractionUsed).accessibilityLabel("本轮累计占硬停用上限比例")
                }
                BoardSummaryRow(title: "流量提醒 · \(usage(flow.softBytes))", value: flow.stateText)
                if flow.tripped {
                    Text("流量保护已暂停自动解闭锁，请立即确认车门。核对运营商余量后再解除。")
                        .foregroundStyle(.red)
                    Button("解除流量停用") { showAck = true }
                        .disabled(!controller.canEditBoard)
                        .accessibilityIdentifier("boardkey.quota.ack")
                }
            } else {
                Text("未核对流量与停用状态。")
            }
        }
    }
}

// MARK: - Read-only diagnostics

struct BoardKeyDiagnosticsView: View {
    let controller: BoardKeyController

    @State private var logCategory: BoardLogCategory = .all
    @State private var logReverseOrder = true

    var body: some View {
        List {
            if !controller.autoControlAllowed {
                Section("当前状态") { Text(controller.nextStepText) }
            }
            curveLinkSection
            logsSection
        }
        .navigationTitle("诊断")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if controller.connected && controller.hasPolicyProtocol && controller.logs.isEmpty {
                await controller.loadLogs()
            }
        }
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
    @State private var starting: Task<Void, Never>?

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
                }

                VStack(alignment: .leading, spacing: 10) {
                    Button("开始采集") {
                        guard starting == nil else { return }
                        starting = Task {
                            await controller.startRssiCurve()
                            starting = nil
                        }
                    }
                    .disabled(!controller.connected || !controller.hasPolicyProtocol || controller.isUiBusy || starting != nil || controller.rssiCurveState == .live || controller.rssiCurveState == .waiting)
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
                Text("仅供观察，不修改距离。离开页面或连接中断后停止采集。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("蓝牙信号曲线")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            let pending = starting
            let epoch = controller.connectionEpoch
            Task {
                // A start already sent may still complete after the view disappears.
                await pending?.value
                guard epoch == controller.connectionEpoch else { return }
                await controller.stopRssiCurve()
            }
        }
    }

    private var rssiChart: some View {
        let samples = Array(controller.rssiSamples.suffix(120))
        let values = samples.map(\.med)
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

/// UIKit copy-mode document picker. SwiftUI's `fileImporter` opens the picker in place
/// (`asCopy == false`), where a self-signed install cannot select any file; copy mode works.
private struct FirmwareDocumentPicker: UIViewControllerRepresentable {
    let onFinish: @MainActor (Result<[URL], Error>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onFinish: @MainActor (Result<[URL], Error>) -> Void

        init(onFinish: @escaping @MainActor (Result<[URL], Error>) -> Void) {
            self.onFinish = onFinish
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onFinish(.success(urls))
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onFinish(.failure(CocoaError(.userCancelled)))
        }
    }
}

struct BoardKeyUpgradeView: View {
    let controller: BoardKeyController

    @State private var firmwareConfirmation: FirmwareConfirmation?
    @State private var showFirmwarePicker = false
    @State private var resetConnection: UUID?
    @State private var firmwareFileError: String?
    @State private var manualExitPrompt: BoardManualExitPrompt?
    @State private var showManualExit = false
    @State private var showStopLocal = false

    private struct FirmwareConfirmation {
        let connection: UUID
        let build: String
        let firstInstall: Bool
    }

    private var firstInstall: Bool { controller.status?.caps == 2 }

    private var canChooseImage: Bool {
        controller.canBeginMaintenance && controller.status?.hasUpgradeBaseline == true
            && controller.record?.pendingInstallAck == nil && !controller.pairWindowTrackingActive
    }

    var body: some View {
        List {
            if controller.requiresRePairing && controller.activeOperation != .ota && controller.activeOperation != .reset {
                Section(controller.resetPendingVerification ? "出厂重置待核验" : "首次换代待核验，保持隔离") {
                    Text(controller.resetPendingVerification ? BoardKeyCopy.resetPending : BoardKeyCopy.rePair)
                }
            } else if controller.record?.pendingInstallAck != nil {
                Text("已保存新绑定，安装确认回执待核对。请到「连接与车辆」重新连接。")
            } else if !controller.connected {
                Text("请先到「连接与车辆」连接原设备。核对结果不会重新上传。")
            } else if !controller.hasUpgradeProtocol {
                Text("无法确认此设备支持蓝牙升级。旧固件仅可查看，请核实型号并按原厂指引处理，不要尝试写入或重置。")
            } else if firstInstall {
                Section("首次换代前必读") {
                    Text(BoardKeyCopy.migrationGuide).foregroundStyle(.orange)
                    Text(BoardKeyCopy.eraseScope).font(.footnote)
                    Text(BoardKeyCopy.rePair).font(.footnote)
                }
            }
            if controller.connected && controller.hasUpgradeProtocol && !controller.requiresRePairing {
                firmwareSection
            }
            progressSection
            if controller.hasPolicyProtocol && !controller.requiresRePairing {
                Section("设备重置") {
                    Button("恢复出厂设置", role: .destructive) { resetConnection = controller.connectionEpoch }
                        .disabled(!controller.canFactoryReset)
                        .accessibilityIdentifier("boardkey.factoryreset")
                }
            }
            if controller.canStopLocalAutomatic || controller.canPrepareManualExit ||
                controller.localAutoStopConfirmed || controller.localAutoStopPendingOrUncertain {
                Section("本机安全出口") {
                    Text("仅处理本机本次待核对记录或只关闭当前手机自动权限；不会写入车辆配置、改绑或自动重发。关闭不等于车门已锁，请人工确认车门。")
                        .font(.footnote).foregroundStyle(.secondary)
                    if controller.canStopLocalAutomatic {
                        Button("仅关闭本机自动权限", role: .destructive) { showStopLocal = true }
                    }
                    if controller.localAutoStopConfirmed {
                        Text("本机自动权限已读回确认关闭（升级/重置核对仍待处理）。")
                            .font(.footnote).foregroundStyle(.orange)
                    } else if controller.localAutoStopPendingOrUncertain {
                        Text("本机自动权限关闭结果待核对；不会自动重发。")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    if controller.canPrepareManualExit {
                        Button("仅结束本机核对（不写板、不重发）") {
                            Task {
                                if let prompt = await controller.prepareManualExit() {
                                    manualExitPrompt = prompt
                                    showManualExit = true
                                }
                            }
                        }
                    }
                }
            }
            BoardFeedback(controller: controller)
        }
        .navigationTitle("固件与重置")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showFirmwarePicker) {
            FirmwareDocumentPicker { handleFirmwarePick($0) }
        }
        .alert(firstInstall ? "确认已隔离并允许首次清空？" : "开始蓝牙升级？", isPresented: Binding(
            get: { firmwareConfirmation != nil }, set: { if !$0 { firmwareConfirmation = nil } }
        ), presenting: firmwareConfirmation) { snapshot in
            Button(snapshot.firstInstall ? "已隔离，同意清空并升级" : "开始更新", role: snapshot.firstInstall ? .destructive : nil) {
                Task {
                    guard snapshot.connection == controller.connectionEpoch,
                          snapshot.build == controller.firmwareImage?.buildId,
                          snapshot.firstInstall == firstInstall, controller.canUpgradeNow else { return }
                    await controller.startFirmwareUpdate(confirmedFirstInstall: snapshot.firstInstall)
                }
            }
            Button("取消", role: .cancel) {}
        } message: { snapshot in
            if snapshot.firstInstall {
                Text("\(BoardKeyCopy.migrationGuide)\n\(BoardKeyCopy.eraseScope)\n\(BoardKeyCopy.rePair)")
            } else {
                Text("普通升级保留设置和配对。升级期间暂停自动控制，请保持 App 在前台并靠近车载板。")
            }
        }
        .alert("恢复出厂设置并重启？", isPresented: Binding(
            get: { resetConnection != nil }, set: { if !$0 { resetConnection = nil } }
        ), presenting: resetConnection) { epoch in
            Button("确认清空并恢复出厂", role: .destructive) {
                Task {
                    guard epoch == controller.connectionEpoch else { return }
                    await controller.factoryReset()
                }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("\(BoardKeyCopy.eraseScope)同时删除临时安装核验信息。\n\(BoardKeyCopy.rePair)")
        }
        .confirmationDialog("仅结束本机核对？", isPresented: $showManualExit, titleVisibility: .visible, presenting: manualExitPrompt) { prompt in
            Button("确认结束本机核对", role: .destructive) {
                let pending = prompt
                manualExitPrompt = nil
                Task { _ = await controller.confirmManualExit(pending) }
            }
            Button("取消", role: .cancel) { manualExitPrompt = nil }
        } message: { prompt in
            Text(prompt.summary)
        }
        .confirmationDialog("仅关闭本机自动权限？", isPresented: $showStopLocal, titleVisibility: .visible) {
            Button("确认关闭本机自动权限", role: .destructive) {
                Task { await controller.stopLocalAutomatic() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只会向当前手机提交一次 autoEnabled=false，并读回确认；不改其他手机、车辆目标或绑定，不会重发。关闭不等于车门已锁，请人工确认车门。")
        }
    }

    private var firmwareSection: some View {
        Section("选择固件") {
            if let image = controller.firmwareImage {
                Text("版本 \(image.version) · \(BoardFlowStatus.megabytes(image.data.count)) · \(image.buildId.prefix(12))…")
                    .font(.footnote)
            } else {
                Text("请选择适用于 GWM-Key C3 的 .bin 固件，大小不超过 1.5 MiB。导入后会自动校验。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button("选择固件文件") { showFirmwarePicker = true }
                .buttonStyle(.bordered)
                .disabled(!canChooseImage)
            if let error = firmwareFileError {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
    }

    private var progressSection: some View {
        Section("升级进度") {
            if let status = controller.status {
                BoardSummaryRow(
                    title: "当前固件",
                    value: "\(status.firmwareVersion) · \(status.runningBuildId.map { String($0.prefix(12)) + "…" } ?? "构建未知")"
                )
            }
            if controller.otaProgress.phase != .idle {
                BoardSummaryRow(title: "当前阶段", value: controller.otaProgress.statusText)
            }
            if let value = controller.otaProgress.progressValue {
                ProgressView(value: value)
            }
            if controller.otaProgress.canCancelTransfer {
                Button("取消上传") { controller.cancelFirmwareUpload() }
            } else if let pending = controller.record?.pendingOta {
                if pending.firstInstall != true {
                    Button("核对升级结果") { Task { await controller.verifyPendingOta() } }
                        .disabled(!controller.connected || controller.isUiBusy)
                }
            } else if controller.hasUpgradeProtocol && !controller.requiresRePairing {
                Button(firstInstall ? "确认首次换代" : "开始固件更新") {
                    guard let image = controller.firmwareImage else { return }
                    firmwareConfirmation = FirmwareConfirmation(
                        connection: controller.connectionEpoch, build: image.buildId, firstInstall: firstInstall
                    )
                }
                .disabled(!controller.canUpgradeNow || !canChooseImage)
                .accessibilityIdentifier("boardkey.ota.start")
            }
            if let notice = controller.otaNotice {
                Text(notice).font(.footnote).foregroundStyle(.secondary)
            }
            if controller.record?.pendingOta != nil {
                Text("上传或断链不代表升级成功，核验前不要重复上传。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func handleFirmwarePick(_ result: Result<[URL], Error>) {
        showFirmwarePicker = false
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
