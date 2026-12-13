import Foundation
import GWMCore

public enum SessionRefreshOutcome: Sendable, Equatable {
    case notNeeded
    case refreshed(revision: Int)
    /// The session changed under us (logout, account switch or another writer).
    /// Nothing was written.
    case stale
    /// A previous failure is still inside its minimum six-hour spacing.
    case blocked(untilMs: Int64)
}

public enum SessionRefreshFailure: Error, Sendable, Equatable {
    case notSignedIn
    /// The refresh cannot even be attempted: a token needed by the body is absent.
    case missingCredential(String)
    /// Credential rejection (for example `551021` / `551101`); do not retry.
    case rejected(code: String, message: String?)
    /// Network, HTTP or envelope failure; the backoff has already been recorded.
    case retryable(backoffUntilMs: Int64, reason: String)
}

/// Owns renewal of both tokens. It reads and conditionally commits through the
/// shared store, never writes files directly, and re-checks the identity
/// generation before committing a refreshed token (§5.2, §5.3).
public actor SessionCoordinator {
    /// §7.4: a failed renewal may not be retried for at least six hours.
    public static let failureBackoffMs: Int64 = 6 * 60 * 60 * 1000

    private let store: SessionStore
    private let gateway: GatewayClient
    private let clock: @Sendable () -> Date
    private var securityTask: Task<SessionRefreshOutcome, any Error>?
    private var accessTask: Task<SessionRefreshOutcome, any Error>?

    public init(
        store: SessionStore,
        gateway: GatewayClient,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.gateway = gateway
        self.clock = clock
    }

    public func currentSession() throws -> SessionFile? {
        try store.load()
    }

    /// Single-flight within this process: concurrent callers share one request.
    public func refreshSecurityTokenIfNeeded(securityPwd: String) async throws -> SessionRefreshOutcome {
        if let inFlight = securityTask { return try await inFlight.value }
        let task = Task { try await self.performSecurityRefresh(securityPwd: securityPwd) }
        securityTask = task
        defer { securityTask = nil }
        return try await task.value
    }

    public func refreshAccessTokenIfNeeded() async throws -> SessionRefreshOutcome {
        if let inFlight = accessTask { return try await inFlight.value }
        let task = Task { try await self.performAccessRefresh() }
        accessTask = task
        defer { accessTask = nil }
        return try await task.value
    }

    private func performSecurityRefresh(securityPwd: String) async throws -> SessionRefreshOutcome {
        guard let session = try store.load(), session.status == .active else {
            throw SessionRefreshFailure.notSignedIn
        }
        let now = clock()
        guard Self.securityNeedsRefresh(session, now: now) else { return .notNeeded }
        let nowMs = Self.milliseconds(now)
        if let blocked = session.securityRefreshBlockedUntilMs, nowMs < blocked {
            return .blocked(untilMs: blocked)
        }

        do {
            let request = try SessionEndpoints.securityToken(securityPwd: securityPwd)
            let response = try await gateway.send(request, session: headers(for: session))
            guard let token = Self.tokenValue(response.data), !token.isEmpty else {
                throw GatewayFailure.invalidEnvelope
            }
            var updated = session
            updated.securityToken = token
            updated.securityTokenExpiresAt = Self.expirySeconds(
                token,
                fallbackSeconds: 30 * 24 * 3600,
                now: now
            )
            updated.securityRefreshBlockedUntilMs = nil
            updated.sessionRevision = session.sessionRevision + 1
            updated.updatedAtMs = nowMs
            let committed = try store.save(
                updated,
                expectedEpoch: session.identityEpoch,
                expectedRevision: session.sessionRevision
            )
            return committed ? .refreshed(revision: updated.sessionRevision) : .stale
        } catch let failure as GatewayFailure {
            if case let .business(code, message) = failure, code == "551021" || code == "551101" {
                persistBackoff(session, blockAccess: false, nowMs: nowMs)
                throw SessionRefreshFailure.rejected(code: code, message: message)
            }
            persistBackoff(session, blockAccess: false, nowMs: nowMs)
            throw SessionRefreshFailure.retryable(
                backoffUntilMs: nowMs + Self.failureBackoffMs,
                reason: Self.describe(failure)
            )
        }
    }

    private func performAccessRefresh() async throws -> SessionRefreshOutcome {
        guard let session = try store.load(), session.status == .active else {
            throw SessionRefreshFailure.notSignedIn
        }
        let now = clock()
        guard Self.accessNeedsRefresh(session, now: now) else { return .notNeeded }
        let nowMs = Self.milliseconds(now)
        if let blocked = session.accessRefreshBlockedUntilMs, nowMs < blocked {
            return .blocked(untilMs: blocked)
        }
        guard let ssoId = session.ssoId, !ssoId.isEmpty else {
            throw SessionRefreshFailure.missingCredential("ssoId")
        }
        guard let phone = session.phone, !phone.isEmpty else {
            throw SessionRefreshFailure.missingCredential("phone")
        }
        guard let ssoToken = session.ssoToken, !ssoToken.isEmpty else {
            throw SessionRefreshFailure.missingCredential("ssoToken")
        }

        do {
            let request = try SessionEndpoints.accessToken(
                deviceId: session.deviceId,
                phone: phone,
                ssoId: ssoId,
                ssoToken: ssoToken
            )
            let response = try await gateway.send(request, session: headers(for: session))
            let data = response.decodedData?.objectValue
            guard let accessToken = data?["accessToken"]?.stringValue, !accessToken.isEmpty else {
                throw GatewayFailure.invalidEnvelope
            }
            var updated = session
            updated.accessToken = accessToken
            updated.accessTokenExpiresAt = Self.expirySeconds(
                accessToken,
                fallbackSeconds: 7 * 24 * 3600,
                now: now
            )
            if let rotated = data?["ssoToken"]?.stringValue, !rotated.isEmpty {
                updated.ssoToken = rotated
            }
            if let rotated = data?["ptToken"]?.stringValue, !rotated.isEmpty {
                updated.ptToken = rotated
            }
            updated.accessRefreshBlockedUntilMs = nil
            updated.sessionRevision = session.sessionRevision + 1
            updated.updatedAtMs = nowMs
            let committed = try store.save(
                updated,
                expectedEpoch: session.identityEpoch,
                expectedRevision: session.sessionRevision
            )
            return committed ? .refreshed(revision: updated.sessionRevision) : .stale
        } catch let failure as GatewayFailure {
            if case let .business(code, message) = failure,
               code == "401" || code == "UNAUTHORIZED" {
                persistBackoff(session, blockAccess: true, nowMs: nowMs)
                throw SessionRefreshFailure.rejected(code: code, message: message)
            }
            persistBackoff(session, blockAccess: true, nowMs: nowMs)
            throw SessionRefreshFailure.retryable(
                backoffUntilMs: nowMs + Self.failureBackoffMs,
                reason: Self.describe(failure)
            )
        }
    }

    /// Records the minimum spacing after a failure. It keeps the same revision
    /// and identity, so a concurrent newer session simply wins (the write is
    /// rejected as stale) instead of being overwritten.
    private func persistBackoff(_ session: SessionFile, blockAccess: Bool, nowMs: Int64) {
        var updated = session
        if blockAccess {
            updated.accessRefreshBlockedUntilMs = nowMs + Self.failureBackoffMs
        } else {
            updated.securityRefreshBlockedUntilMs = nowMs + Self.failureBackoffMs
        }
        _ = try? store.save(
            updated,
            expectedEpoch: session.identityEpoch,
            expectedRevision: session.sessionRevision
        )
    }

    private func headers(for session: SessionFile) -> SessionHeaders {
        SessionHeaders(
            accessToken: session.accessToken.isEmpty ? nil : session.accessToken,
            tokenId: nil,
            vin: session.vin,
            securityToken: nil
        )
    }

    /// A missing token or missing expiry means "must fetch": otherwise a fresh
    /// login, which has no securityToken yet, would never obtain one.
    private static func securityNeedsRefresh(_ session: SessionFile, now: Date) -> Bool {
        if session.securityToken.isEmpty || session.securityTokenExpiresAt == nil { return true }
        return session.shouldRefreshSecurityToken(now: now)
    }

    private static func accessNeedsRefresh(_ session: SessionFile, now: Date) -> Bool {
        if session.accessToken.isEmpty || session.accessTokenExpiresAt == nil { return true }
        return session.shouldRefreshAccessToken(now: now)
    }

    private static func tokenValue(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        if let text = value.stringValue { return text }
        return value.decodedJSONValue?.stringValue
    }

    /// Expiry is stored in **seconds**, matching the JWT `exp` claim it is
    /// derived from; `updatedAtMs` stays in milliseconds (§7.6 requires explicit
    /// units, and `SessionFile` documents them per field).
    private static func expirySeconds(_ token: String, fallbackSeconds: TimeInterval, now: Date) -> Int64 {
        if let expiration = JWT.expiration(token) {
            return Int64(expiration.timeIntervalSince1970.rounded())
        }
        return Int64(now.addingTimeInterval(fallbackSeconds).timeIntervalSince1970.rounded())
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func describe(_ failure: GatewayFailure) -> String {
        switch failure {
        case .invalidURL: "invalidURL"
        case .invalidBodyEncoding: "invalidBodyEncoding"
        case .transport: "transport"
        case let .httpStatus(status): "httpStatus(\(status))"
        case .invalidEnvelope: "invalidEnvelope"
        case let .business(code, _): "business(\(code))"
        }
    }
}
