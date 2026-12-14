import Foundation
import GWMCore

public enum WidgetAvailability: Sendable, Equatable {
    case signedOut, needsVehicle, noData, controlUnavailable, stale, ready
}

public struct WidgetSnapshot: Sendable, Equatable {
    public private(set) var state: WidgetAvailability
    public private(set) var projection: WidgetProjection?
    public let modelName: String?
    public let artwork: Data?
    public private(set) var actions: [WidgetAction]

    public init(state: WidgetAvailability, projection: WidgetProjection? = nil,
                modelName: String? = nil, actions: [WidgetAction] = [], artwork: Data? = nil) {
        self.state = state
        self.projection = projection
        self.modelName = modelName
        self.artwork = projection == nil ? nil : artwork
        self.actions = state == .ready && projection != nil ? actions.filter {
            VehicleActionPolicy.widgetCommands.contains($0.command) && !$0.binding.isEmpty
        } : []
    }

    /// Local settings preview. Never create action bindings or start a confirmation read.
    public static func preview(_ screen: VehicleScreen, for identity: ProjectionIdentity,
                               artwork: Data?, at date: Date) -> Self {
        guard screen.session == .ready(identity), let value = screen.projection,
              value.identity.matches(identity), value.sampleAtMs != nil else { return .init(state: .noData) }
        let model = screen.summary?.vin == identity.vin ? screen.summary?.modelName : nil
        return Self(state: .ready, projection: value, modelName: model, artwork: artwork).forDisplay(at: date)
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
            VehicleActionPolicy.allowed($0.command, in: value, at: date, source: .widget)
        } : []
        return result
    }

    public struct Control: Sendable, Equatable {
        public let title: String
        public let symbol: String
        public let active: Bool
        public let value: String
        public let action: WidgetAction?
    }

    /// The settings preview uses these same five labels with no bindings.
    public var controls: [Control] {
        guard let projection else { return [] }
        let locked = projection.displayLocked()
        let trunk = projection.displayTrunkOpen()
        let sentinel = projection.displaySentinelOn()
        let lockState = locked.map { $0 ? "已闭锁" : "已解锁" } ?? "门锁状态未知"
        let lockTarget = locked != projection.locked ? (locked == true ? "目标闭锁" : "目标解锁") : lockState
        let trunkState = trunk.map { $0 ? "已打开" : "已关闭" } ?? "状态未知"
        let sentinelState = sentinel.map { $0 ? "已开启" : "已关闭" } ?? "状态未知"
        func allowed(_ command: VehicleCommand) -> WidgetAction? {
            actions.first { $0.command == command }
        }
        // Only offer a direction consistent with both the sample and the displayed state.
        let trunkAction = projection.trunkOpen.flatMap { allowed($0 ? .closeTrunk : .openTrunk) }
        let sentinelAction = projection.sentinelOn.flatMap { allowed($0 ? .disableSentinel : .enableSentinel) }
        return [
            Control(title: "解锁", symbol: "lock.open.fill", active: locked == false, value: lockTarget,
                    action: allowed(.unlock)),
            Control(title: "闭锁", symbol: "lock.fill", active: locked == true, value: lockTarget,
                    action: allowed(.lock)),
            Control(title: "寻车", symbol: "light.beacon.max.fill", active: false, value: "", action: allowed(.find)),
            Control(title: "后备箱", symbol: "car.side.rear.open.fill", active: trunk == true,
                    value: trunk == projection.trunkOpen ? trunkState : (trunk == true ? "目标打开" : "目标关闭"),
                    action: trunk == projection.trunkOpen ? trunkAction : nil),
            Control(title: "哨兵", symbol: "sentinel", active: sentinel == true,
                    value: sentinel == projection.sentinelOn ? sentinelState : (sentinel == true ? "目标开启" : "目标关闭"),
                    action: sentinel == projection.sentinelOn ? sentinelAction : nil)
        ]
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
                guard availability == .ready,
                      VehicleActionPolicy.allowed(command, in: value, at: now, source: .widget) else { return nil }
                let id = UUID()
                return WidgetAction(command: command, binding: VehicleActionPolicy.card(command, id: id, in: state), id: id)
            }
            // Read optional art in this same identity transaction. Damage must not hide valid telemetry.
            let artwork = try? VehicleArtworkStore(.vehicle, for: owner, files: files).load()
            return .init(state: availability, projection: value, modelName: state.summary?.modelName,
                         actions: actions, artwork: artwork)
        }
    }
}
