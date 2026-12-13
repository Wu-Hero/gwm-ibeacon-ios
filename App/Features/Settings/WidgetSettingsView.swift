import GWMCore
import GWMDesign
import GWMKit
import SwiftUI

struct WidgetSettingsView: View {
    let model: AppModel
    let screen: VehicleScreen
    let identity: ProjectionIdentity
    @State private var artwork: Data?
    @State private var artworkOwner: ProjectionIdentity?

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
                    LabeledContent("共享空间", value: model.isStandalone ? "不可用 · 独立模式" : "App Group 可用")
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
                    if model.isStandalone {
                        Text("当前仅在主 App 内预览。主 App 和小组件需使用同一可用的 App Group，才能共享车况和车辆图片。")
                    } else {
                        Text("小组件按系统安排刷新。车况过期后请打开 App 刷新，桌面操作需要本机认证。")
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
        .task(id: model.imageRevision) {
            let data = await model.artwork(.vehicle, for: identity)
            guard !Task.isCancelled, model.identity == identity else { return }
            artworkOwner = identity
            artwork = data
        }
    }

    private var controlStatus: String {
        if model.isStandalone { return "仅预览" }
        return model.canControl ? "需本机认证" : "车控未配置"
    }

    @ViewBuilder
    private func preview(_ snapshot: WidgetSnapshot) -> some View {
        if let value = snapshot.projection {
            VehicleWidgetCard(
                rangeKm: value.rangeKm, evRangeKm: value.evRangeKm,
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
