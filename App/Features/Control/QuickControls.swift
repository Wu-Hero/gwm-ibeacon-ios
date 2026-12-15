import GWMCore
import GWMDesign
import GWMKit
import SwiftUI

struct ControlPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.65 : 1)
    }
}

struct ControlFailureNotice: View {
    let model: AppModel

    var body: some View {
        if let failure = model.receipt {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityHidden(true)
                Text(failure).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                Button("关闭提示", systemImage: "xmark.circle", action: model.dismissReceipt)
                    .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
            }
            .padding(.horizontal, 12).padding(.vertical, 4)
            .background(.regularMaterial).accessibilityIdentifier("control.failure")
        }
    }
}

struct QuickControls: View {
    let model: AppModel
    let screen: VehicleScreen
    let identity: ProjectionIdentity
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let projection = model.presented(screen.projection)
        let locked = projection?.displayLocked()
        let trunkOpen = projection?.displayTrunkOpen()
        let trunk = model.direction(ControlRequest.trunk(screen.projection))
        let lockState = VehicleFlagStyle.lock(locked).accessibilityLabel
        let count = size.isAccessibilitySize ? 1 : (size >= .xxLarge ? 2 : 4)
        VStack(spacing: 8) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: count), spacing: 8) {
                action(.unlock, symbol: "lock.open.fill", active: locked.map { !$0 }, value: lockState)
                action(.lock, symbol: "lock.fill", active: locked, value: lockState)
                action(.find, symbol: "light.beacon.max.fill", active: false)
                action(trunk, symbol: "car.side.rear.open.fill", active: trunkOpen,
                       title: trunkOpen.map { $0 ? "关后备箱" : "开后备箱" },
                       value: VehicleFlagStyle.trunk(trunkOpen).accessibilityLabel)
            }
            if !model.canControl {
                Label("当前版本缺少控制配置，仅可查看车况。", systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func action(_ command: VehicleCommand?, symbol: String, active: Bool?,
                        title: String? = nil, value: String = "") -> some View {
        let request = command.map { ControlRequest(command: $0, identity: identity) }
        let label: String = switch command {
        case .openTrunk: "开后备箱"
        case .closeTrunk: "关后备箱"
        default: command?.title ?? "刷新后备箱"
        }
        return Button {
            if let request { model.request(request) }
            else { model.refreshDirection(.trunk, for: identity) }
        } label: {
            VehicleActionLabel(symbol: symbol, title: title ?? label, active: active)
                .padding(.vertical, 5).gwmGlass(radius: 17)
        }
        .buttonStyle(ControlPressStyle())
        .accessibilityLabel(command?.title ?? "刷新后备箱状态")
        .accessibilityValue(value)
        .accessibilityHint(command == nil ? "仅刷新，操作需再次点按" : "")
        .disabled(!(request.map { model.allowed($0) } ?? model.canRefreshDirection))
    }
}
