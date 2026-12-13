import GWMCore
import GWMKit

/// Capture direction and owner at render time. Never reinterpret a tap as a toggle on a later sample.
struct ControlRequest: Equatable {
    let command: VehicleCommand
    let identity: ProjectionIdentity

    var needsConfirmation: Bool { command == .startEngine || command == .stopEngine }

    static func trunk(_ projection: WidgetProjection?) -> VehicleCommand? {
        projection?.trunkOpen.map { $0 ? .closeTrunk : .openTrunk }
    }

    static func sentinel(_ projection: WidgetProjection?) -> VehicleCommand? {
        projection?.sentinelOn.map { $0 ? .disableSentinel : .enableSentinel }
    }

    func message(for status: CommandOutcome.Status) -> String {
        switch status {
        case .accepted: "网关已受理「\(command.title)」，尚不能确认车辆已执行。"
        case .rejected: "网关拒绝了「\(command.title)」。"
        case .unknown: "「\(command.title)」结果未知，请核对车辆状态。操作不会自动重发。"
        case .busy: "已有操作尚未结束，请稍后再试。"
        case .cancelled: "已取消「\(command.title)」。"
        }
    }
}

extension VehicleCommand {
    var title: String {
        switch self {
        case .unlock: "解锁"
        case .lock: "闭锁"
        case .find: "寻车"
        case .openTrunk: "开启后备箱"
        case .closeTrunk: "关闭后备箱"
        case .enableSentinel: "开启哨兵"
        case .disableSentinel: "关闭哨兵"
        case .startEngine: "启动发动机"
        case .stopEngine: "发动机熄火"
        }
    }
}

extension WidgetProjection.Phase {
    var statusText: String {
        switch self {
        case .none: "—"
        case .pending: "等待发送"
        case .sending: "正在发送"
        case .accepted: "网关已受理"
        case .unknown: "结果未知"
        case .rejected: "网关已拒绝"
        case .cancelled: "已取消"
        case .confirmed: "车况已确认"
        case .unconfirmed: "车况未确认"
        }
    }
}
