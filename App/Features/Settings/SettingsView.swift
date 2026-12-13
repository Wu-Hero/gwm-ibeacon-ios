import GWMCore
import GWMKit
import SwiftUI

struct SettingsView: View {
    let model: AppModel
    let screen: VehicleScreen

    var body: some View {
        List {
            Section("账号与车辆") {
                LabeledContent("手机号", value: VehicleText.value(screen.phone)).privacySensitive()
                LabeledContent("车型", value: VehicleText.value(screen.summary?.modelName))
                LabeledContent("车牌", value: VehicleText.value(screen.summary?.licenseNumber)).privacySensitive()
                Button(action: model.loadVehicles) {
                    Label("切换车辆", systemImage: "arrow.left.arrow.right")
                }
                .disabled(!model.available)
            }
            Section {
                LabeledContent("共享车况", value: widgetStatus)
                LabeledContent("采样时间", value: VehicleText.time(screen.projection?.sampleAtMs))
                LabeledContent("地址", value: screen.projection?.address == nil ? "暂无" : "已保存")
            } header: {
                Text("桌面小组件")
            } footer: {
                Text("小组件读取当前车辆的共享数据，实际刷新时间由系统安排。")
            }
            Section("近期操作") {
                if screen.recent.isEmpty {
                    Text("暂无操作记录").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(screen.recent.prefix(6).enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 6) {
                            LabeledContent(item.command.title, value: item.phase.statusText)
                            let source = item.source == .widget ? "小组件" : "主 App"
                            Text("\(source) · \(VehicleText.time(item.createdAtMs))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            Section("诊断摘要") {
                LabeledContent("数据版本", value: String(screen.revision))
                LabeledContent("诊断记录", value: "\(screen.diagnosticCount) 条")
                LabeledContent("控制配置", value: model.canControl ? "已配置" : "未配置")
                if let message = model.refreshError { AccountErrorLabel(message: message) }
            }
            if let message = model.accountError, !model.choosingVehicle {
                AccountErrorLabel(message: message)
            }
            SignOutSection(model: model)
        }
        .navigationTitle("设置")
    }

    private var widgetStatus: String {
        guard let projection = screen.projection, projection.sampleAtMs != nil else { return "尚无数据" }
        return projection.stale ? "已过期" : "已保存"
    }
}

struct SignOutSection: View {
    let model: AppModel
    @State private var confirming = false

    var body: some View {
        Section {
            if model.activity == .signingOut {
                ProgressView("正在退出…")
            } else {
                Button("退出登录", role: .destructive) { confirming = true }
                    .frame(maxWidth: .infinity).disabled(!model.available)
                    .confirmationDialog("退出此账号？", isPresented: $confirming, titleVisibility: .visible) {
                        Button("退出登录", role: .destructive, action: model.signOut)
                        Button("取消", role: .cancel) { confirming = false }
                    } message: {
                        Text("本机和桌面小组件将不再显示此账号的车辆。")
                    }
            }
        }
    }
}
