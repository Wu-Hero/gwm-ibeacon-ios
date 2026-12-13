import GWMCore
import GWMDesign
import GWMKit
import SwiftUI

struct QuickControls: View {
    let model: AppModel
    let screen: VehicleScreen
    let identity: ProjectionIdentity
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let projection = screen.projection
        let count = size.isAccessibilitySize ? 1 : (size >= .xLarge ? 2 : 4)
        VStack(alignment: .leading, spacing: 14) {
            measuredStatus
            Divider()
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: count), spacing: 14) {
                action(.unlock, symbol: "lock.open.fill", active: projection?.displayLocked() == false)
                action(.lock, symbol: "lock.fill", active: projection?.displayLocked() == true)
                action(.find, symbol: "light.beacon.max.fill", active: false)
                action(ControlRequest.trunk(projection), symbol: "car.side.rear.open.fill",
                       active: projection?.displayTrunkOpen() == true)
            }
            if !model.canControl {
                Label("当前版本缺少控制配置，仅可查看车况。", systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if projection == nil || projection?.stale == true || projection?.trunkOpen == nil {
                Text("车况缺失或过期时，部分操作不可用。请刷新车况。")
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
        .vehiclePanel()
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
                Text("车锁 \(VehicleText.state(locked, yes: "已锁", no: "未锁"))")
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
        } label: {
            VehicleActionLabel(symbol: symbol, title: command?.title ?? "后备箱", active: active)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(command?.title ?? "后备箱状态未知")
        .disabled(request.map { model.allowed($0) } != true)
    }
}
