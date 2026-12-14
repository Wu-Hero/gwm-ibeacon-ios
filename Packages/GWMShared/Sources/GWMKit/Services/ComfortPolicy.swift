import Foundation
import GWMCore

extension VehicleActionPolicy {
    /// Partial updates never extend the lifetime of a different sensor.
    public static func measuredComfort(in value: WidgetProjection?, at date: Date = .now) -> VehicleComfort {
        let now = date.gwmMilliseconds
        guard let value, !value.stale, value.identity.matches(value.identity),
              ProjectionBuilder.fresh(value.sampleAtMs, at: now), var readings = value.comfort else { return .init() }
        readings.readings = readings.readings.filter { ProjectionBuilder.fresh($0.value.sampledAtMs, at: now) }
        return readings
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
        let current = value?.stale == false && ProjectionBuilder.fresh(value?.sampleAtMs, at: now)
        if !current {
            switch self {
            case .seat, .windows: return true
            default: return false
            }
        }
        let airOn = measured[.airConditioner] == true
        guard !requiresAir || airOn else { return false }
        switch self {
        case let .airConditioner(action, _, _):
            return action == .start ? !airOn : airOn
        case let .cabinClean(on, _): return on != (measured[.cabinClean] == true)
        case let .purifier(on, _): return on != (measured[.purifier] == true)
        case let .steeringHeat(on, _): return on != (measured[.steeringHeat] == true)
        case let .defrost(side, on, other, _):
            // The wire format always writes both sides. Never guess the untouched one.
            return measured[side.otherSensor] == other && on != (measured[side.sensor] == true)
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
