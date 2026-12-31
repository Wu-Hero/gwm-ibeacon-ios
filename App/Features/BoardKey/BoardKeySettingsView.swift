import GWMCore
import GWMKit
import SwiftUI
import UIKit

enum BoardKeyCopy {
    static let firstPairSteps = "已在系统蓝牙配对的手机可直接连接。首次配对时短按车载板 BOOT，在 120 秒内到系统蓝牙配对 GWM-Key C3，再回来连接。"
    static let rePair = "请连接原板核对。仅在系统配对失效时，短按 BOOT 重新配对。核对前保留本机记录，不要重复上传或重置。"
    static let resetPending = "出厂重置待核对：请连接原板核对；如果系统配对已失效，请短按 BOOT 重新配对。不会自动再次重置。"
    static let handover = "添加期间暂停自动动作，原手机会让出连接。请在 120 秒内用新手机到系统蓝牙配对 GWM-Key C3，再用原手机回连核对。新手机默认关闭自动解闭锁。请核对实际车门状态。"
    static let bondedHandover = "添加期间暂停自动动作，原手机会让出连接。请在 120 秒内用新手机到系统蓝牙配对 GWM-Key C3。保存后约 5 秒新手机让位，从实际断开起原手机优先回连 30 秒。新手机默认关闭自动解闭锁。请核对实际车门状态。"
    static let eraseScope = "清除板端车辆凭据和暂存、旧版管理数据、手机名单和蓝牙配对、流量账本和停用记录、历史升级记录、旧设置、日志及备份。保留板子身份、固件和启动信息，不清除 App 账号，不重置运营商账单。自动解闭锁默认关闭，两个距离恢复标准。"
    static let migrationGuide = "首次换代会一次性清空板端业务数据。必须先隔离真实车控，升级、回滚和重新核验期间保持隔离。"
    static let distanceRule = "闭锁距离可与解锁距离相同，但不能更近。调远时先调闭锁，调近时先调解锁。"

    static func dateText(_ milliseconds: Int64) -> String {
        Date(timeIntervalSince1970: Double(milliseconds) / 1_000).formatted(date: .abbreviated, time: .standard)
    }
}

struct BoardSummaryRow: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(.body)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The navigation destination owns this state across pushes and cancelled back swipes.
/// Releasing the destination (including a pop-to-root from a child) ends only the App session.
private final class BoardKeyLifetime {
    let controller: BoardKeyController

    init(_ controller: BoardKeyController) {
        self.controller = controller
    }

    deinit {
        Task { @MainActor [controller] in controller.rootNavigationEvent(leftRoot: true) }
    }
}

/// SwiftUI may retain destination state during a transition. Do not release on a child
/// push or on a cancelled swipe; the lifetime above also covers removal from a deeper page.
private struct BoardKeyExitProbe: UIViewControllerRepresentable {
    let controller: BoardKeyController

    func makeUIViewController(context: Context) -> Probe {
        let probe = Probe()
        probe.view.backgroundColor = .clear
        return probe
    }

    func updateUIViewController(_ probe: Probe, context: Context) {
        probe.controller = controller
    }

    final class Probe: UIViewController {
        weak var controller: BoardKeyController?
        private var leaving = false

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            leaving = false
            var ancestor = parent
            while let current = ancestor {
                if current.isMovingFromParent || current.isBeingDismissed {
                    leaving = true
                    break
                }
                ancestor = current.parent
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            if leaving { controller?.rootNavigationEvent(leftRoot: true) }
        }
    }
}

@MainActor
struct BoardKeySettingsView: View {
    @State private var controller: BoardKeyController
    @State private var lifetime: BoardKeyLifetime?
    private let externalIdentity: ProjectionIdentity?

    init(controller: BoardKeyController? = nil, identity: ProjectionIdentity? = nil) {
        self.externalIdentity = identity
        if let controller {
            _controller = State(initialValue: controller)
        } else {
            let layout = try? AppBootstrap.applicationLayout(
                protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable
            )
            _controller = State(initialValue: BoardKeyController(layout: layout, externalIdentity: identity))
        }
    }

