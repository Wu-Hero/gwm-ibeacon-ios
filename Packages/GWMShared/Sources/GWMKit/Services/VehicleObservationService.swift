import DarwinNotify
import Dispatch
import Foundation
import GWMCore

public struct VehicleScreen: Sendable, Equatable {
    public struct Recent: Sendable, Equatable {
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

public struct VehicleObservationService: Sendable {
    private static let notification = "com.gwm.ibeacon.vehicle-state.changed"
    let store: CommandLedgerStore
    private let clock: @Sendable () -> Date

    public init(layout: StorageLayout, clock: @escaping @Sendable () -> Date = { .now }) {
        store = CommandLedgerStore(layout: layout)
        self.clock = clock
    }

    /// Darwin notifications carry no payload. Every consumer revalidates the file under lock.
    public static func changes() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            var token: Int32 = 0
            let status = notify_register_dispatch(notification, &token, DispatchQueue.global(qos: .utility)) { _ in
                continuation.yield(())
            }
            guard status == 0 else { continuation.finish(); return }
            continuation.onTermination = { [token] _ in _ = notify_cancel(token) }
        }
    }

    static func notifyChange() { _ = notify_post(notification) }

    /// A local read must also work in the extension without creating an empty state file.
    public func current() async throws -> VehicleScreen {
        try Task.checkCancellation()
        let now = clock()
        let nowMs = now.gwmMilliseconds
        return try store.db.transaction { files in
            guard let session = try files.session(), session.isActive else { return .init(session: .signedOut) }
            let phone = DiagnosticsRedaction.phone(session.phone)
            guard let identity = session.vehicleIdentity else { return .init(session: .needsVehicle, phone: phone) }
            var state = try files.ledger(for: identity)
            CommandReconciler.advance(&state, nowMs: nowMs)
            let recent = state.entries.reversed().prefix(6).compactMap { entry -> VehicleScreen.Recent? in
                guard let command = VehicleCommand(rawValue: entry.command), let source = entry.source else { return nil }
                return .init(command: command, phase: entry.phase, source: source, createdAtMs: entry.createdAtMs)
            }
            let ids = Set(state.entries.map(\.id))
            let events = DiagnosticsLog(layout: files.layout).count(for: ids, on: now)
            return VehicleScreen(session: .ready(identity), phone: phone, summary: state.summary,
                                 snapshot: state.snapshot, projection: ProjectionBuilder.build(state, nowMs: nowMs),
                                 recent: recent, revision: state.version, diagnosticCount: events)
        }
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
        }
    }
}
