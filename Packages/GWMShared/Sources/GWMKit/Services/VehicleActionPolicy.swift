import CryptoKit
import Foundation
import GWMCore

public enum VehicleActionPolicy {
    static let widgetCommands: [VehicleCommand] = [
        .unlock, .lock, .find, .openTrunk, .closeTrunk, .enableSentinel, .disableSentinel
    ]

    public static func engineCommand(in value: WidgetProjection?, at date: Date) -> VehicleCommand {
        let now = date.gwmMilliseconds
        if let target = value?.engineTarget, target.valid(at: now),
           (value?.engineSampleAtMs ?? 0) <= target.acceptedAtMs {
            return target.running ? .stopEngine : .startEngine
        }
        if value?.engineRunning == true, ProjectionBuilder.fresh(value?.engineSampleAtMs, at: now) { return .stopEngine }
        return .startEngine
    }

    public static func hasDirection(for command: VehicleCommand, in value: WidgetProjection?, at date: Date) -> Bool {
        guard let value, !value.stale, ProjectionBuilder.fresh(value.sampleAtMs, at: date.gwmMilliseconds) else { return false }
        switch command {
        case .openTrunk, .closeTrunk:
            return ProjectionBuilder.fresh(value.trunkSampleAtMs, at: date.gwmMilliseconds)
                && value.trunkOpen == (command == .closeTrunk)
        case .enableSentinel, .disableSentinel:
            return ProjectionBuilder.fresh(value.sentinelSampleAtMs, at: date.gwmMilliseconds)
                && value.sentinelOn == (command == .disableSentinel)
        default: return false
        }
    }

    /// A missing observation cannot tell us which way to toggle a resource. Explicit
    /// manual targets can still be submitted under the current session and ledger.
    public static func allowed(_ command: VehicleCommand, in value: WidgetProjection?, at date: Date,
                               source: CommandLedgerEntry.Source = .app) -> Bool {
        let now = date.gwmMilliseconds
        if let value, !value.identity.matches(value.identity) { return false }
        if source == .widget {
            guard widgetCommands.contains(command), let value, !value.stale,
                  ProjectionBuilder.fresh(value.sampleAtMs, at: now) else { return false }
        }
        func available(_ control: WidgetProjection.Control?) -> Bool {
            guard let control, control.deadlineMs > now else { return true }
            return ![.pending, .sending, .accepted, .unknown].contains(control.phase)
        }
        switch command {
        case .lock, .unlock:
            return available(value?.doorControl)
        case .openTrunk, .closeTrunk:
            return available(value?.trunkControl) && hasDirection(for: command, in: value, at: date)
        case .enableSentinel, .disableSentinel:
            return available(value?.sentinelControl) && hasDirection(for: command, in: value, at: date)
        case let .comfort(action):
            return action.allowed(in: value, at: date)
        case .startEngine, .stopEngine:
            return engineCommand(in: value, at: date) == command
        case .find:
            return true
        }
    }

    private static func digest(_ fields: [String]) -> String {
        let input = fields.map { "\($0.utf8.count):" + $0 }.joined()
        return Data(SHA256.hash(data: Data(input.utf8))).base64EncodedString()
    }

    /// A new observation of an unchanged value is fine. A round trip to the opposite
    /// state invalidates a previously displayed toggle, even when it looks the same again.
    static func observation(_ command: VehicleCommand, in state: CommandLedger) -> String {
        let change: Int64?
        switch command {
        case .openTrunk, .closeTrunk: change = state.snapshot?.sampleTimesMs?["trunkChange"]
        case .enableSentinel, .disableSentinel: change = state.snapshot?.sampleTimesMs?["sentinelChange"]
        case let .comfort(action): change = action.lastChange(in: state.observed?.comfort)
        default: change = nil
        }
        return digest([state.identity?.identityEpoch ?? "", state.identity?.vin ?? "",
                       state.identity?.ssoId ?? "", command.rawValue, String(change ?? 0)])
    }

