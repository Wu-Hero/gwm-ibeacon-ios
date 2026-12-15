import CoreFoundation
import os
import Foundation
import GWMCore

public struct VehicleScreen: Sendable, Equatable {
    public struct Recent: Sendable, Equatable {
        public let operationID: String
        public let command: VehicleCommand
        public let phase: WidgetProjection.Phase
        public let source: CommandLedgerEntry.Source
        public let createdAtMs: Int64
    }

    public let session: VehicleSession
    public let phone: String?
    public let summary: VehicleSummary?
    public let snapshot: VehicleSnapshot?
    public let projection: WidgetProjection?
    public let recent: [Recent]
    public let revision: Int
    public let diagnosticCount: Int

    public init(session: VehicleSession, phone: String? = nil, summary: VehicleSummary? = nil,
                snapshot: VehicleSnapshot? = nil, projection: WidgetProjection? = nil,
                recent: [Recent] = [], revision: Int = 0, diagnosticCount: Int = 0) {
        self.session = session
        self.phone = phone
        self.summary = summary
        self.snapshot = snapshot
        self.projection = projection
        self.recent = recent
        self.revision = revision
        self.diagnosticCount = diagnosticCount
    }
}

/// One process-lifetime observer keeps its callback pointer valid even during stream cancellation.
private final class VehicleChanges: Sendable {
    static let shared = VehicleChanges()
    static let name = "com.gwm.ibeacon.vehicle-state.changed"
    private let subscribers = OSAllocatedUnfairLock(initialState: [UUID: AsyncStream<Void>.Continuation]())

    private init() {
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        Unmanaged.passUnretained(self).toOpaque(), { _, _, _, _, _ in
            VehicleChanges.shared.publish()
        }, Self.name as CFString, nil, .deliverImmediately)
    }

    private func publish() {
        let listeners = subscribers.withLock { Array($0.values) }
        for listener in listeners { listener.yield(()) }
    }

    func stream() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            subscribers.withLock { $0[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.subscribers.withLock { $0[id] = nil }
            }
        }
    }
}

public struct VehicleObservationService: Sendable {
    let store: CommandLedgerStore
    private let clock: @Sendable () -> Date
    private let diagnosticCounter = DiagnosticsLog.Counter()
    private let imported = OSAllocatedUnfairLock(initialState: Optional<ProjectionIdentity>.none)

    public init(layout: StorageLayout, clock: @escaping @Sendable () -> Date = { .now }) {
        store = CommandLedgerStore(layout: layout)
        self.clock = clock
    }

    /// Darwin notifications carry no payload. Every consumer revalidates the file under lock.
    public static func changes() -> AsyncStream<Void> { VehicleChanges.shared.stream() }

    static func notifyChange() {
        let name = CFNotificationName(rawValue: VehicleChanges.name as CFString)
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), name, nil, nil, true)
    }

    /// A local read must also work in the extension without creating an empty state file.
    public func current() async throws -> VehicleScreen {
        try Task.checkCancellation()
        let now = clock()
        let nowMs = now.gwmMilliseconds
        let (session, phone, retained) = try store.db.transaction { files -> (VehicleSession, String?, CommandLedger?) in
            guard let session = try files.session(), session.isActive else { return (.signedOut, nil, nil) }
            let phone = DiagnosticsRedaction.phone(session.phone)
            guard let identity = session.vehicleIdentity else { return (.needsVehicle, phone, nil) }
            return (.ready(identity), phone, try files.ledger(for: identity, includeUndated: true))
        }
        guard case let .ready(identity) = session, var state = retained else {
            return VehicleScreen(session: session, phone: phone)
        }
        // Import once per active identity, before a switch or a logout can clear the retained ledger.
        if !state.entries.isEmpty, imported.withLock({ $0 != identity }) {
            do {
                try OperationHistoryStore(layout: store.db.layout, identity: identity).record(state)
                imported.withLock { $0 = identity }
            } catch { /* Optional history may be retried on the next local read. */ }
        }
        state.entries.removeAll { $0.deadlineMs == nil }
        CommandReconciler.advance(&state, nowMs: nowMs)
        // The ledger is already bounded. A slower command can settle after six other taps.
        let recent = state.entries.reversed().compactMap { entry -> VehicleScreen.Recent? in
            guard let command = VehicleCommand(rawValue: entry.command), let source = entry.source else { return nil }
            return .init(operationID: entry.id, command: command, phase: entry.phase,
                         source: source, createdAtMs: entry.createdAtMs)
        }
        var events = 0
        if !state.entries.isEmpty {
            events = await diagnosticCounter.count(in: DiagnosticsLog(layout: store.db.layout),
                                                   for: Set(state.entries.map(\.id)), on: now)
            try Task.checkCancellation()
            try store.db.requireCurrent(identity)
        }
        return VehicleScreen(session: session, phone: phone, summary: state.summary,
                             snapshot: state.snapshot, projection: ProjectionBuilder.build(state, nowMs: nowMs),
                             recent: recent, revision: state.version, diagnosticCount: events)
    }

    func markFailure(for identity: ProjectionIdentity) async throws {
        try store.update(identity: identity, nowMs: clock().gwmMilliseconds) { state, _ in
            try Task.checkCancellation()
            if state.lastRead == nil { state.refreshFailed = true }
        }
    }

    public func saveAddress(_ text: String, for identity: ProjectionIdentity, latitude: Double, longitude: Double) async throws {
        let address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return }
        try store.update(identity: identity, nowMs: clock().gwmMilliseconds) { state, _ in
            try Task.checkCancellation()
            guard state.snapshot?.latitude == latitude, state.snapshot?.longitude == longitude,
                  state.observed?.identity == identity else { throw SessionIdentityFailure.stale }
            state.observed?.address = address
            state.observed?.addressLocale = WidgetProjection.addressMarker
        }
    }
}
