import GWMCore
import GWMKit
import SwiftUI
import UIKit

enum BoardKeyRoute: Hashable {
    case phones, distance, cloud, diagnostics, upgrade, rssiCurve
}

enum BoardKeyCopy {
    static func bootBindingGuide(status: BoardStatus?) -> String {
        guard let status else { return "新固件短按 BOOT 打开配对，长按 3 秒进入标定。旧固件短按可能进入标定，再按一次退出后配对。" }
        return status.isModernBoard
            ? "短按 BOOT 后有 120 秒可配对或重新绑定。上电后 5 分钟内可绑定管理，但不会自动打开配对。"
            : "旧固件按 BOOT 可能同时进入标定，请先再按一次退出，再到系统蓝牙配对。"
    }

    static func bootCalibrationGuide(status: BoardStatus?) -> String {
        guard let status else { return "新固件长按 BOOT 3 秒后松手进入标定，旧固件短按进入。再按一次即可退出。" }
        return status.isModernBoard
            ? "长按 BOOT 3 秒后松手，钥匙会暂时断开。重新连接后，用这台手机标定。180 秒后自动退出，也可再按一次 BOOT 提前结束。"
            : "旧固件按 BOOT 进入标定，再按一次退出。此版本仅可查看。"
    }

    static let singleSlotGuide = "一次只能连接一台手机。添加新手机前，请先在原手机的系统蓝牙中断开，并避免自动回连。仅退出 App 不会断开系统蓝牙。"
    static let firstPairSteps = "首次使用：短按 BOOT → 在系统蓝牙中配对 GWM-Key C3 → 回到此页连接 → 绑定管理。"
    static let migrationGuide = "旧固件仅可查看。请勿先清除车辆配置或恢复出厂。首次升级前，请在不连接真实车辆的环境中核对原配置，备好可恢复的固件。"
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

@MainActor
struct BoardKeySettingsView: View {
    @State private var controller: BoardKeyController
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
        List {
            statusSection
            if controller.status != nil && controller.status?.isModernBoard != true {
                legacyBannerSection
            }
            if let maintenance = controller.status?.maintenance, maintenance != .normal {
                maintenanceBannerSection(maintenance)
            }
            routesSection
        }
        .navigationTitle("蓝牙钥匙（车载板）")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: BoardKeyRoute.self) { route in
            destinationView(for: route)
        }
        .background {
            RootLifecycleProbe {
                controller.rootNavigationEvent(leftRoot: true)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .onAppear {
            controller.rootAppeared()
        }
        .onChange(of: externalIdentity) { _, newValue in
            controller.updateExternalIdentity(newValue)
        }
    }

    @ViewBuilder
    private func destinationView(for route: BoardKeyRoute) -> some View {
        switch route {
        case .phones:
            BoardKeyPhonesView(controller: controller)
        case .distance:
            BoardKeyDistanceView(controller: controller)
        case .cloud:
            BoardKeyCloudView(controller: controller)
        case .diagnostics:
            BoardKeyDiagnosticsView(controller: controller)
        case .upgrade:
            BoardKeyUpgradeView(controller: controller)
        case .rssiCurve:
            BoardKeyRssiCurveView(controller: controller)
        }
    }

    private var statusSection: some View {
        Section("车载板") {
            BoardSummaryRow(title: "连接状态", value: controller.phase.title)
            BoardSummaryRow(title: "当前手机", value: controller.currentPhoneSummary)
            BoardSummaryRow(title: "对应车辆", value: controller.vehicleTargetSummary)
            BoardSummaryRow(title: "自动解闭锁", value: controller.autoControlSummary)
            BoardSummaryRow(title: "下一步", value: controller.nextStepText)

            VStack(alignment: .leading, spacing: 10) {
                Button("连接板子") {
                    Task {
                        await controller.connect()
                    }
                }
                .disabled(controller.isUiBusy || controller.phase == .ready || controller.phase == .needsBinding)
                .accessibilityIdentifier("boardkey.connect")

                Button("断开管理连接") {
                    Task {
                        await controller.disconnect()
                    }
                }
                .disabled(controller.phase == .idle || (controller.isUiBusy && controller.phase != .connecting))
                .accessibilityIdentifier("boardkey.disconnect")
                Button("刷新状态") {
                    Task {
                        await controller.refresh()
                    }
                }
                .disabled(!controller.connected || controller.isUiBusy)
            }
            .buttonStyle(.bordered)

            if controller.phase == .needsBinding {
                VStack(alignment: .leading, spacing: 8) {
                    Button("绑定这块板子") {
                        Task {
                            await controller.bindNewBoard()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.isUiBusy)
                    Text(BoardKeyCopy.bootBindingGuide(status: controller.status))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let snapshot = controller.snapshotBannerText {
                Text(snapshot).font(.footnote).foregroundStyle(.orange)
            }
            if controller.record?.pendingCloudOp != nil {
                VStack(alignment: .leading, spacing: 6) {
                    Button("核对上次写入结果") {
                        Task {
                            await controller.reconcilePendingCloud()
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!controller.connected || controller.isUiBusy)
                    Text("只查询结果，不会重新写入。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let error = controller.errorMessage {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let notice = controller.notice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var legacyBannerSection: some View {
        Section("旧固件使用说明") {
            Text(BoardKeyCopy.migrationGuide)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func maintenanceBannerSection(_ maintenance: BoardMaintenance) -> some View {
        Section("维护状态") {
            Text("设备正在进行\(maintenance.title)，自动控制已暂停。请等待维护结束。")
                .font(.footnote)
                .foregroundStyle(.orange)
        }
    }

    private var routesSection: some View {
        Section("钥匙设置") {
            routeLink(.phones, "手机与配对", "添加手机，管理解锁和闭锁权限", "iphone")
                .accessibilityIdentifier("boardkey.entry.phones")
            routeLink(.distance, "距离与标定", "设置感应距离，为不同手机单独标定", "ruler")
                .accessibilityIdentifier("boardkey.entry.distance")
            routeLink(.cloud, "云服务与流量", "核对车辆、更新授权、查看流量", "cloud")
                .accessibilityIdentifier("boardkey.entry.cloud")
            routeLink(.diagnostics, "诊断与现场验证", "检查连接和信号，查看操作记录", "stethoscope")
                .accessibilityIdentifier("boardkey.entry.diagnostics")
            routeLink(.upgrade, "升级与维护", "更新固件或恢复出厂设置", "wrench.and.screwdriver")
                .accessibilityIdentifier("boardkey.entry.upgrade")
        }
    }

    private func routeLink(_ route: BoardKeyRoute, _ title: String, _ subtitle: String, _ symbol: String) -> some View {
        NavigationLink(value: route) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.body)
                    .foregroundStyle(.orange)
                    .frame(width: 28, alignment: .center)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.body.weight(.medium))
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(minHeight: 44)
        }
    }
}

/// Detects true root removal from navigation stack via ancestor isMovingFromParent (push leaves isMovingFromParent false).
struct RootLifecycleProbe: UIViewControllerRepresentable {
    let onExit: @MainActor () -> Void

    func makeUIViewController(context: Context) -> ProbeViewController {
        ProbeViewController(onExit: onExit)
    }

    func updateUIViewController(_ uiViewController: ProbeViewController, context: Context) {
        uiViewController.onExit = onExit
    }

    final class ProbeViewController: UIViewController {
        var onExit: @MainActor () -> Void
        private let exitOnDeinit: @Sendable () -> Void

        init(onExit: @escaping @MainActor () -> Void) {
            self.onExit = onExit
            self.exitOnDeinit = {
                Task { @MainActor in
                    onExit()
                }
            }
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            var current: UIViewController? = parent
            while let controller = current {
                if controller.isMovingFromParent || controller.isBeingDismissed {
                    onExit()
                    return
                }
                current = controller.parent
            }
        }

        deinit {
            exitOnDeinit()
        }
    }
}
