import Foundation
import GWMCore

public enum SessionRefreshOutcome: Sendable, Equatable {
    case notNeeded
    case refreshed(revision: Int)
    case stale
    case blocked(untilMs: Int64)
}

public enum SessionRefreshFailure: Error, Sendable, Equatable {
    case notSignedIn
    case missingCredential(String)
    case rejected(code: String, message: String?)
    case retryable(backoffUntilMs: Int64, reason: String)
    case renewalBusy
}

/// The first exchange and later renewals use the same endpoint and rotation rules.
struct AccessGrant: Sendable {
    enum GTokenObservation: Sendable {
        case missing
        case nonEmpty(String)
    }

    let token: String
    let expires: Int64
    let ssoToken: String
    let ptToken: String?
    let gTokenObservation: GTokenObservation

    static func exchange(
        gateway: GatewayClient, deviceId: String, phone: String, ssoId: String,
        ssoToken: String, ptToken: String?, headers: SessionHeaders, now: Date, timeout: TimeInterval? = nil
    ) async throws -> AccessGrant {
        let request = try SessionEndpoints.accessToken(
            deviceId: deviceId, phone: phone, ssoId: ssoId, ssoToken: ssoToken
        )
        let response = try await gateway.send(request, session: headers, timeout: timeout)
        let data = response.decodedData?.objectValue
        guard let token = data?["accessToken"]?.stringValue, !token.isEmpty else {
            throw GatewayFailure.invalidEnvelope
        }
        let rotatedSSO = data?["ssoToken"]?.stringValue ?? ""
        let rotatedPT = data?["ptToken"]?.stringValue ?? ""
        let gTokenObservation: GTokenObservation
        if let raw = data?["gToken"], let text = raw.stringValue,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            gTokenObservation = .nonEmpty(text)
        } else {
            gTokenObservation = .missing
        }
        let expiry = JWT.expiration(token) ?? now.addingTimeInterval(7 * 24 * 3600)
        guard expiry > now else { throw GatewayFailure.invalidEnvelope }
        return AccessGrant(
            token: token, expires: Int64(expiry.timeIntervalSince1970.rounded()),
            ssoToken: rotatedSSO.isEmpty ? ssoToken : rotatedSSO,
            ptToken: rotatedPT.isEmpty ? ptToken : rotatedPT,
            gTokenObservation: gTokenObservation
        )
    }
}

enum RenewalKind: String, Sendable {
    case access, security
    var file: String { ".renew-" + rawValue + ".json" }

    func needs(_ session: SessionFile, at now: Date) -> Bool {
        switch self {
        case .access:
            session.accessToken.isEmpty || session.accessTokenExpiresAt == nil || session.shouldRefreshAccessToken(now: now)
        case .security:
            session.securityToken.isEmpty || session.securityTokenExpiresAt == nil || session.shouldRefreshSecurityToken(now: now)
        }
    }

    func blocked(_ session: SessionFile) -> Int64? {
        self == .access ? session.accessRefreshBlockedUntilMs : session.securityRefreshBlockedUntilMs
    }
}

struct RenewalLease: Sendable, Equatable, Codable {
    let owner: UUID
    let epoch: String
    let expiresAtMs: Int64
}

