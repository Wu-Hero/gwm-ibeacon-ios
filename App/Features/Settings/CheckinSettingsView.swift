import SwiftUI

struct CheckinSettingsView: View {
    let checkin: CheckinController

    var body: some View {
        List {
            Section("自动签到") {
                Toggle("每天随机时间自动签到", isOn: Binding(
                    get: { checkin.enabled },
                    set: { next in Task { await checkin.setEnabled(next) } }
                ))
                .disabled(checkin.working || !checkin.available)
                .accessibilityIdentifier("checkin.toggle")
            }

            Section {
                LabeledContent("状态", value: checkin.statusText)
                    .accessibilityIdentifier("checkin.status")
                Button("立即签到") { Task { await checkin.signNow() } }
                    .disabled(checkin.working || !checkin.available)
                    .accessibilityIdentifier("checkin.now")
                if let message = checkin.message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("checkin.message")
                }
            } header: {
                Text("今日签到")
            } footer: {
                Text("每天 9:00–21:00 之间按日期随机定一个时刻，当日成功后不再重复，失败当日最多尝试 5 次。仅 App 运行期间执行，当日计划时刻之后打开 App 会立即补签。如提示签到授权失效，请重新登录后再试。")
            }
        }
        .navigationTitle("自动签到")
        .navigationBarTitleDisplayMode(.inline)
        .listSectionSpacing(8)
        .contentMargins(.bottom, 14, for: .scrollContent)
    }
}
