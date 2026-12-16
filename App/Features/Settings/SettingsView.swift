import GWMCore
import GWMKit
import SwiftUI

struct SettingsView: View {
    let model: AppModel
    let screen: VehicleScreen
    let identity: ProjectionIdentity
    var beacon: BeaconAutomationController? = nil
    var checkin: CheckinController? = nil

    var body: some View {
        List {
            Section("账号与车辆") {
                NavigationLink {
                    List {
                        LabeledContent("手机号", value: VehicleText.value(screen.phone)).privacySensitive()
                        LabeledContent("车型", value: VehicleText.value(screen.summary?.modelName))
                        LabeledContent("车牌", value: VehicleText.value(screen.summary?.licenseNumber)).privacySensitive()
                        LabeledContent("车辆服务", value: model.canQuery ? "已配置" : "仅本机缓存")
                        LabeledContent("手动车控", value: model.canControl ? "已配置" : "未配置")
                        LabeledContent("存储位置", value: model.isStandalone ? "本机独立存储" : "App Group")
                    }.navigationTitle("账号信息")
                } label: {
                    row("账号信息", VehicleText.value(screen.phone), "person.fill", .teal).privacySensitive()
                }
                Button(action: model.loadVehicles) {
                    row("切换车辆", VehicleText.value(screen.summary?.modelName), "car.fill", .indigo)
                        .foregroundStyle(.primary)
                }
                .disabled(!model.available)
            }
            Section("外观与组件") {
                NavigationLink {
                    WidgetSettingsView(model: model, screen: screen, identity: identity)
                } label: {
                    row("桌面小组件", model.isStandalone ? "独立模式 · 共享需启用 App Group" : widgetStatus,
                        "rectangle.grid.2x2.fill", .purple)
                }
                NavigationLink {
                    ArtworkSettingsView(model: model, identity: identity)
                } label: {
                    row("自定义图片", "车控页背景、组件车辆图片和地图标记", "photo.fill", .blue)
                }.disabled(model.runtime == nil)
            }
            Section("自动解闭锁") {
                if let beacon {
                    NavigationLink {
                        BeaconSettingsView(model: model, beacon: beacon, identity: identity, canControl: model.canControl)
                    } label: {
                        row(
                            "自动解闭锁",
                            beacon.enabled ? "iBeacon 已开启" : "靠近解锁 · 离开闭锁（iBeacon）",
                            "location.north.circle.fill", .green
                        )
                    }
                    .disabled(!model.canControl)
                } else {
                    row("自动解闭锁", "当前环境不可用", "location.north.circle.fill", .gray)
                }
            }
            Section {
                if let checkin {
                    Toggle("每天随机时间自动签到", isOn: Binding(
                        get: { checkin.enabled },
                        set: { next in Task { await checkin.setEnabled(next) } }
                    ))
                    .disabled(checkin.working || !checkin.available)
                    .accessibilityIdentifier("checkin.toggle")
                    LabeledContent("状态", value: checkin.statusText)
                        .accessibilityIdentifier("checkin.status")
                    Button("立即签到") { Task { await checkin.signNow() } }
                        .disabled(checkin.working || !checkin.available)
                        .accessibilityIdentifier("checkin.now")
                    if let message = checkin.message {
                        Text(message).font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("checkin.message")
                    }
                } else {
                    row("自动签到", "当前环境不可用", "checkmark.seal.fill", .gray)
                }
            } header: {
                Text("自动签到")
            } footer: {
                Text("每天 9:00–21:00 之间按日期随机定一个时刻，当日成功后不再重复，失败当日最多尝试 5 次。仅 App 运行期间执行，当日计划时刻之后打开 App 会立即补签。")
            }
            Section("记录与支持") {
                NavigationLink {
                    HistoryView(model: model, identity: identity)
                } label: {
                    row("使用记录", "查看本机与小组件的操作结果", "clock.arrow.circlepath", .orange)
                }.disabled(model.runtime == nil)
                NavigationLink {
                    DiagnosticsView(model: model, identity: identity)
                } label: {
                    row("日志与诊断", "请求统计与脱敏导出", "waveform.path.ecg", .gray)
                }.disabled(model.runtime == nil)
                if !model.canQuery {
                    Text("当前安装包仅能读取本机车况，联网服务未配置。").font(.footnote).foregroundStyle(.secondary)
                }
                if let message = model.refreshError { AccountErrorLabel(message: message) }
            }
            if let message = model.accountError, !model.choosingVehicle {
                AccountErrorLabel(message: message)
            }
            SignOutSection(model: model)
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .listSectionSpacing(8)
        .contentMargins(.bottom, 14, for: .scrollContent)
    }

    private func row(_ title: String, _ subtitle: String, _ symbol: String, _ tint: Color) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.body.weight(.semibold)).foregroundStyle(.white)
                .frame(width: 36, height: 36).background(tint.gradient, in: .rect(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.medium))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
        }.frame(minHeight: 44).accessibilityElement(children: .combine)
    }

    private var widgetStatus: String {
        let time = VehicleText.fetchLabel(screen)
        return screen.projection?.refreshFailed == true ? "刷新失败 · " + time : time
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
