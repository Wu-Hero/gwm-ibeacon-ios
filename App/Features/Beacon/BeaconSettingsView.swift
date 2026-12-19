import GWMCore
import GWMKit
import SwiftUI
import UIKit

enum BeaconText {
    static func authorization(_ status: BeaconAuthorizationStatus) -> String {
        switch status {
        case .undetermined: "未决定"
        case .requesting: "请求中"
        case .whenInUse: "使用期间（后台不会自动拉起）"
        case .always: "始终允许"
        case .denied: "已拒绝"
        case .restricted: "受限"
        case .globallyDenied: "系统定位已关闭"
        }
    }

    static func monitoring(_ state: BeaconMonitoring) -> String {
        switch state {
        case .inactive: "不可用"
        case .disabled: "已关闭"
        case .awaitingPermission: "等待始终允许定位"
        case .registered: "已注册"
        case .failed: "监控未注册"
        }
    }

    static func direction(_ direction: BeaconDirection) -> String {
        direction == .enter ? "进入" : "离开"
    }

    static func outcome(_ raw: String) -> String {
        switch raw {
        case "accepted": "已受理"
        case "rejected": "未获受理"
        case "unknown": "结果未知"
        case "busy": "资源占用，未发送"
        case "cancelled": "未发送"
        case "lockPending": "闭锁待补发"
        case "unlockPending": "解锁待补发"
        case "lockDeferredRead": "核对在途操作"
        case "lockDeferredResolved": "补发闭锁完成"
        case "lockDeferredDropped": "补发动作已放弃"
        case "pendingReplayed": "补发待执行动作"
        case "pendingExpired": "待执行动作已过期"
        case "pendingDropped": "待执行动作已放弃"
        case "confirmRead": "已核对车况"
        case "confirmReadFailed": "车况确认失败"
        case "flap": "边界抖动已忽略"
        case "streamAdopted": "已校准边界基线"
        case "deadline": "超时"
        default: raw
        }
    }
}

struct BeaconSettingsView: View {
    let model: AppModel
    let beacon: BeaconAutomationController
    let identity: ProjectionIdentity
    let canControl: Bool

    @State private var uuidText = ""
    @State private var majorText = ""
    @State private var minorText = ""
    @State private var fieldError: String?
    @State private var confirmEnable = false
    @State private var working = false

    var body: some View {
        List {
            Section {
                Toggle("iBeacon 自动解闭锁", isOn: Binding(
                    get: { beacon.enabled },
                    set: { next in
                        if next {
                            confirmEnable = true
                        } else {
                            Task { await toggle(false) }
                        }
                    }
                ))
                .disabled(working)
                if let fieldError {
                    AccountErrorLabel(message: fieldError)
                }
            } header: {
                Text("自动解闭锁")
            } footer: {
                Text("由系统在信标进入/离开时投递事件并短暂唤醒 App；系统可能延迟或合并。重启手机后需重新打开一次 App 恢复。每次边界只发送一次，不重试。")
            }

            Section("定位权限") {
                LabeledContent("当前状态", value: BeaconText.authorization(beacon.authorization))
                switch beacon.authorization {
                case .denied, .globallyDenied:
                    Button("去系统设置") { beacon.openSystemSettings() }
                case .restricted, .requesting:
                    EmptyView()
                case .always:
                    EmptyView()
                case .undetermined, .whenInUse:
                    Button("请求始终允许定位") { beacon.requestAuthorization() }
                }
            }

            Section {
                TextField("UUID", text: $uuidText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Major", text: $majorText)
                    .keyboardType(.numberPad)
                TextField("Minor", text: $minorText)
                    .keyboardType(.numberPad)
                Button("保存绑定") { Task { await save() } }
                    .disabled(working)
                if let binding = beacon.binding {
                    LabeledContent("已绑定", value: "\(binding.beacon.uuid) · \(binding.beacon.major) · \(binding.beacon.minor)")
                    LabeledContent("车辆", value: VehicleText.value(binding.owner.vin.map { "…" + $0.suffix(6) }))
                }
            } header: {
                Text("信标身份（自行维护）")
            } footer: {
                Text("UUID 须为 32 位十六进制或 8-4-4-4-12 格式，Major 与 Minor 为 0–65535。绑定只对当前账号与车辆生效。")
            }

            Section("状态") {
                LabeledContent("监控状态", value: BeaconText.monitoring(beacon.monitoring))
                if let last = beacon.lastBoundary {
                    LabeledContent(
                        "最近边界",
                        value: "\(BeaconText.direction(last.presence == .inside ? .enter : .exit)) · \(VehicleText.time(last.dateMs))"
                    )
                } else {
                    LabeledContent("最近边界", value: "暂无")
                }
                LabeledContent("最近结果", value: beacon.lastOutcome.map(BeaconText.outcome) ?? "暂无")
                if let pending = beacon.pendingAction {
                    LabeledContent(
                        pending.direction == .exit ? "待执行闭锁" : "待执行解锁",
                        value: VehicleText.time(pending.createdAtMs)
                    )
                }
                if let message = beacon.message {
                    AccountErrorLabel(message: message)
                }
                NavigationLink {
                    DiagnosticsView(model: model, identity: identity)
                } label: {
                    Text("查看日志与诊断")
                }
            }

            Section("说明") {
                Text("在车内开启不会立即解锁，需下一次真实边界。离开边界一律尝试闭锁。低电量模式下事件可能延迟。系统在后台静默执行，不会弹出本机认证；如某次未执行，可用小组件或打开 App 手动操作。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("自动解闭锁")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await beacon.refreshAll()
            if let binding = beacon.binding {
                uuidText = binding.beacon.uuid
                majorText = String(binding.beacon.major)
                minorText = String(binding.beacon.minor)
            }
        }
        .onChange(of: beacon.binding, initial: true) { _, binding in
            guard let binding else { return }
            uuidText = binding.beacon.uuid
            majorText = String(binding.beacon.major)
            minorText = String(binding.beacon.minor)
        }
        .alert("开启自动解闭锁？", isPresented: $confirmEnable) {
            Button("开启") { Task { await toggle(true) } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("iBeacon 广播是明文，存在被伪造靠近触发解锁的风险。后台由系统静默执行，不会要求本机认证；需要定位「始终允许」；重启后需重新打开 App；每次边界只发送一次，不重试。")
        }
    }

    private func toggle(_ on: Bool) async {
        working = true
        defer { working = false }
        fieldError = nil
        if let error = await beacon.setEnabled(on) {
            fieldError = error
        }
    }

    private func save() async {
        working = true
        defer { working = false }
        fieldError = nil
        if let error = await beacon.saveBinding(uuid: uuidText, major: majorText, minor: minorText) {
            fieldError = error
        }
    }
}