    var body: some View {
        let snapshot = controller.offlineSnapshot
        let last = controller.connected ? controller.liveActionSummary : snapshot?.lastAction?.summary
        List {
            Section {
                summary(snapshot)
                automatic(snapshot)
                distanceRow(.unlock, snapshot: snapshot)
                distanceRow(.lock, snapshot: snapshot)
            } footer: {
                Text("开关仅对本机生效，距离供整块板共用。\(BoardKeyCopy.distanceRule)")
            }
            Section {
                if let last {
                    BoardSummaryRow(title: "上次", value: last)
                }
                NavigationLink {
                    BoardKeyManagementView(controller: controller)
                } label: {
                    Label("设备管理", systemImage: "gearshape")
                }
                .accessibilityIdentifier("boardkey.entry.management")
            }
        }
        .navigationTitle("蓝牙钥匙")
        .navigationBarTitleDisplayMode(.inline)
        .background {
            BoardKeyExitProbe(controller: controller).allowsHitTesting(false).accessibilityHidden(true)
        }
        .onAppear {
            if lifetime == nil { lifetime = BoardKeyLifetime(controller) }
            controller.rootAppeared()
        }
        .onChange(of: externalIdentity) { _, newValue in
            controller.updateExternalIdentity(newValue)
        }
    }

    private var saving: Bool {
        controller.activeOperation == .config || controller.activeOperation == .device
    }

    private var showLivePolicy: Bool {
        controller.connected && !controller.policyNeedsVerification
            && !controller.requiresRePairing && controller.record?.pendingCloudOp == nil
    }

    private var unknownValue: String {
        controller.connected || controller.phase == .needsBinding || controller.policyNeedsVerification || controller.requiresRePairing ? "待核对" : "未连接"
    }

    private func summary(_ snapshot: BoardHomeSnapshot?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let warning = controller.flowProtectionWarning {
                Text(warning).foregroundStyle(.red)
            }
            if controller.localAutoStopConfirmed {
                Text("本机自动权限已读回确认关闭；升级/重置核对仍待处理，请勿依赖自动解闭锁。")
                    .foregroundStyle(.orange)
            } else if controller.localAutoStopPendingOrUncertain {
                Text("本机自动权限关闭结果待核对；请确认车门，不会自动重发。")
                    .foregroundStyle(.orange)
            }
            if controller.connected {
                Text("已连接 · \(controller.currentPhoneSummary)")
                Text(controller.status?.cloudStateKnown == true ? controller.vehicleTargetSummary : "车辆待核对")
                    .foregroundStyle(.secondary)
            } else {
                Text(controller.phase.title)
                if let snapshot {
                    Text("仅供查看 · 本机上次确认于 \(BoardKeyCopy.dateText(snapshot.receivedAtMs))")
                        .foregroundStyle(.secondary)
                    if snapshot.awaitingActivation { Text("上次已保存距离，尚未确认生效。") }
                }
            }
            if saving {
                Text("正在保存并核对，请稍候…")
            } else if controller.pairWindowTrackingActive {
                Text(controller.pairPendingReadback
                    ? "添加结果待核对，请到手机管理核对名单及实际车门状态。"
                    : "交接待核对，请到手机管理查看并核对车门。")
            } else if let pairNote = controller.pairWindowNote {
                Text(pairNote)
            } else if controller.unverifiedDeviceID != nil {
                Text("手机权限待核对，请到手机管理重新读取。")
            } else if controller.requiresRePairing {
                Text(controller.nextStepText)
            } else if controller.connected && !controller.hasPolicyProtocol {
                Text("当前固件仅可查看，升级能力请到设备管理 › 固件与重置核对。")
            } else if controller.policyNeedsVerification || controller.distancePendingActivation {
                Text(controller.policyNeedsVerification ? "设置结果待核对，不会自动重发。" : "距离已保存，等待生效。")
                if !controller.policyNeedsVerification, let effective = controller.status?.effectiveConfig {
                    Text("当前生效：解锁\(effective.unlockDistance.title) · 闭锁\(effective.lockDistance.title)")
                }
                Text("请到设备管理 › 连接与车辆重新核对。")
            } else {
                Text(controller.nextStepText)
            }
            if let error = controller.errorMessage, error != controller.phase.title {
                Text(error).foregroundStyle(.red)
            }
        }
        .font(.subheadline)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func automatic(_ snapshot: BoardHomeSnapshot?) -> some View {
        if let phone = controller.currentPhone, controller.unverifiedDeviceID != phone.id,
           showLivePolicy || (phone.autoEnabled && controller.canChangeAutomatic(phone)) {
            Toggle("自动解闭锁", isOn: Binding(
                get: { phone.autoEnabled },
                set: { enabled in Task { [controller] in await controller.setAutomatic(enabled) } }
            ))
            .disabled(!controller.canChangeAutomatic(phone))
            .accessibilityHint("仅控制本机的靠近解锁和离开闭锁")
            .accessibilityIdentifier("boardkey.home.autoEnabled")
        } else {
            LabeledContent("自动解闭锁", value: snapshot.map { $0.autoEnabled ? "开" : "关" } ?? unknownValue)
                .accessibilityIdentifier("boardkey.home.autoReadOnly")
        }
    }

