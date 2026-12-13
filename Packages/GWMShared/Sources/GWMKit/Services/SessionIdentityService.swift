import Foundation
import GWMCore

public struct SessionDraft: Sendable, Equatable {
    public var ssoId: String?
    public var phone: String?
    public var accessToken: String
    public var accessTokenExpiresAt: Int64?
    public var ssoToken: String?
    public var ptToken: String?
    public var vin: String?
    public var deviceId: String
    public var deviceToken: String?
    public var gToken: String?
    public var beanId: String?

    public init(
        ssoId: String? = nil, phone: String? = nil, accessToken: String,
        accessTokenExpiresAt: Int64? = nil, ssoToken: String? = nil, ptToken: String? = nil,
        vin: String? = nil, deviceId: String, deviceToken: String? = nil,
        gToken: String? = nil, beanId: String? = nil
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
        self.gToken = gToken
        self.beanId = beanId
    }
}

public enum SessionIdentityFailure: Error, Sendable, Equatable {
    case notSignedIn
    case invalidDraft(String)
    case stale
}

public actor SessionIdentityService {
    private let store: SessionStore
    private let clock: @Sendable () -> Date
    private let newEpoch: @Sendable () -> String

    public init(
        store: SessionStore,
        clock: @escaping @Sendable () -> Date = { Date() },
        epochGenerator: @escaping @Sendable () -> String = { UUID().uuidString }
    ) {
        self.store = store
        self.clock = clock
        self.newEpoch = epochGenerator
    }

    @discardableResult
    func establish(_ draft: SessionDraft, attempt: LoginAttempt) throws -> SessionFile {
        guard !draft.accessToken.isEmpty else { throw SessionIdentityFailure.invalidDraft("accessToken") }
        return try store.db.transaction { files in
            let previous = try files.session()
            guard try files.load(LoginAttempt.self, from: LoginAttempt.file) == attempt,
                  previous?.identityEpoch == attempt.epoch, previous?.sessionRevision == attempt.revision else {
                throw SessionIdentityFailure.stale
            }
            let device = draft.deviceId.isEmpty ? previous?.deviceId ?? "" : draft.deviceId
            guard !device.isEmpty else { throw SessionIdentityFailure.invalidDraft("deviceId") }
            let vin = draft.vin.flatMap(VehicleIdentity.normalizedVIN)
            if draft.vin != nil && vin == nil { throw SessionIdentityFailure.invalidDraft("vin") }
            let session = SessionFile(
                identityEpoch: newEpoch(), sessionRevision: (previous?.sessionRevision ?? 0) + 1,
                ssoId: draft.ssoId, phone: draft.phone, accessToken: draft.accessToken,
                accessTokenExpiresAt: draft.accessTokenExpiresAt ?? JWT.expiration(draft.accessToken).map {
                    Int64($0.timeIntervalSince1970.rounded())
                },
                ssoToken: draft.ssoToken, ptToken: draft.ptToken, deviceToken: draft.deviceToken,
                gToken: draft.gToken, beanId: draft.beanId, deviceId: device, vin: vin,
                updatedAtMs: clock().gwmMilliseconds
            )
            try Task.checkCancellation()
            guard try files.commit(session, replacing: previous, rotate: true) else { throw SessionIdentityFailure.stale }
            return session
        }
    }

    /// Legacy credentials get a new generation. A vehicle-scoped credential without an
    /// owner and any old projections are discarded during the transition.
    func restore() throws -> SessionFile? {
        try store.db.transaction { files in
            guard let current = try files.session(), current.isActive else { return nil }
            let vin = current.vin.flatMap(VehicleIdentity.normalizedVIN)
            if !current.identityEpoch.isEmpty, current.vin == vin { return current }
            return try changeVehicle(vin, current: current, files: files)
        }
    }

    @discardableResult
    func switchActiveVIN(to raw: String?, expectedEpoch: String) throws -> SessionFile {
        let vin = raw.flatMap(VehicleIdentity.normalizedVIN)
        if raw != nil && vin == nil { throw SessionIdentityFailure.invalidDraft("vin") }
        return try store.db.transaction { files in
            try Task.checkCancellation()
            guard let current = try files.session(), current.isActive else { throw SessionIdentityFailure.notSignedIn }
            guard current.identityEpoch == expectedEpoch else { throw SessionIdentityFailure.stale }
            if current.vin == vin { return current }
            return try changeVehicle(vin, current: current, files: files)
        }
    }

    private func changeVehicle(_ vin: String?, current: SessionFile, files: AtomicJSONStore) throws -> SessionFile {
        var updated = current
        updated.identityEpoch = newEpoch()
        updated.sessionRevision += 1
        updated.vin = vin
        updated.securityToken = ""
        updated.securityTokenExpiresAt = nil
        updated.securityRefreshBlockedUntilMs = nil
        updated.updatedAtMs = clock().gwmMilliseconds
        guard try files.commit(updated, replacing: current, rotate: true) else { throw SessionIdentityFailure.stale }
        return updated
    }

    @discardableResult
    public func signOut() throws -> SessionFile {
        try store.db.transaction { files in
            let current = try files.session()
            let pending = FileManager.default.fileExists(atPath: files.layout.url(LoginAttempt.file).path)
            if !pending {
                guard let current else { throw SessionIdentityFailure.notSignedIn }
                if current.status == .signedOut { return current }
            }
            let barrier = SessionFile(
                identityEpoch: newEpoch(), sessionRevision: (current?.sessionRevision ?? 0) + 1,
                status: .signedOut, deviceId: current?.deviceId ?? "", updatedAtMs: clock().gwmMilliseconds
            )
            guard try files.commit(barrier, replacing: current, rotate: true) else { throw SessionIdentityFailure.stale }
            return barrier
        }
    }
}
