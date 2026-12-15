import Foundation
import GWMCore

public enum WidgetAvailability: Sendable, Equatable {
    case signedOut, needsVehicle, noData, controlUnavailable, stale, ready
}

public struct WidgetSnapshot: Sendable, Equatable {
    public static let routineReloadInterval = TimeInterval(CommandReconciler.timelineIntervalMs) / 1000

    public private(set) var state: WidgetAvailability
    public private(set) var projection: WidgetProjection?
    public let artwork: Data?
    public private(set) var actions: [WidgetAction]
    // Bind once under the ledger lock. Future entries may remove an expired conflict without minting a new ID.
    private let candidates: [WidgetAction]

    public init(state: WidgetAvailability, projection: WidgetProjection? = nil,
                actions: [WidgetAction] = [], artwork: Data? = nil) {
        self.state = state
        self.projection = projection
        self.artwork = projection == nil ? nil : artwork
        let interactive = state == .ready || state == .stale || state == .noData
        let bound = interactive && projection != nil ? actions.filter {
            VehicleActionPolicy.widgetCommands.contains($0.command) && !$0.binding.isEmpty
        } : []
        self.candidates = bound
        self.actions = bound
    }

    /// Local settings preview. Never create action bindings or start a confirmation read.
    public static func preview(_ screen: VehicleScreen, for identity: ProjectionIdentity,
                               artwork: Data?, at date: Date, canControl: Bool = true) -> Self {
        guard screen.session == .ready(identity), identity.matches(identity),
              screen.projection.map({ $0.identity.matches(identity) }) != false else { return .init(state: .noData) }
        let value = screen.projection ?? WidgetProjection(version: screen.revision,
            generatedAtMs: date.gwmMilliseconds, identity: identity)
        let availability: WidgetAvailability = canControl ? (value.sampleAtMs == nil ? .noData : .ready) : .controlUnavailable
        return Self(state: availability,
                    projection: value, artwork: artwork).forDisplay(at: date)
    }

    /// Generate pure time transitions. No query, command, or replacement action ID is created here.
    public func transitionDates(after date: Date) -> [Date] {
        guard let value = projection else { return [] }
        let controls = [value.doorControl, value.trunkControl, value.sentinelControl].compactMap { $0 }
        let dates = controls.map { $0.deadlineMs }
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
        result.actions = candidates.filter {
            VehicleActionPolicy.allowed($0.command, in: value, at: date, source: .widget)
        }
        return result
    }

    /// The same short notice is used on the desktop and in Settings, independent of action bindings.
    public var statusText: String? {
        guard let value = projection else { return nil }
        if state == .controlUnavailable { return "车控未配置 · 打开 App" }
        return value.refreshFailed == true ? "刷新失败" : nil
    }

    public struct Control: Sendable, Equatable {
        public let title: String
        public let symbol: String
        public let active: Bool
        public let pending: Bool
        public let available: Bool
        public let value: String
        public let action: WidgetAction?
    }

    /// The settings preview uses these same five labels with no bindings.
    public var controls: [Control] {
        guard let projection else { return [] }
        let locked = projection.locked
        let trunk = projection.trunkOpen
        let sentinel = projection.sentinelOn
        let lockState = locked.map { $0 ? "已闭锁" : "已解锁" } ?? "门锁状态未知"
        let trunkState = trunk.map { $0 ? "已打开" : "已关闭" } ?? "状态未知"
        let sentinelState = sentinel.map { $0 ? "已开启" : "已关闭" } ?? "状态未知"
        let doorTarget = projection.doorControl?.optimisticValue
        let date = Date(timeIntervalSince1970: Double(projection.generatedAtMs) / 1_000)
        func control(_ title: String, _ symbol: String, _ command: VehicleCommand?,
                     active: Bool, pending: Bool = false, value: String = "") -> Control {
            let available = state != .controlUnavailable && (command.map {
                VehicleActionPolicy.allowed($0, in: projection, at: date, source: .widget)
            } ?? false)
            let action = available ? command.flatMap { command in
                actions.first { $0.command == command }
            } : nil
            return Control(title: title, symbol: symbol, active: active, pending: pending, available: available,
                           value: pending ? value + "，处理中" : value, action: action)
        }
        return [
            control("解锁", "lock.open.fill", .unlock, active: locked == false,
                    pending: doorTarget == false, value: lockState),
            control("闭锁", "lock.fill", .lock, active: locked == true,
                    pending: doorTarget == true, value: lockState),
            control("寻车", "light.beacon.max.fill", .find, active: false),
            control(trunk.map { $0 ? "关后备箱" : "开后备箱" } ?? "后备箱", "car.side.rear.open.fill",
                    trunk.map { $0 ? VehicleCommand.closeTrunk : VehicleCommand.openTrunk }, active: trunk == true,
                    pending: projection.trunkControl?.optimisticValue != nil, value: trunkState),
            control(sentinel.map { $0 ? "关哨兵" : "开哨兵" } ?? "哨兵", "sentinel",
                    sentinel.map { $0 ? VehicleCommand.disableSentinel : VehicleCommand.enableSentinel },
                    active: sentinel == true,
                    pending: projection.sentinelControl?.optimisticValue != nil, value: sentinelState)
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
            // A selected vehicle can have explicit actions before the first observation. This
            // local view carries the identity for validation and never enters the measured ledger.
            var value = ProjectionBuilder.build(state, nowMs: now.gwmMilliseconds)
                ?? WidgetProjection(version: state.version, generatedAtMs: now.gwmMilliseconds, identity: owner)
            value.refreshFailed = state.refreshFailed
            // An overlapping GET can finish too early to confirm this tap. Ask for a local
            // reload at lease expiry while the operation is open, even if its check is due.
            if (value.nextConfirmationAtMs ?? 0) <= now.gwmMilliseconds,
               let lease = state.lastRead, lease.expiresAtMs > now.gwmMilliseconds,
               lease.expiresAtMs <= now.gwmMilliseconds + CommandReconciler.requestTimeoutMs,
               state.entries.contains(where: { $0.isOpen && $0.target != nil && $0.sentAtMs != nil }) {
                value.nextConfirmationAtMs = lease.expiresAtMs
            }
            let availability: WidgetAvailability
            if !canControl { availability = .controlUnavailable }
            else if value.sampleAtMs == nil { availability = .noData }
            else { availability = value.stale ? .stale : .ready }
            let actions = VehicleActionPolicy.widgetCommands.compactMap { command -> WidgetAction? in
                guard canControl, VehicleActionPolicy.allowed(command, in: state.observed, at: now, source: .widget)
                else { return nil }
                let id = UUID()
                return WidgetAction(command: command, binding: VehicleActionPolicy.card(command, id: id, in: state), id: id)
            }
            // Read optional art in this same identity transaction. Damage must not hide valid telemetry.
            let artwork = try? VehicleArtworkStore(.vehicle, for: owner, files: files).load()
            return WidgetSnapshot(state: availability, projection: value, actions: actions, artwork: artwork)
                .forDisplay(at: now)
        }
    }
}