    static func card(_ command: VehicleCommand, id: UUID, in state: CommandLedger) -> String {
        digest([observation(command, in: state), id.uuidString, state.lastWidgetActions?[command.rawValue] ?? ""])
    }

    static func matches(_ operation: VehicleOperation, in state: CommandLedger, at now: Date) -> Bool {
        if operation.source == .widget, !widgetCommands.contains(operation.command) { return false }
        if case .comfort = operation.command {
            // Only the App's explicit perform path binds a new manual action to observed state.
            guard operation.source == .app, operation.observationBinding != nil else { return false }
        }
        guard let binding = operation.observationBinding else { return true }
        guard state.identity == operation.identity, binding == observation(operation.command, in: state) else { return false }
        if operation.command == .startEngine || operation.command == .stopEngine {
            let current = ProjectionBuilder.build(state, nowMs: now.gwmMilliseconds)
            return allowed(operation.command, in: current, at: now, source: operation.source)
        }
        // Use the raw measurements here. Including our own pending reservation would
        // block the handoff. CommandGate holds the same ledger lock for conflicts.
        var measured = state.observed
        if state.refreshFailed == true { measured?.stale = true }
        return allowed(operation.command, in: measured, at: now, source: operation.source)
    }
}

public struct WidgetAction: Equatable, Sendable {
    public let command: VehicleCommand
    public let binding: String
    public let id: UUID

    public init(command: VehicleCommand, binding: String, id: UUID) {
        self.command = command
        self.binding = binding
        self.id = id
    }
}

extension VehicleRuntime {
    public func perform(_ command: VehicleCommand, for owner: ProjectionIdentity) async throws -> CommandOutcome {
        let started = clock()
        guard role == .app, canControl, !Task.isCancelled else { return .init(status: .cancelled) }
        let state = try observations.store.load()
        let value = ProjectionBuilder.build(state, nowMs: started.gwmMilliseconds)
        guard state.identity == owner,
              VehicleActionPolicy.allowed(command, in: value, at: started) else { return .init(status: .cancelled) }
        let operation = try service.operation(command, for: owner, source: .app, started: started,
                                              id: UUID(), binding: VehicleActionPolicy.observation(command, in: state))
        return try await service.execute(operation)
    }

    public func performWidget(_ action: WidgetAction, authenticated: Bool, started: Date? = nil) async throws -> CommandOutcome {
        let start = started ?? clock()
        guard role == .widget, authenticated, canControl, !Task.isCancelled,
              VehicleActionPolicy.widgetCommands.contains(action.command),
              let owner = try observations.store.load().identity else { return .init(status: .cancelled) }
        let now = clock()
        guard start <= now, now.timeIntervalSince(start) < Double(VehicleOperation.lifetimeMs) / 1000 else {
            return .init(status: .cancelled)
        }
        // Consume this generation of the button before any network wait. A crash
        // or redelivery cannot mint a second operation from the old card.
        let binding: String? = try observations.store.update(identity: owner, nowMs: now.gwmMilliseconds) { state, _ in
            guard !Task.isCancelled,
                  action.binding == VehicleActionPolicy.card(action.command, id: action.id, in: state),
                  let value = ProjectionBuilder.build(state, nowMs: now.gwmMilliseconds),
                  VehicleActionPolicy.allowed(action.command, in: value, at: now, source: .widget) else { return nil }
            var consumed = state.lastWidgetActions ?? [:]
            consumed[action.command.rawValue] = action.id.uuidString
            state.lastWidgetActions = consumed
            return VehicleActionPolicy.observation(action.command, in: state)
        }
        guard let binding else { return .init(status: .cancelled) }
        defer { VehicleObservationService.notifyChange() }
        let operation = try service.operation(action.command, for: owner, source: .widget, started: start,
                                              id: action.id, binding: binding)
        return try await service.execute(operation)
    }
}
