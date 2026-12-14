import GWMCore
import GWMDesign
import GWMKit
import SwiftUI

struct QuickControls: View {
    let model: AppModel
    let screen: VehicleScreen
    let identity: ProjectionIdentity
    var showsLock = true
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let projection = screen.projection
        let trunk = model.direction(ControlRequest.trunk(projection))
        let count = size.isAccessibilitySize ? 1 : (size >= .xxLarge ? 2 : 4)
        VStack(spacing: 9) {
            measuredStatus.padding(.horizontal, 12).padding(.vertical, 8).vehicleGlass(radius: 18)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: count), spacing: 8) {
                action(.unlock, symbol: "lock.open.fill", active: projection?.locked == false)
                action(.lock, symbol: "lock.fill", active: projection?.locked == true)
                action(.find, symbol: "light.beacon.max.fill", active: false)
                action(trunk, symbol: "car.side.rear.open.fill",
                       active: projection?.trunkOpen == true)
            }
            if !model.canControl || trunk == nil
                || model.sending != nil || model.receipt != nil {
                feedback.padding(.horizontal, 12).padding(.vertical, 8).vehicleGlass(radius: 16)
            }
        }
    }

    private var feedback: some View {
        let trunk = model.direction(ControlRequest.trunk(screen.projection))
        return VStack(alignment: .leading, spacing: 6) {
            if !model.canControl {
                Label("当前版本缺少控制配置，仅可查看车况。", systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if trunk == nil {
                Text(model.checkingDirection ? "正在刷新后备箱状态…" : "后备箱状态未知，点按后备箱可刷新。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let sending = model.sending {
                ProgressView("正在提交\(sending.title)…").font(.footnote)
            }
            if let receipt = model.receipt {
                HStack(alignment: .top) {
                    Text(receipt).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                    Button("关闭提示", systemImage: "xmark.circle", action: model.dismissReceipt)
                        .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                }
            }
        }
    }

    private var measuredStatus: some View {
        let projection = screen.projection
        let locked = projection?.locked ?? screen.snapshot?.locked
        let windows = screen.snapshot?.windowsClosed ?? projection?.windowsClosed
        let trunk = projection?.trunkOpen ?? screen.snapshot?.trunkOpen
        let layout = size >= .xLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))
        return VStack(alignment: .leading, spacing: 8) {
            layout {
                if showsLock {
                    Label("车锁 \(VehicleText.state(locked, yes: "已锁", no: "未锁"))",
                          systemImage: locked.map { $0 ? "lock.fill" : "lock.open.fill" } ?? "questionmark.circle")
                        .foregroundStyle(.blue)
                }
                Text("车窗 \(VehicleText.state(windows, yes: "已关", no: "未关严"))")
                Text("后备箱 \(VehicleText.state(trunk, yes: "已开", no: "已关"))")
            }
            .font(.caption.weight(.semibold))
            if let target = projection?.doorControl?.optimisticValue {
                Text(target ? "目标为闭锁，等待车况确认" : "目标为解锁，等待车况确认")
            }
            if let target = projection?.trunkControl?.optimisticValue {
                Text(target ? "目标为开启后备箱，等待车况确认" : "目标为关闭后备箱，等待车况确认")
            }
        }
        .font(.footnote)
    }

    private func action(_ command: VehicleCommand?, symbol: String, active: Bool) -> some View {
        let request = command.map { ControlRequest(command: $0, identity: identity) }
        return Button {
            if let request { model.request(request) }
            else { model.refreshDirection(for: identity) }
        } label: {
            VehicleActionLabel(symbol: symbol, title: command?.title ?? "后备箱", active: active)
                .padding(.vertical, 5).vehicleGlass(radius: 17)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(command?.title ?? "刷新后备箱状态")
        .disabled(!(request.map { model.allowed($0) } ?? model.canRefreshDirection))
    }
}
