import Foundation
import GWMCore
import GWMKit

enum DirectionRefresh: Equatable { case trunk, sentinel }

/// Capture direction and owner at render time. Never reinterpret a tap as a toggle on a later sample.
struct ControlRequest: Equatable {
    let command: VehicleCommand
    let identity: ProjectionIdentity

    /// Direction follows what the button currently shows, including an accepted or
    /// in-flight target.
    static func trunk(_ projection: WidgetProjection?) -> VehicleCommand? {
        projection?.displayTrunkOpen().map { $0 ? .closeTrunk : .openTrunk }
    }

    static func sentinel(_ projection: WidgetProjection?) -> VehicleCommand? {
        projection?.displaySentinelOn().map { $0 ? .disableSentinel : .enableSentinel }
    }

    func message(for outcome: CommandOutcome) -> String? {
        switch outcome.status {
        case .accepted: return nil
        case .busy: return "已有操作尚未结束，请稍后再试。"
        case .unknown: return "「\(command.title)」结果未知，请核对车况。不会自动重发。"
        case .cancelled: return "「\(command.title)」未发送，请刷新车况。"
        case .rejected: break
        }
        let digits = outcome.code.flatMap { code -> String? in
            guard (1...6).contains(code.utf8.count), code.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return code
        }
        let suffix = digits.map { "（\($0)）" } ?? ""
        let text = outcome.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lower = text.lowercased()
        if digits == "100000", ["远程", "远控", "remote"].contains(where: { lower.contains($0) }),
           ["正在执行", "执行中", "in progress", "executing"].contains(where: { lower.contains($0) }) {
            return "车辆正在执行其他远程操作，请稍后再试。" + suffix
        }
        let reason: String
        if (1...72).contains(text.count), text.unicodeScalars.allSatisfy({
            (0x3400...0x9fff).contains($0.value) || "，。！、：；（） ".unicodeScalars.contains($0)
        }) {
            reason = text
        } else if digits == "551101" {
            reason = "车控授权未通过，请检查账号授权。"
        } else {
            reason = "服务未提供可显示的原因。"
        }
        return "「\(command.title)」未获受理" + suffix + "。" + reason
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
        case let .comfort(action): action.title
        }
    }
}

extension VehicleCorner {
    var cornerName: String {
        switch self {
        case .leftFront: "左前"
        case .rightFront: "右前"
        case .leftBack: "左后"
        case .rightBack: "右后"
        }
    }

    var seatName: String {
        switch self {
        case .leftFront: "主驾"
        case .rightFront: "副驾"
        case .leftBack, .rightBack: cornerName
        }
    }
}

extension ComfortCommand {
    var title: String {
        func toggle(_ name: String, _ on: Bool) -> String { (on ? "开启" : "关闭") + name }
        switch self {
        case let .airConditioner(action, temperature, _):
            switch action {
            case .start: return "开启空调 · \(temperature.rawValue)℃"
            case .stop: return "关闭空调"
            case .adjust: return "空调设为 \(temperature.rawValue)℃"
            }
        case let .cabinClean(on, _): return toggle("座舱清洁", on)
        case let .purifier(on, _): return toggle("空气净化", on)
        case let .steeringHeat(on, _): return toggle("方向盘加热", on)
        case let .defrost(side, on, _, _): return toggle(side == .front ? "前除霜" : "后除霜", on)
        case let .seat(corner, mode, level, _):
            let name = corner.seatName + (mode == .heat ? "座椅加热" : "座椅通风")
            return level == .off ? "关闭" + name : "\(name) \(level.rawValue) 档"
        case let .windows(action):
            let name = action.corners.count == 2 ? "左前与右后双窗" : action.corners.map(\.cornerName).joined() + "车窗"
            return action.ventilates ? name + "通风" : "关闭" + name
        }
    }
}

/// Only an explicit end-of-edit consumes a preview. Refreshes never flush drafts.
struct ClimateDraft {
    var duration: ClimateDuration = .fifteen
    private(set) var temperature: ClimateTemperature = .c22
    var preview: ClimateTemperature?
    var displayed: ClimateTemperature { preview ?? temperature }

    func power(measured: VehicleComfort) -> ComfortCommand? {
        guard let on = measured[.airConditioner] else { return nil }
        return .airConditioner(on ? .stop : .start, temperature: temperature, duration: duration)
    }

    func defrost(_ side: DefrostSide, measured: VehicleComfort) -> ComfortCommand? {
        guard let current = measured[side.sensor], let other = measured[side.otherSensor] else { return nil }
        return .defrost(side, on: !current, otherOn: other, duration: duration)
    }

    mutating func finish(measured: VehicleComfort, allowed: (ComfortCommand) -> Bool) -> ComfortCommand? {
        guard let preview else { return nil }
        self.preview = nil
        temperature = preview
        let command = ComfortCommand.airConditioner(.adjust, temperature: preview, duration: duration)
        guard measured[.airConditioner] == true, allowed(command) else { return nil }
        return command
    }
}
