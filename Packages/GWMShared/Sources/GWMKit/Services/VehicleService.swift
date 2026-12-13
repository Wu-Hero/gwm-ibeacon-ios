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
    private let loginFlow: LoginFlow
    private let list: VehicleListService
    private let status: VehicleStatusService
    private let executor: CommandExecutor
    private let reconciler: CommandReconciler
    private let securityCredential: SecurityCredential
    private let clock: @Sendable () -> Date

    public init(
        layout: StorageLayout, transport: any HTTPTransporting, account: AccountCredentials,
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
        guard !account.appId.isEmpty, !account.noteId.isEmpty, !account.secret32.isEmpty,
              !account.secret36.isEmpty, !account.aesPassword.isEmpty else {
            throw VehicleServiceFailure.missingConfiguration("account")
        }
        let store = SessionStore(layout: layout)
        let lifecycle = SessionIdentityService(store: store, clock: clock)
        let gateway = GatewayClient(transport: transport, credentials: signing, clock: clock)
        let client = AccountGatewayClient(transport: transport, credentials: account, deviceId: { deviceId }, clock: clock)
        let ledger = CommandLedgerStore(layout: layout)
        self.store = store
        self.lifecycle = lifecycle
        self.coordinator = SessionCoordinator(store: store, gateway: gateway, clock: clock)
        self.loginFlow = LoginFlow(
            service: LoginService(client: client), gateway: gateway, store: store,
            identity: lifecycle, deviceId: deviceId, clock: clock
        )
        self.list = VehicleListService(client: client)
        self.status = VehicleStatusService(gateway: gateway)
        self.executor = CommandExecutor(gateway: gateway, gate: CommandGate(), ledgerStore: ledger, clock: clock)
        self.reconciler = CommandReconciler(ledger: ledger, gateway: gateway, clock: clock)
        self.securityCredential = securityCredential
        self.clock = clock
    }

    public func requestCode(phone: String) async throws {
        guard !phone.isEmpty else { throw LoginFailure.invalidCredential("phone") }
        try await loginFlow.service.requestCode(phone: phone)
    }

    public func login(phone: String, code: String, deviceToken: String) async throws -> VehicleChoices {
        let session = try await loginFlow.login(phone: phone, code: code, deviceToken: deviceToken)
        return try await loadVehicles(epoch: session.identityEpoch)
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
        return VehicleChoices(vehicles: vehicles, selected: selected.vehicleIdentity, epoch: selected.identityEpoch)
    }

    public func select(vin: String, from choices: VehicleChoices) async throws -> ProjectionIdentity {
        guard let vin = VehicleIdentity.normalizedVIN(vin), choices.vehicles.contains(where: { $0.vin == vin }) else {
            throw VehicleServiceFailure.vehicleUnavailable
        }
        let selected = try await lifecycle.switchActiveVIN(to: vin, expectedEpoch: choices.epoch)
        guard let identity = selected.vehicleIdentity else { throw VehicleServiceFailure.vehicleRequired }
        return identity
    }

    public func refresh() async throws -> WidgetProjection {
        let identity = try selectedIdentity()
        let current = try await authorized(epoch: identity.identityEpoch)
        guard let vin = identity.vin else { throw VehicleServiceFailure.vehicleRequired }
        let result = try await status.fetchStatus(vin: vin, session: SessionHeaders(accessToken: current.accessToken, vin: vin))
        try Task.checkCancellation()
        guard let snapshot = result.snapshot else { throw VehicleServiceFailure.invalidStatus }
        return try reconciler.observe(snapshot, identity: identity)
    }

    /// If confirmation is due this performs at most one bounded read. It never dispatches a command.
    public func projection() async throws -> WidgetProjection? {
        try await reconciler.read(identity: selectedIdentity())
    }

    /// Create exactly once per user action. Both entry points must reuse this value on redelivery.
    public func operation(
        _ command: VehicleCommand, for identity: ProjectionIdentity, source: CommandLedgerEntry.Source
    ) throws -> VehicleOperation {
        guard try selectedIdentity().matches(identity) else { throw SessionIdentityFailure.stale }
        return VehicleOperation(command: command, identity: identity, source: source, createdAt: clock())
    }

    public func execute(_ operation: VehicleOperation) async throws -> CommandOutcome {
        guard try selectedIdentity().matches(operation.identity) else { throw SessionIdentityFailure.stale }
        guard operation.isCurrent(at: clock()), !Task.isCancelled else { return .init(status: .cancelled) }
        let current = try await authorized(epoch: operation.identity.identityEpoch)
        if RenewalKind.security.needs(current, at: clock()) {
            guard let value = securityCredential(operation.identity), !value.isEmpty else {
                throw VehicleServiceFailure.missingConfiguration("securityCredential")
            }
            try validate(try await coordinator.refreshSecurityTokenIfNeeded(
                securityPwd: value, expectedEpoch: current.identityEpoch
            ))
        }
        return try await executor.execute(operation)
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
              session.deviceId == loginFlow.deviceId else { throw VehicleServiceFailure.credentialUnavailable }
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

    private func authorized(epoch: String?) async throws -> SessionFile {
        guard let epoch, try requireSession().identityEpoch == epoch else { throw SessionIdentityFailure.stale }
        try validate(try await coordinator.refreshAccessTokenIfNeeded(expectedEpoch: epoch))
        try Task.checkCancellation()
        let session = try requireSession()
        guard session.identityEpoch == epoch else { throw SessionIdentityFailure.stale }
        guard (session.accessTokenRemaining(now: clock()) ?? 0) > 0 else { throw VehicleServiceFailure.credentialUnavailable }
        return session
    }
}
