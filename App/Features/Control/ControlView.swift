import GWMCore
import GWMDesign
import GWMKit
import SwiftUI

struct ControlView: View {
    let model: AppModel
    let screen: VehicleScreen
    let identity: ProjectionIdentity
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VehicleHeading(screen: screen, error: model.refreshError).padding(.horizontal, 6)
                QuickControls(model: model, screen: screen, identity: identity)
                sentinel
                engine
                Text("寻车和发动机启停仅反馈网关结果。网关受理后，请确认车辆的实际状态。")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 6)
            }
            .frame(maxWidth: 740).padding()
        }
        .navigationTitle("车控")
        .navigationBarTitleDisplayMode(.inline)
        .background(Color(uiColor: .systemGroupedBackground))
        .toolbar { RefreshButton(model: model) }
        .alert("确认远程操作？", isPresented: Binding(
            get: { model.confirmation != nil },
            set: { if !$0 { model.cancelConfirmation() } }
        ), presenting: model.confirmation) { request in
            Button(request.command.title, role: .destructive) { model.confirm(request) }
            Button("取消", role: .cancel) { model.cancelConfirmation() }
        } message: { request in
            let car = VehicleText.value(screen.summary?.licenseNumber)
            if request.command == .startEngine {
                Text("即将为 \(car) 启动发动机。请确认车辆已安全停放，周围通风良好。")
            } else {
                Text("即将对 \(car) 执行发动机熄火。请确认车辆已安全停稳。")
            }
        }
    }

    private var sentinel: some View {
        let projection = screen.projection
        let request = ControlRequest.sentinel(projection).map { ControlRequest(command: $0, identity: identity) }
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            VStack(alignment: .leading, spacing: 7) {
                Text("哨兵模式").font(.headline).accessibilityAddTraits(.isHeader)
                Text("实测 \(VehicleText.state(projection?.sentinelOn, yes: "已开启", no: "已关闭"))")
                    .font(.subheadline).foregroundStyle(.secondary)
                if let target = projection?.sentinelControl?.optimisticValue {
                    Text(target ? "目标为开启，等待车况确认" : "目标为关闭，等待车况确认").font(.footnote)
                } else if request == nil {
                    Text("请刷新哨兵状态后再操作。").font(.footnote)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                if let request { model.request(request) }
            } label: {
                VehicleActionLabel(symbol: "shield.lefthalf.filled", title: request?.command.title ?? "哨兵",
                                   active: projection?.displaySentinelOn() == true)
            }
            .buttonStyle(.plain).frame(maxWidth: size.isAccessibilitySize ? .infinity : 110)
            .disabled(request.map { model.allowed($0) } != true)
        }
        .vehiclePanel()
    }

    private var engine: some View {
        let layout = size >= .xLarge ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        return VStack(alignment: .leading, spacing: 16) {
            Label("远程发动机", systemImage: "engine.combustion.fill")
                .font(.headline).accessibilityAddTraits(.isHeader)
            layout {
                engineButton(.startEngine)
                engineButton(.stopEngine)
            }
        }
        .vehiclePanel()
    }

    private func engineButton(_ command: VehicleCommand) -> some View {
        let request = ControlRequest(command: command, identity: identity)
        return Button {
            model.request(request)
        } label: {
            Text(command.title).font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.bordered)
        .disabled(!model.allowed(request))
        .accessibilityHint("需要再次确认")
    }
}
