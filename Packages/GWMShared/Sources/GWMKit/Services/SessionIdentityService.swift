import Foundation
import GWMCore

/// The account-level facts a login produces. Vehicle-scoped state is not part
/// of it: `securityToken` is fetched on demand by `SessionCoordinator`.
public struct SessionDraft: Sendable, Equatable {
    public var ssoId: String?
    public var phone: String?
    public var accessToken: String
    /// Seconds since the epoch; derived from the JWT `exp` when omitted.
    public var accessTokenExpiresAt: Int64?
    public var ssoToken: String?
    public var ptToken: String?
    public var vin: String?
    public var deviceId: String
    public var deviceToken: String?

    public init(
        ssoId: String? = nil,
        phone: String? = nil,
        accessToken: String,
        accessTokenExpiresAt: Int64? = nil,
        ssoToken: String? = nil,
        ptToken: String? = nil,
        vin: String? = nil,
        deviceId: String,
        deviceToken: String? = nil
    ) {
        self.ssoId = ssoId
        self.phone = phone
        self.accessToken = accessToken
        self.accessTokenExpiresAt = accessTokenExpiresAt
        self.ssoToken = ssoToken
        self.ptToken = ptToken
        self.vin = vin
        self.deviceId = deviceId
        self.deviceToken = deviceToken
    }
}

public enum SessionIdentityFailure: Error, Sendable, Equatable {
    case notSignedIn
    case invalidDraft(String)
}

/// Owns the identity lifecycle: login, active-VIN change and the logout
/// barrier. Every transition mints a new `identityEpoch`, so a late writer from
/// the previous generation is always rejected (§5.3).
public actor SessionIdentityService {
    private let store: SessionStore
    private let projectionStore: ProjectionStore?
    private let clock: @Sendable () -> Date
    private let newEpoch: @Sendable () -> String

    public init(
        store: SessionStore,
        projectionStore: ProjectionStore? = nil,
        clock: @escaping @Sendable () -> Date = { Date() },
        epochGenerator: @escaping @Sendable () -> String = { UUID().uuidString }
    ) {
        self.store = store
        self.projectionStore = projectionStore
        self.clock = clock
        self.newEpoch = epochGenerator
    }

    /// A login always starts a new generation, including a repeat login of the
    /// same account and an A → B → A switch.
    @discardableResult
    public func establish(_ draft: SessionDraft) throws -> SessionFile {
        guard !draft.accessToken.isEmpty else {
            throw SessionIdentityFailure.invalidDraft("accessToken")
        }
        let existing = try store.load()
        let deviceId = draft.deviceId.isEmpty ? (existing?.deviceId ?? "") : draft.deviceId
        guard !deviceId.isEmpty else {
            throw SessionIdentityFailure.invalidDraft("deviceId")
        }
        let now = clock()
        let session = SessionFile(
            identityEpoch: newEpoch(),
            sessionRevision: (existing?.sessionRevision ?? 0) + 1,
            status: .active,
            ssoId: draft.ssoId,
            phone: draft.phone,
            accessToken: draft.accessToken,
            accessTokenExpiresAt: draft.accessTokenExpiresAt
                ?? Self.expirySeconds(of: draft.accessToken),
            securityToken: "",
            securityTokenExpiresAt: nil,
            ssoToken: draft.ssoToken,
            ptToken: draft.ptToken,
            deviceToken: draft.deviceToken,
            deviceId: deviceId,
            vin: draft.vin,
            updatedAtMs: Self.milliseconds(now)
        )
        try store.save(session)
        return session
    }

    /// Changing the active vehicle also starts a new generation and drops the
    /// vehicle-scoped cache; the account is untouched. Selecting the same VIN
    /// is a no-op so a picker refresh does not churn the generation.
    @discardableResult
    public func switchActiveVIN(to vin: String) throws -> SessionFile {
        guard let current = try store.load(), current.status == .active else {
            throw SessionIdentityFailure.notSignedIn
        }
        guard current.vin != vin else { return current }

        var updated = current
        updated.identityEpoch = newEpoch()
        updated.sessionRevision = current.sessionRevision + 1
        updated.vin = vin
        updated.updatedAtMs = Self.milliseconds(clock())
        try store.save(updated)
        try? projectionStore?.clear()
        return updated
    }

    /// Writes the `signedOut` barrier with a new generation and no credentials.
    /// The write happens first: if it throws, the caller must not report the
    /// logout as persisted.
    @discardableResult
    public func signOut() throws -> SessionFile {
        guard let current = try store.load() else {
            throw SessionIdentityFailure.notSignedIn
        }
        guard current.status == .active else { return current }

        var barrier = current
        barrier.identityEpoch = newEpoch()
        barrier.sessionRevision = current.sessionRevision + 1
        barrier.status = .signedOut
        barrier.ssoId = nil
        barrier.phone = nil
        barrier.accessToken = ""
        barrier.accessTokenExpiresAt = nil
        barrier.securityToken = ""
        barrier.securityTokenExpiresAt = nil
        barrier.ssoToken = nil
        barrier.ptToken = nil
        barrier.vin = nil
        barrier.accessRefreshBlockedUntilMs = nil
        barrier.securityRefreshBlockedUntilMs = nil
        barrier.updatedAtMs = Self.milliseconds(clock())
        try store.save(barrier)
        try? projectionStore?.clear()
        return barrier
    }

    private static func expirySeconds(of token: String) -> Int64? {
        guard let expiration = JWT.expiration(token) else { return nil }
        return Int64(expiration.timeIntervalSince1970.rounded())
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
}
