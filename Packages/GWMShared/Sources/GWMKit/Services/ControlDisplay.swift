import GWMCore

/// What the buttons and state labels show. Policy decisions never read these values:
/// only a rendered glyph, label or card badge reads the optimistic target.
extension WidgetProjection {
    /// Measured comfort readings with any open command's target applied. Only pending,
    /// sending and accepted commands carry a target, so a rejected, cancelled, unanswered
    /// or expired command returns the previous reading.
    public func presentedComfort(measured: VehicleComfort) -> VehicleComfort {
        guard let controls = comfortControls?.values else { return measured }
        var result = measured
        for control in controls {
            guard let target = control.optimisticComfort else { continue }
            for feature in [ClimateSwitch.airConditioner, .cabinClean, .purifier,
                            .steeringHeat, .frontDefrost, .rearDefrost] {
                if let value = target[feature] { result[feature] = value }
            }
            for corner in VehicleCorner.allCases {
                for mode in SeatMode.allCases {
                    guard let level = target[corner, mode] else { continue }
                    result[corner, mode] = level
                    // Heat and ventilation share one seat: turning one on turns the other off.
                    if level != .off, let other = SeatMode.allCases.first(where: { $0 != mode }) {
                        result[corner, other] = .off
                    }
                }
                if let open = target[windowOpen: corner] { result[windowOpen: corner] = open }
            }
        }
        return result
    }

    /// An accepted or in-flight remote start/stop shows before the next sample arrives.
    public func displayEngineRunning(measured: Bool?) -> Bool? {
        engineTarget?.running ?? measured
    }

    /// Active or attention-needing controls shown under the vehicle page tires.
    /// Display values include in-flight targets; a missing reading never appears.
    public func activeControls(snapshot: VehicleSnapshot?, measuredComfort: VehicleComfort,
                               engineRunning: Bool?) -> [VehicleActiveControl] {
        VehicleActiveControls.resolve(
            locked: displayLocked() ?? snapshot?.locked,
            windowsClosed: snapshot?.windowsClosed ?? windowsClosed,
            trunkOpen: displayTrunkOpen() ?? snapshot?.trunkOpen,
            engineRunning: displayEngineRunning(measured: engineRunning),
            sentinelOn: displaySentinelOn() ?? snapshot?.sentinelOn,
            comfort: presentedComfort(measured: measuredComfort)
        )
    }

    /// The app's in-flight command, expressed with the same fields the ledger produces for
    /// the widget. The caller clears the override when the outcome is known.
    public func applyingPending(_ command: VehicleCommand, at nowMs: Int64,
                                id: String = "pending", deadlineMs: Int64 = .max) -> WidgetProjection {
        var value = self
        switch command {
        case .startEngine, .stopEngine:
            value.engineTarget = .init(running: command == .startEngine, acceptedAtMs: nowMs)
        case .lock, .unlock:
            value.doorControl = Control(id: id, phase: .sending, deadlineMs: deadlineMs,
                                        optimisticValue: command == .lock)
        case .openTrunk, .closeTrunk:
            value.trunkControl = Control(id: id, phase: .sending, deadlineMs: deadlineMs,
                                         optimisticValue: command == .openTrunk)
        case .enableSentinel, .disableSentinel:
            value.sentinelControl = Control(id: id, phase: .sending, deadlineMs: deadlineMs,
                                            optimisticValue: command == .enableSentinel)
        case let .comfort(action):
            var controls = value.comfortControls ?? [:]
            controls[action.resource] = Control(id: id, phase: .sending, deadlineMs: deadlineMs,
                                                optimisticValue: nil, optimisticComfort: action.target)
            value.comfortControls = controls
        case .find:
            break
        }
        return value
    }
}