    private func distanceRow(_ direction: BoardKeyController.DistanceDirection, snapshot: BoardHomeSnapshot?) -> some View {
        let saved = showLivePolicy ? controller.confirmedDistances : snapshot?.distances
        let selected = direction == .unlock ? saved?.unlockDistance : saved?.lockDistance
        return VStack(alignment: .leading, spacing: 6) {
            if let selected, snapshot != nil {
                LabeledContent(direction.title, value: selected.title)
            } else if let selected, let saved {
                Text(direction.title)
                HStack(spacing: 6) {
                    ForEach(BoardDistance.allCases, id: \.self) { distance in
                        let allowed = controller.canSelectDistance(distance, for: direction)
                        let invalid = !direction.selecting(distance, in: saved).isValid
                        let chosen = distance == selected
                        Button {
                            Task { [controller] in await controller.selectDistance(distance, for: direction) }
                        } label: {
                            Text(distance.title)
                                .fontWeight(chosen ? .bold : .regular)
                                .frame(maxWidth: .infinity, minHeight: 36)
                                .overlay(alignment: .bottom) {
                                    if chosen { Capsule().frame(height: 3) }
                                }
                        }
                        .buttonStyle(.bordered)
                        .disabled(!allowed)
                        .accessibilityLabel("\(direction.title)，\(distance.title)")
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                        .accessibilityHint(invalid ? BoardKeyCopy.distanceRule : (allowed ? "同时适用于所有手机" : "当前只读"))
                        .accessibilityIdentifier("boardkey.home.distance.\(direction.rawValue).\(distance.rawValue)")
                    }
                }
            } else {
                LabeledContent(direction.title, value: unknownValue)
            }
        }
    }
}

struct BoardKeyManagementView: View {
    let controller: BoardKeyController

    var body: some View {
        List {
            NavigationLink {
                BoardKeyCloudView(controller: controller)
            } label: {
                Label("连接与车辆", systemImage: "car")
            }
            .accessibilityIdentifier("boardkey.entry.cloud")
            NavigationLink {
                BoardKeyPhonesView(controller: controller)
            } label: {
                Label("手机管理", systemImage: "iphone")
            }
            .disabled(!controller.hasPolicyProtocol && !controller.pairWindowTrackingActive)
            .accessibilityIdentifier("boardkey.entry.phones")
            NavigationLink {
                BoardKeyNetworkView(controller: controller)
            } label: {
                Label("网络与流量", systemImage: "antenna.radiowaves.left.and.right")
            }
            .disabled(!controller.hasPolicyProtocol)
            .accessibilityIdentifier("boardkey.entry.network")
            NavigationLink {
                BoardKeyDiagnosticsView(controller: controller)
            } label: {
                Label("诊断", systemImage: "stethoscope")
            }
            .disabled(!controller.hasPolicyProtocol)
            .accessibilityIdentifier("boardkey.entry.diagnostics")
            NavigationLink {
                BoardKeyUpgradeView(controller: controller)
            } label: {
                Label("固件与重置", systemImage: "wrench.and.screwdriver")
            }
            .accessibilityIdentifier("boardkey.entry.upgrade")
        }
        .navigationTitle("设备管理")
        .navigationBarTitleDisplayMode(.inline)
    }
}
