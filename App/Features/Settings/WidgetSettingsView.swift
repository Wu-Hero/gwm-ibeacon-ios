import GWMCore
import GWMDesign
import GWMKit
import SwiftUI
import UIKit

struct WidgetSettingsView: View {
    let model: AppModel
    let screen: VehicleScreen
    let identity: ProjectionIdentity
    @State private var artwork: Data?
    @State private var artworkOwner: ProjectionIdentity?
    @State private var sharing: WidgetSharingStatus?
    @State private var report: ContainerReport?

    var body: some View {
        List {
            if model.identity == identity, screen.session == .ready(identity) {
                Section {
                    TimelineView(.periodic(from: .now, by: 15)) { context in
                        let snapshot = WidgetSnapshot.preview(
                            screen, for: identity, artwork: artworkOwner == identity ? artwork : nil, at: context.date
                        )
                        preview(snapshot)
                    }
                    .frame(height: 170)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(LinearGradient(
                        colors: [Color(.systemBackground), Color(.secondarySystemBackground)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ))
                    .allowsHitTesting(false)
                    .privacySensitive()
                } header: {
                    Text("中号 · 本机预览")
                } footer: {
                    Text("预览仅展示当前车辆的本机数据，轻点不会操作车辆。")
                }
                Section {
                    LabeledContent("共享空间", value: sharingTitle)
                    if let group = model.runtime?.sharedGroup {
                        LabeledContent("App Group", value: group)
                            .privacySensitive()
                        LabeledContent("授权来源", value: sourceTitle)
                    }
                    LabeledContent("快捷车控", value: controlStatus)
                    if screen.projection?.identity.matches(identity) == true {
                        LabeledContent("采样时间", value: VehicleText.time(screen.projection?.sampleAtMs))
                            .privacySensitive()
                    }
                    if model.runtime != nil {
                        NavigationLink {
                            ArtworkSettingsView(model: model, identity: identity)
                        } label: {
                            Label("车辆图片与定位图标", systemImage: "photo")
                        }
                    }
                } header: {
                    Text("共享状态")
                } footer: {
                    Text(sharingHelp)
                }
                if let report {
                    Section {
                        if report.candidates.isEmpty {
                            Text("没有候选 App Group")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(attempts(report)) { attempt in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(attempt.id)
                                    .font(.caption.monospaced())
                                    .privacySensitive()
                                Text(attempt.result)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        ForEach(report.notes, id: \.self) { note in
                            Text(note)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("共享空间诊断")
                    } footer: {
                        Text("候选组按“已有数据 → 配置值 → 签名授权 → 描述文件授权 → 推导名”排序，只有系统放行且可写才会被选中。")
                    }
                }
                if !model.isStandalone {
                    Section("添加到主屏幕") {
                        Text("长按主屏幕空白处，轻点“编辑”再选“添加小组件”。搜索“WEY 车况”，选择中号并添加。")
                        Text("卡片会显示车辆位置与采样时间。轻点卡片空白处可打开车辆页。")
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                ContentUnavailableView("当前车辆不可用", systemImage: "car.side")
            }
        }
        .navigationTitle("桌面小组件")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: model.foreground) { await checkSharing() }
        .refreshable { await checkSharing() }
        .task(id: model.imageRevision) {
            let data = await model.artwork(.vehicle, for: identity)
            guard !Task.isCancelled, model.identity == identity else { return }
            artworkOwner = identity
            artwork = data
        }
    }

    private func checkSharing() async {
        report = model.runtime?.containerReport
        guard let runtime = model.runtime else {
            sharing = model.isStandalone ? .standalone : .hostOnly
            return
        }
        let status = await runtime.widgetSharingStatus(protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable)
        guard !Task.isCancelled, model.identity == identity else { return }
        sharing = status
        report = runtime.containerReport
    }

    private var sharingTitle: String {
        switch sharing {
        case nil: "正在检查…"
        case .standalone: "本机独立存储"
        case .noCommonGroup: "独立存储 · 无法确认共同授权"
        case .hostOnly: "主 App 可访问 · 待读取"
        case .connected: "小组件已连通"
        case .protectedData: "设备保护中"
        case .migrationRequired: "数据待迁移"
        case .unavailable: "暂时无法检查"
        }
    }

    private var sourceTitle: String {
        switch model.runtime?.sharedGroupSource {
        case .configured: "配置值"
        case .signature: "签名授权"
        case .profile: "描述文件授权"
        case .mixed: "签名或描述文件授权"
        case .derived: "推导名（单边证据）"
        case nil: "—"
        }
    }

    private var sharingHelp: String {
        switch sharing {
        case .standalone, .noCommonGroup:
            model.runtime == nil
                ? "本机独立存储：车辆服务未配置，无法确认小组件读取。"
                : "本机独立存储：这次安装的签名与描述文件没有授权可用的 App Group。请用同一证书为主 App 和小组件启用同一 App Group 后重新签名。"
        case .hostOnly:
            model.runtime == nil ? "车辆服务未配置，暂时无法确认小组件读取。" :
                "添加小组件后，等待系统安排首次读取。下拉可重新检查，本机预览不会确认连通。"
        case .connected:
            "小组件已读取本次安装的共享数据。系统安排刷新时间，桌面操作需要本机认证。"
        case .protectedData: "解锁设备后下拉重新检查。"
        case .migrationRequired: "请重新打开主 App 完成数据迁移，再查看小组件。"
        case .unavailable: "请稍后下拉重新检查。"
        case nil: "正在检查小组件是否读取过共享数据。"
        }
    }

    private var controlStatus: String {
        if model.isStandalone { return "仅预览" }
        return model.canControl ? "需本机认证" : "车控未配置"
    }

    /// One row per candidate the system was asked about, in the order it was asked.
    private struct AttemptRow: Identifiable {
        let id: String
        let result: String
    }

    private func attempts(_ report: ContainerReport) -> [AttemptRow] {
        report.attempts.map { attempt in
            let result = attempt.writable ? "系统放行，可写"
                : (attempt.container ? "容器存在但不可写" : "系统未放行")
            return AttemptRow(id: attempt.group, result: result)
        }
    }

    @ViewBuilder
    private func preview(_ snapshot: WidgetSnapshot) -> some View {
        if let value = snapshot.projection {
            VehicleWidgetCard(
                rangeKm: value.rangeKm, evRangeKm: value.evRangeKm,
                fuelRangeKm: value.fuelRangeKm,
                batteryPercent: value.batteryPercent, fuelLiters: value.fuelLiters,
                tireNormal: value.tireNormal, windowsClosed: value.windowsClosed, address: value.address,
                sampledAt: value.sampleAtMs.map { Date(timeIntervalSince1970: Double($0) / 1_000) },
                modelName: snapshot.modelName, status: snapshot.state == .stale ? "待刷新" : nil,
                artwork: snapshot.artwork
            ) {
                ForEach(snapshot.controls, id: \.symbol) { control in
                    VehicleActionLabel(symbol: control.symbol, title: control.title, active: control.active, compact: true)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.primary.opacity(0.035), in: .rect(cornerRadius: 12))
                        .accessibilityValue(Text(control.value))
                }
            }
        } else {
            Label("暂无车况，请先刷新车辆数据", systemImage: "car.side")
                .foregroundStyle(.secondary).padding()
        }
    }
}
