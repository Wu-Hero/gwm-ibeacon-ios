import Foundation
import GWMCore

public enum VehicleServiceFailure: Error, Sendable, Equatable {
    case missingConfiguration(String)
    case vehicleRequired
    case vehicleUnavailable
    case credentialUnavailable
    case renewalBlocked(untilMs: Int64)
    case invalidStatus
}

public enum VehicleSession: Sendable, Equatable {
    case signedOut
    case needsVehicle
    case ready(ProjectionIdentity)
}

/// The list carries the generation in which the picker was shown. An old picker
/// must not select a vehicle in a later session, even for the same account.
public struct VehicleChoices: Sendable, Equatable {
    public let vehicles: [VehicleSummary]
    public let selected: ProjectionIdentity?
    let epoch: String
}

/// Shared entry point for the app and the extension. Each process creates its own
/// service with the same storage layout. Transport and configuration are injected.
public struct VehicleService: Sendable {
    public typealias SecurityCredential = @Sendable (ProjectionIdentity) -> String?

    private let store: SessionStore
    private let lifecycle: SessionIdentityService
    private let coordinator: SessionCoordinator
    private let loginFlow: LoginFlow?
    private let list: VehicleListService?
    private let parking: ParkingService
    private let deviceId: String
    private let executor: CommandExecutor
    private let reconciler: CommandReconciler
    private let securityCredential: SecurityCredential
    private let clock: @Sendable () -> Date

