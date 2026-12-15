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

    func allowed(in value: WidgetProjection?, at date: Date) -> Bool {
        let now = date.gwmMilliseconds
        guard blockingResources.allSatisfy({ (value?.comfortControls?[$0]?.deadlineMs ?? 0) <= now }) else {
            return false
        }
        let measured = VehicleActionPolicy.measuredComfort(in: value, at: date)
        let airOn = measured[.airConditioner] == true
        guard !requiresAir || airOn else { return false }
        switch self {
        case let .airConditioner(action, _, _):
            return measured[.airConditioner] == (action != .start)
        case let .cabinClean(on, _): return measured[.cabinClean] == !on
        case let .purifier(on, _): return measured[.purifier] == !on
        case let .steeringHeat(on, _): return measured[.steeringHeat] == !on
        case let .defrost(side, on, other, _):
            // The wire format always writes both sides. Never guess the untouched one.
            return measured[side.otherSensor] == other && measured[side.sensor] == !on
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
