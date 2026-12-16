import Foundation
import GWMCore

extension VehicleActionPolicy {
    /// Return measured history only. Its age and the most recent network result are display hints.
    public static func measuredComfort(in value: WidgetProjection?, at date: Date = .now) -> VehicleComfort {
        let now = date.gwmMilliseconds
        guard let value, value.identity.matches(value.identity), var readings = value.comfort else { return .init() }
        readings.readings = readings.readings.filter { ProjectionBuilder.valid($0.value.sampledAtMs, at: now) }
        return readings
    }
}

extension VehicleComfort {
    public func isHistorical(_ seat: VehicleCorner, _ mode: SeatMode, relativeTo latest: Int64?, at date: Date) -> Bool {
        guard let stamp = readings[.seat(seat, mode)]?.sampledAtMs else { return false }
        return stamp < (latest ?? stamp) || !ProjectionBuilder.fresh(stamp, at: date.gwmMilliseconds)
    }
}

extension ComfortCommand {
    private var requiresAir: Bool {
        switch self {
        case let .cabinClean(on, _): on
        case let .defrost(_, on, other, _): on || other
        default: false
        }
    }

    /// A pair conflicts with either of its members in both directions. Heat and
    /// ventilation share one seat. A power transition invalidates dependent work.
    var blockingResources: [CommandLedgerEntry.Resource] {
        if requiresAir { return [resource, .airConditioner] }
        switch resource {
        case .airConditioner: return [.airConditioner, .cabinClean, .defrost]
        case .windowPair: return [.windowPair, .leftFrontWindow, .rightBackWindow]
        case .leftFrontWindow, .rightBackWindow: return [resource, .windowPair]
        default: return [resource]
        }
    }

    /// Switch direction and dependencies follow what the controls show, including an
    /// accepted or in-flight target. A conflicting resource is refused by the send gate
    /// with a busy outcome instead of disabling the button.
    func allowed(in value: WidgetProjection?, at date: Date) -> Bool {
        let measured = VehicleActionPolicy.measuredComfort(in: value, at: date)
        let shown = value?.presentedComfort(measured: measured) ?? measured
        let airOn = shown[.airConditioner] == true
        guard !requiresAir || airOn else { return false }
        switch self {
        case let .airConditioner(action, _, _):
            // A set point needs a measured running air conditioner; it never starts one.
            if action == .adjust { return measured[.airConditioner] == true }
            return shown[.airConditioner] == (action != .start)
        case let .cabinClean(on, _): return shown[.cabinClean] == !on
        case let .purifier(on, _): return shown[.purifier] == !on
        case let .steeringHeat(on, _): return shown[.steeringHeat] == !on
        case let .defrost(side, on, other, _):
            // The wire format always writes both sides. Never guess the untouched one.
            return shown[side.otherSensor] == other && shown[side.sensor] == !on
        case .seat, .windows: return true
        }
    }

    /// Bind toggles to changes, including a round trip while waiting for the gate.
    func lastChange(in comfort: VehicleComfort?) -> Int64? {
        var fields: [VehicleComfort.Field]
        switch self {
        case .airConditioner: fields = [.climate(.airConditioner)]
        case .defrost: fields = [.climate(.frontDefrost), .climate(.rearDefrost)]
        case .cabinClean: fields = [.climate(.cabinClean)]
        case .purifier: fields = [.climate(.purifier)]
        case .steeringHeat: fields = [.climate(.steeringHeat)]
        case .seat, .windows: return nil
        }
        if requiresAir { fields.append(.climate(.airConditioner)) }
        return fields.compactMap { comfort?.readings[$0]?.changedAtMs }.max()
    }
}