    public init(
        layout: StorageLayout, transport: any HTTPTransporting, account: AccountCredentials?,
        signing: SigningCredentials, deviceId: String,
        securityCredential: @escaping SecurityCredential = { _ in nil },
        clock: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        guard !deviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VehicleServiceFailure.missingConfiguration("deviceId")
        }
        guard !signing.appKey.isEmpty, !signing.authSecret.isEmpty else {
            throw VehicleServiceFailure.missingConfiguration("business")
        }
        if let account, account.appId.isEmpty || account.noteId.isEmpty || account.secret32.isEmpty
            || account.secret36.isEmpty || account.aesPassword.isEmpty {
            throw VehicleServiceFailure.missingConfiguration("account")
        }
        let store = SessionStore(layout: layout)
        let lifecycle = SessionIdentityService(store: store, clock: clock)
        let gateway = GatewayClient(transport: transport, credentials: signing, clock: clock)
        let client = account.map {
            AccountGatewayClient(transport: transport, credentials: $0, deviceId: { deviceId }, clock: clock)
        }
        let ledger = CommandLedgerStore(layout: layout)
        self.store = store
        self.lifecycle = lifecycle
        self.coordinator = SessionCoordinator(store: store, gateway: gateway, clock: clock)
        self.deviceId = deviceId
        self.loginFlow = client.map { client in
            LoginFlow(service: LoginService(client: client, layout: layout, clock: clock),
                      gateway: gateway, store: store,
                      identity: lifecycle, deviceId: deviceId, clock: clock)
        }
        self.list = client.map { VehicleListService(client: $0) }
        self.parking = ParkingService(gateway: gateway)
        self.executor = CommandExecutor(gateway: gateway, gate: CommandGate(), ledgerStore: ledger, clock: clock)
        self.reconciler = CommandReconciler(ledger: ledger, gateway: gateway, clock: clock)
        self.securityCredential = securityCredential
        self.clock = clock
    }

    var loginService: LoginService? { loginFlow?.service }

    public func requestCode(phone: String) async throws {
        guard let loginService else { throw VehicleServiceFailure.missingConfiguration("account") }
        try await loginService.requestCode(phone: phone)
    }

    public func login(phone: String, code: String, deviceToken: String) async throws -> VehicleChoices {
        guard let loginFlow else { throw VehicleServiceFailure.missingConfiguration("account") }
        let session = try await loginFlow.login(phone: phone, code: code, deviceToken: deviceToken)
        return try await loadVehicles(epoch: session.identityEpoch)
    }

    func prepareApp() async throws {
        let restored = try await lifecycle.restore()
        if let restored { try validateAccount(restored) }
    }

    public func restore() async throws -> VehicleSession {
        guard let current = try await lifecycle.restore() else { return .signedOut }
        try validateAccount(current)
        guard let identity = current.vehicleIdentity else { return .needsVehicle }
        _ = try await reconciler.read(identity: identity)
        return .ready(identity)
    }

    public func signOut() async throws { _ = try await lifecycle.signOut() }

    /// Re-query without another SMS exchange, including after a failed list request.
    public func loadVehicles() async throws -> VehicleChoices {
        let current = try requireSession()
        return try await loadVehicles(epoch: current.identityEpoch)
    }

    private func loadVehicles(epoch: String) async throws -> VehicleChoices {
        guard let list else { throw VehicleServiceFailure.missingConfiguration("account") }
        let current = try await authorized(epoch: epoch)
        let vehicles = try await list.fetch(context: AccountRequestContext(
            authorization: current.accessToken, ssoId: current.ssoId ?? "",
            gToken: current.gToken ?? "", beanId: current.beanId ?? ""
        ))
        let defaults = vehicles.filter(\.isDefault)
        let choice: String?
        if let active = current.vin, vehicles.contains(where: { $0.vin == active }) {
            choice = active
        } else if vehicles.count == 1 {
            choice = vehicles.first?.vin
        } else {
            choice = defaults.count == 1 ? defaults.first?.vin : nil
        }
        let selected = try await lifecycle.switchActiveVIN(to: choice, expectedEpoch: epoch)
        if let identity = selected.vehicleIdentity { try remember(identity, in: vehicles) }
        return VehicleChoices(vehicles: vehicles, selected: selected.vehicleIdentity, epoch: selected.identityEpoch)
    }

    public func select(vin: String, from choices: VehicleChoices) async throws -> ProjectionIdentity {
        guard let vin = VehicleIdentity.normalizedVIN(vin), choices.vehicles.contains(where: { $0.vin == vin }) else {
            throw VehicleServiceFailure.vehicleUnavailable
        }
        let selected = try await lifecycle.switchActiveVIN(to: vin, expectedEpoch: choices.epoch)
        guard let identity = selected.vehicleIdentity else { throw VehicleServiceFailure.vehicleRequired }
        try remember(identity, in: choices.vehicles)
        return identity
    }

    private func remember(_ identity: ProjectionIdentity, in vehicles: [VehicleSummary]) throws {
        guard var summary = vehicles.first(where: { $0.vin == identity.vin }) else { return }
        summary.bleMacAddress = nil
        try reconciler.ledger.update(identity: identity, nowMs: clock().gwmMilliseconds) { state, _ in
            state.summary = summary
        }
    }

    public func refresh() async throws -> WidgetProjection {
        try await refresh(for: selectedIdentity())
    }

    func refresh(for identity: ProjectionIdentity) async throws -> WidgetProjection {
        let result = try await refreshStatus(for: identity, trigger: .manual, previous: nil)
        return try result.value()
    }

    func refreshStatus(for identity: ProjectionIdentity, trigger: StatusTrigger,
                       previous: StatusReport?) async throws -> StatusReadResult {
        do {
            _ = try await authorized(epoch: identity.identityEpoch)
        } catch {
            try Task.checkCancellation()
            if error is CancellationError || (error as? SessionIdentityFailure) == .stale { throw error }
            let state = try? reconciler.ledger.load()
            let platform = StatusDiagnostics.Platform(state?.identity == identity ? state?.summary : nil)
            let report = StatusReport(error: error, platform: platform, interface: .statusAuthorization)
            reconciler.ledger.log(report, trigger: trigger, nowMs: clock().gwmMilliseconds)
            return .init(projection: nil, report: report, failure: error)
        }
        return try await reconciler.readStatus(identity: identity, trigger: trigger, previous: previous)
    }

    /// One bounded readback used by a beacon exit while the lock resource is still unsettled.
    /// It never dispatches a command and never extends the caller's deadline.
    func confirmBeaconReadback(for identity: ProjectionIdentity, deadlineMs: Int64) async throws {
        guard try selectedIdentity().matches(identity) else { throw SessionIdentityFailure.stale }
        _ = try await authorized(epoch: identity.identityEpoch, deadlineMs: deadlineMs)
        let result = try await reconciler.readStatus(
            identity: identity, trigger: .manual, previous: nil, deadlineMs: deadlineMs
        )
        if let failure = result.failure { throw failure }
    }
    /// Records the ledger's confirmation deadline for a beacon operation, when it exists.
    func beaconConfirmDueAtMs(identity: ProjectionIdentity, entryID: String) -> Int64? {
        guard let ledger = try? reconciler.ledger.load(), ledger.identity == identity else { return nil }
        return ledger.entries.first { $0.id == entryID }?.confirmDueAtMs
    }

    /// A real timeline may use an existing query authorization. Never renew or prepare control access here.
    func refreshTimelineIfNeeded(deadlineMs: Int64) async throws {
        guard let session = try store.load(), let identity = session.vehicleIdentity else { return }
        try validateAccount(session)
        do {
            _ = try await reconciler.readStatus(identity: identity, trigger: .widgetTimeline, deadlineMs: deadlineMs)
        } catch SessionIdentityFailure.stale {
            // The provider will read the new owner under lock, never return the pre-request card.
            return
        }
    }

    /// Read only on demand. A picker change or sign-out invalidates even an in-flight response.
    public func parkingInfo(for identity: ProjectionIdentity) async throws -> ParkingInfo {
        try Task.checkCancellation()
        guard try selectedIdentity().matches(identity) else { throw SessionIdentityFailure.stale }
        let session = try await authorized(epoch: identity.identityEpoch)
        guard session.vehicleIdentity?.matches(identity) == true, let vin = identity.vin else {
            throw SessionIdentityFailure.stale
        }
        let info = try await parking.fetch(vin: vin, accessToken: session.accessToken)
        try Task.checkCancellation()
        guard try selectedIdentity().matches(identity) else { throw SessionIdentityFailure.stale }
        return info
    }

    /// If confirmation is due this performs at most one bounded read. It never dispatches a command.
    public func projection() async throws -> WidgetProjection? {
        try await projection(for: selectedIdentity())
    }

    func projection(for identity: ProjectionIdentity) async throws -> WidgetProjection? {
        guard try selectedIdentity().matches(identity) else { throw SessionIdentityFailure.stale }
        return try await reconciler.read(identity: identity)
    }

    /// Create exactly once per user action. Both entry points must reuse this value on redelivery.
    public func operation(
        _ command: VehicleCommand, for identity: ProjectionIdentity, source: CommandLedgerEntry.Source
    ) throws -> VehicleOperation {
        try operation(command, for: identity, source: source, started: clock(), id: UUID(), binding: nil)
    }

    func operation(_ command: VehicleCommand, for identity: ProjectionIdentity, source: CommandLedgerEntry.Source,
                   started: Date, id: UUID, binding: String?) throws -> VehicleOperation {
        guard try selectedIdentity().matches(identity) else { throw SessionIdentityFailure.stale }
        return VehicleOperation(command: command, identity: identity, source: source, createdAt: started,
                                id: id, observationBinding: binding)
    }

    public func execute(_ operation: VehicleOperation,
                        onAdmitted: (@Sendable () -> Void)? = nil) async throws -> CommandOutcome {
        guard try selectedIdentity().matches(operation.identity) else { throw SessionIdentityFailure.stale }
        guard operation.isCurrent(at: clock()), !Task.isCancelled else { return .init(status: .cancelled) }
        do {
            try await prepareCredentials(for: operation)
        } catch is CancellationError {
            return .init(status: .cancelled)
        }
        guard operation.isCurrent(at: clock()), !Task.isCancelled else { return .init(status: .cancelled) }
        return try await executor.execute(operation, onAdmitted: onAdmitted)
    }

    private func prepareCredentials(for operation: VehicleOperation) async throws {
        let current = try await authorized(epoch: operation.identity.identityEpoch, deadlineMs: operation.deadlineMs)
        if RenewalKind.security.needs(current, at: clock()) {
            guard let value = securityCredential(operation.identity), !value.isEmpty else {
                throw VehicleServiceFailure.missingConfiguration("securityCredential")
            }
            try validate(try await coordinator.refreshSecurityTokenIfNeeded(
                securityPwd: value, expectedEpoch: current.identityEpoch, deadlineMs: operation.deadlineMs
            ))
        }
    }

    private func validate(_ outcome: SessionRefreshOutcome) throws {
        switch outcome {
        case .stale: throw SessionIdentityFailure.stale
        case let .blocked(until): throw VehicleServiceFailure.renewalBlocked(untilMs: until)
        case .notNeeded, .refreshed: break
        }
    }

    private func validateAccount(_ session: SessionFile) throws {
        guard session.isActive, !session.identityEpoch.isEmpty, session.ssoId?.isEmpty == false,
              session.deviceId == deviceId else { throw VehicleServiceFailure.credentialUnavailable }
    }

    private func requireSession() throws -> SessionFile {
        guard let session = try store.load(), session.isActive else { throw SessionIdentityFailure.notSignedIn }
        try validateAccount(session)
        return session
    }

    private func selectedIdentity() throws -> ProjectionIdentity {
        guard let identity = try requireSession().vehicleIdentity else { throw VehicleServiceFailure.vehicleRequired }
        return identity
    }

    private func authorized(epoch: String?, deadlineMs: Int64? = nil) async throws -> SessionFile {
        guard let epoch, try requireSession().identityEpoch == epoch else { throw SessionIdentityFailure.stale }
        try validate(try await coordinator.refreshAccessTokenIfNeeded(expectedEpoch: epoch, deadlineMs: deadlineMs))
        try Task.checkCancellation()
        let session = try requireSession()
        guard session.identityEpoch == epoch else { throw SessionIdentityFailure.stale }
        guard (session.accessTokenRemaining(now: clock()) ?? 0) > 0 else { throw VehicleServiceFailure.credentialUnavailable }
        return session
    }
}
