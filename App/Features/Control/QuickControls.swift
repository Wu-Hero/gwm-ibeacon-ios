import GWMCore
import GWMDesign
import GWMKit
import SwiftUI

struct ControlPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.65 : 1)
    }
}

extension View {
    /// Overlays leave the original label, its hit target and the surrounding layout intact.
    func controlFeedback(_ progress: ControlProgress, value: String = "") -> some View {
        overlay(alignment: .topTrailing) {
            Group {
                switch progress {
                case .idle: EmptyView()
                case .sending: ProgressView().controlSize(.mini).tint(.secondary)
                case .pending: Circle().stroke(Color.secondary, lineWidth: 1.5).frame(width: 9, height: 9)
                }
            }
            .padding(3).allowsHitTesting(false).accessibilityHidden(true)
        }
        .accessibilityValue(progress == .idle ? value : (value.isEmpty ? "处理中" : value + "，处理中"))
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
    var controlPalette = false
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let projection = screen.projection
        let trunk = model.direction(ControlRequest.trunk(projection))
        let trunkOpen = trunk == nil ? nil : projection?.trunkOpen
        let lockState = VehicleFlagStyle.lock(projection?.locked).accessibilityLabel
        let count = size.isAccessibilitySize ? 1 : (size >= .xxLarge ? 2 : 4)
        VStack(spacing: 8) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: count), spacing: 8) {
                action(.unlock, symbol: "lock.open.fill", active: projection?.locked.map { !$0 }, value: lockState)
                action(.lock, symbol: "lock.fill", active: projection?.locked, value: lockState)
                action(.find, symbol: "light.beacon.max.fill", active: false)
                action(trunk, symbol: "car.side.rear.open.fill", active: trunkOpen,
                       value: VehicleFlagStyle.trunk(trunkOpen).accessibilityLabel)
            }
            if !model.canControl {
                Label("当前版本缺少控制配置，仅可查看车况。", systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func action(_ command: VehicleCommand?, symbol: String, active: Bool?, value: String = "") -> some View {
        let request = command.map { ControlRequest(command: $0, identity: identity) }
        let progress = command.map { model.progress(for: $0) } ?? (model.checkingDirection == .trunk ? .sending : .idle)
        let title: String = switch command {
        case .openTrunk: "开后备箱"
        case .closeTrunk: "关后备箱"
        default: command?.title ?? "刷新后备箱"
        }
        return Button {
            if let request { model.request(request) }
            else { model.refreshDirection(.trunk, for: identity) }
        } label: {
            VehicleActionLabel(symbol: symbol, title: title, active: active, controlPalette: controlPalette)
                .padding(.vertical, 5).gwmGlass(radius: controlPalette ? 16 : 17)
        }
        .buttonStyle(ControlPressStyle())
        .accessibilityLabel(command?.title ?? "刷新后备箱状态")
        .controlFeedback(progress, value: value)
        .accessibilityHint(command == nil ? "仅刷新，操作需再次点按" : "")
        .disabled(!(request.map { model.allowed($0) } ?? model.canRefreshDirection))
    }
}
