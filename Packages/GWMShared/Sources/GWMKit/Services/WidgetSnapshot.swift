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
        var dates = controls.map { $0.deadlineMs }
        if let stamp = value.sampleAtMs, ProjectionBuilder.fresh(stamp, at: date.gwmMilliseconds) {
            dates.append(stamp + ProjectionBuilder.freshnessMs)
        }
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
        if [value.doorControl, value.trunkControl, value.sentinelControl].contains(where: { $0?.optimisticValue != nil }) {
            return "操作目标待确认"
        }
        if value.sampleAtMs == nil { return value.refreshFailed == true ? "刷新失败 · 暂无车况" : "暂无车况" }
        if value.refreshFailed == true { return "刷新失败，显示上次车况" }
        if value.trunkOpen == nil || value.sentinelOn == nil {
            return value.stale ? "上次上报 · 部分未知" : "部分未知 · 打开 App 刷新"
        }
        if value.hasRetainedControls || value.hasRetainedMetrics {
            return value.stale ? "上次上报 · 部分更早" : "部分为历史车况"
        }
        if value.stale { return "上次上报" }
        return nil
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
        let lockState = locked.map { $0 ? "上次上报已闭锁" : "上次上报已解锁" } ?? "门锁状态未知"
        let lockTarget = projection.doorControl?.optimisticValue.map { $0 ? "目标闭锁" : "目标解锁" } ?? lockState
        let trunkState = trunk.map { $0 ? "上次上报已打开" : "上次上报已关闭" } ?? "状态未知"
        let sentinelState = sentinel.map { $0 ? "上次上报已开启" : "上次上报已关闭" } ?? "状态未知"
        let trunkTitle = projection.trunkOpen.map { $0 ? "关后备箱" : "开后备箱" } ?? "后备箱"
        let sentinelTitle = projection.sentinelOn.map { $0 ? "关哨兵" : "开哨兵" } ?? "哨兵"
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
            Control(title: trunkTitle,
                    symbol: "car.side.rear.open.fill", active: trunk == true,
                    value: trunk == projection.trunkOpen ? trunkState : (trunk == true ? "目标打开" : "目标关闭"),
                    action: trunk == projection.trunkOpen ? trunkAction : nil),
            Control(title: sentinelTitle,
                    symbol: "sentinel", active: sentinel == true,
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