public actor SessionCoordinator {
    public static let failureBackoffMs: Int64 = 6 * 60 * 60 * 1000
    private let store: SessionStore
    private let gateway: GatewayClient
    private let clock: @Sendable () -> Date

    public init(store: SessionStore, gateway: GatewayClient, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.gateway = gateway
        self.clock = clock
    }

    public func currentSession() throws -> SessionFile? { try store.load() }

    public func refreshSecurityTokenIfNeeded(
        securityPwd: String, expectedEpoch: String? = nil, deadlineMs: Int64? = nil
    ) async throws -> SessionRefreshOutcome {
        try await renew(.security, password: securityPwd, expectedEpoch: expectedEpoch, deadlineMs: deadlineMs)
    }

    public func refreshAccessTokenIfNeeded(expectedEpoch: String? = nil, deadlineMs: Int64? = nil) async throws -> SessionRefreshOutcome {
        try await renew(.access, password: nil, expectedEpoch: expectedEpoch, deadlineMs: deadlineMs)
    }

    private enum Admission {
        case done(SessionRefreshOutcome)
        case wait
        case owner(SessionFile, RenewalLease)
    }

    private enum Change {
        case access(AccessGrant)
        case security(String, Int64)
        case backoff(Int64)
    }

    /// A lease is per epoch and token kind. Both another actor and another process
    /// must re-read the committed result before they can claim the next request.
    private func remaining(_ deadlineMs: Int64?) throws -> TimeInterval? {
        guard let deadlineMs else { return nil }
        let now = clock().gwmMilliseconds
        guard deadlineMs > now else { throw CancellationError() }
        return min(8, Double(deadlineMs - now) / 1_000)
    }

    private func renew(_ kind: RenewalKind, password: String?, expectedEpoch: String?, deadlineMs: Int64?) async throws -> SessionRefreshOutcome {
        guard let initial = try store.load(), initial.status == .active else { throw SessionRefreshFailure.notSignedIn }
        let epoch = expectedEpoch ?? initial.identityEpoch
        guard !epoch.isEmpty, initial.identityEpoch == epoch else { return .stale }
        for _ in 0..<640 {
            try Task.checkCancellation()
            _ = try remaining(deadlineMs)
            let admission: Admission = try store.db.transaction { files in
                guard let session = try files.session(), session.status == .active,
                      session.identityEpoch == epoch else { return .done(.stale) }
                let now = clock()
                guard kind.needs(session, at: now) else { return .done(.notNeeded) }
                if let until = kind.blocked(session), now.gwmMilliseconds < until {
                    return .done(.blocked(untilMs: until))
                }
                if let lease = try files.load(RenewalLease.self, from: kind.file),
                   lease.epoch == epoch, lease.expiresAtMs > now.gwmMilliseconds { return .wait }
                let lease = RenewalLease(owner: UUID(), epoch: epoch, expiresAtMs: now.gwmMilliseconds + 30_000)
                try files.save(lease, to: kind.file)
                return .owner(session, lease)
            }
            switch admission {
            case let .done(result): return result
            case .wait:
                let pause = min(0.05, try remaining(deadlineMs) ?? 0.05)
                try await Task.sleep(for: .seconds(pause))
            case let .owner(session, lease):
                defer { release(kind, lease) }
                return try await perform(kind, session: session, lease: lease, password: password, deadlineMs: deadlineMs)
            }
        }
        throw SessionRefreshFailure.renewalBusy
    }

    private func release(_ kind: RenewalKind, _ lease: RenewalLease) {
        try? store.db.transaction { files in
            if try files.load(RenewalLease.self, from: kind.file) == lease { try files.remove(kind.file) }
        }
    }

    private func perform(
        _ kind: RenewalKind, session: SessionFile, lease: RenewalLease, password: String?, deadlineMs: Int64?
    ) async throws -> SessionRefreshOutcome {
        let headers = SessionHeaders(accessToken: session.accessToken.isEmpty ? nil : session.accessToken, vin: session.vin)
        let change: Change
        do {
            try Task.checkCancellation()
            switch kind {
            case .security:
                guard let password, !password.isEmpty else { throw SessionRefreshFailure.missingCredential("securityPwd") }
                let request = try SessionEndpoints.securityToken(securityPwd: password)
                let response = try await gateway.send(request, session: headers, timeout: remaining(deadlineMs))
                guard let token = response.data?.stringValue, !token.isEmpty else { throw GatewayFailure.invalidEnvelope }
                let now = clock()
                let expiry = JWT.expiration(token) ?? now.addingTimeInterval(30 * 24 * 3600)
                guard expiry > now else { throw GatewayFailure.invalidEnvelope }
                change = .security(token, Int64(expiry.timeIntervalSince1970.rounded()))
            case .access:
                guard let id = session.ssoId, !id.isEmpty else { throw SessionRefreshFailure.missingCredential("ssoId") }
                guard let phone = session.phone, !phone.isEmpty else { throw SessionRefreshFailure.missingCredential("phone") }
                guard let sso = session.ssoToken, !sso.isEmpty else { throw SessionRefreshFailure.missingCredential("ssoToken") }
                guard !session.deviceId.isEmpty else { throw SessionRefreshFailure.missingCredential("deviceId") }
                change = .access(try await AccessGrant.exchange(
                    gateway: gateway, deviceId: session.deviceId, phone: phone, ssoId: id,
                    ssoToken: sso, ptToken: session.ptToken, headers: headers, now: clock(), timeout: remaining(deadlineMs)
                ))
            }
        } catch let failure as GatewayFailure {
            if failure == .transport(.cancelled) || Task.isCancelled { throw CancellationError() }
            _ = try remaining(deadlineMs)
            let until = clock().gwmMilliseconds + Self.failureBackoffMs
            guard try commit(.backoff(until), kind: kind, lease: lease, base: session) != nil else { return .stale }
            if case let .business(code, message) = failure,
               (kind == .access && ["401", "UNAUTHORIZED"].contains(code)) ||
               (kind == .security && ["551021", "551101"].contains(code)) {
                throw SessionRefreshFailure.rejected(code: code, message: message)
            }
            throw SessionRefreshFailure.retryable(backoffUntilMs: until, reason: failure.diagnosticName)
        }
        _ = try remaining(deadlineMs)
        guard let revision = try commit(change, kind: kind, lease: lease, base: session) else { return .stale }
        if kind == .access, case let .access(grant) = change {
            recordGTokenObservation(grant.gTokenObservation)
        }
        return .refreshed(revision: revision)
    }

    /// Observation only: reads the current gToken to label the log, never writes it.
    private func recordGTokenObservation(_ observation: AccessGrant.GTokenObservation) {
        let current = try? store.load()
        let outcome: String
        switch observation {
        case .missing:
            outcome = "missing"
        case let .nonEmpty(text):
            outcome = text == current?.gToken ? "same" : "changed"
        }
        let log = DiagnosticsLog(layout: store.db.layout, now: clock)
        try? log.append(DiagnosticEvent(ts: clock().gwmMilliseconds, kind: "checkinRenewal",
                                        source: "access", outcome: outcome))
    }

    /// Merge only our token's fields. The other token may have advanced the revision
    /// while the network was running. Ownership and the original token must still match.
    private func commit(_ change: Change, kind: RenewalKind, lease: RenewalLease, base: SessionFile) throws -> Int? {
        try store.db.transaction { files in
            let now = clock()
            guard let current = try files.session(), current.status == .active,
                  current.identityEpoch == base.identityEpoch, current.sessionRevision >= base.sessionRevision,
                  current.ssoId == base.ssoId, current.vin == base.vin,
                  try files.load(RenewalLease.self, from: kind.file) == lease,
                  now.gwmMilliseconds < lease.expiresAtMs,
                  kind.blocked(current) == kind.blocked(base) else { return nil }
            switch kind {
            case .access:
                guard current.accessToken == base.accessToken, current.ssoToken == base.ssoToken else { return nil }
            case .security:
                guard current.securityToken == base.securityToken else { return nil }
            }
            var updated = current
            switch change {
            case let .access(grant):
                updated.accessToken = grant.token
                updated.accessTokenExpiresAt = grant.expires
                updated.accessTokenIssuedAt = now.gwmMilliseconds / 1000
                updated.ssoToken = grant.ssoToken
                updated.ptToken = grant.ptToken
                updated.accessRefreshBlockedUntilMs = nil
            case let .security(token, expiration):
                updated.securityToken = token
                updated.securityTokenExpiresAt = expiration
                updated.securityRefreshBlockedUntilMs = nil
            case let .backoff(until):
                if kind == .access { updated.accessRefreshBlockedUntilMs = until }
                else { updated.securityRefreshBlockedUntilMs = until }
            }
            updated.updatedAtMs = now.gwmMilliseconds
            updated.sessionRevision += 1
            guard try files.commit(updated, replacing: current, rotate: false) else { return nil }
            return updated.sessionRevision
        }
    }
}

extension GatewayFailure {
    var diagnosticName: String {
        switch self {
        case .invalidURL: "invalidURL"
        case .invalidBodyEncoding: "invalidBodyEncoding"
        case .transport: "transport"
        case let .httpStatus(status): "httpStatus(\(status))"
        case .invalidEnvelope: "invalidEnvelope"
        case let .business(code, _): "business(\(code))"
        }
    }
}
