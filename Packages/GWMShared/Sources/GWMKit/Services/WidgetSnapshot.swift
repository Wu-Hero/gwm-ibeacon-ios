import Foundation
import GWMCore

public enum WidgetAvailability: Sendable, Equatable {
    case signedOut, needsVehicle, noData, controlUnavailable, stale, ready
}

public struct WidgetSnapshot: Sendable, Equatable {
    public private(set) var state: WidgetAvailability
    public private(set) var projection: WidgetProjection?
    public let modelName: String?
    public private(set) var actions: [WidgetAction]

    public init(state: WidgetAvailability, projection: WidgetProjection? = nil,
                modelName: String? = nil, actions: [WidgetAction] = []) {
        self.state = state
        self.projection = projection
        self.modelName = modelName
        self.actions = actions
    }

    /// Generate pure time transitions. No query, command, or replacement action ID is created here.
    public func transitionDates(after date: Date) -> [Date] {
        guard let value = projection else { return [] }
        let controls = [value.doorControl, value.trunkControl, value.sentinelControl].compactMap { $0 }
        let samples = [value.sampleAtMs, value.trunkSampleAtMs, value.sentinelSampleAtMs].compactMap { $0 }
        let dates = controls.map { $0.deadlineMs } + samples.filter { $0 > 0 && $0 <= date.gwmMilliseconds }
            .map { $0 + ProjectionBuilder.freshnessMs }
        return Set(dates).sorted().filter { $0 > date.gwmMilliseconds }.map {
            Date(timeIntervalSince1970: Double($0) / 1000)
        }
    }

    public func forDisplay(at date: Date) -> Self {
        guard var value = projection else { return self }
        let now = date.gwmMilliseconds
        func active(_ control: WidgetProjection.Control?) -> WidgetProjection.Control? {
            guard let control, control.deadlineMs > now else { return nil }
            return control
        }
        value.doorControl = active(value.doorControl)
        value.trunkControl = active(value.trunkControl)
        value.sentinelControl = active(value.sentinelControl)
        value.stale = value.stale || !ProjectionBuilder.fresh(value.sampleAtMs, at: now)
        var result = self
        result.projection = value
        if state == .ready && value.stale { result.state = .stale }
        result.actions = result.state == .ready ? actions.filter {
            VehicleActionPolicy.allowed($0.command, in: value, at: date)
        } : []
        return result
    }
}

extension VehicleRuntime {
    public func widgetSnapshot(allowDueReadback: Bool) async throws -> WidgetSnapshot {
        guard role == .widget else { throw BootstrapFailure.configuration }
        do {
            let cached = try localWidgetSnapshot()
            guard allowDueReadback, let value = cached.projection,
                  let due = value.nextConfirmationAtMs, due <= clock().gwmMilliseconds else { return cached }
            _ = try await service.projection(for: value.identity)
            VehicleObservationService.notifyChange()
            return try localWidgetSnapshot()
        } catch { throw BootstrapFailure.mapped(error) }
    }

    private func localWidgetSnapshot() throws -> WidgetSnapshot {
        try observations.store.db.transaction { files in
            guard let session = try files.session(), session.isActive else { return .init(state: .signedOut) }
            guard let owner = session.vehicleIdentity else { return .init(state: .needsVehicle) }
            let now = clock()
            var state = try files.ledger(for: owner)
            CommandReconciler.advance(&state, nowMs: now.gwmMilliseconds)
            guard let value = ProjectionBuilder.build(state, nowMs: now.gwmMilliseconds), value.sampleAtMs != nil else {
                return .init(state: .noData)
            }
            let availability: WidgetAvailability = canControl ? (value.stale ? .stale : .ready) : .controlUnavailable
            let actions = VehicleActionPolicy.widgetCommands.compactMap { command -> WidgetAction? in
                guard availability == .ready, VehicleActionPolicy.allowed(command, in: value, at: now) else { return nil }
                let id = UUID()
                return WidgetAction(command: command, binding: VehicleActionPolicy.card(command, id: id, in: state), id: id)
            }
            return .init(state: availability, projection: value, modelName: state.summary?.modelName, actions: actions)
        }
    }
}
