import Foundation
import GWMCore

/// Account authentication is provisional until the business exchange succeeds.
/// A newer attempt, vehicle change or sign-out invalidates the original ticket.
struct LoginFlow: Sendable {
    let service: LoginService
    let gateway: GatewayClient
    let store: SessionStore
    let identity: SessionIdentityService
    let deviceId: String
    let clock: @Sendable () -> Date

    func login(phone: String, code: String, deviceToken: String) async throws -> SessionFile {
        guard !phone.isEmpty, !code.isEmpty, !deviceToken.isEmpty else {
            throw LoginFailure.invalidCredential("login")
        }
        let attempt = try store.beginLogin()
        defer { try? store.finishLogin(attempt) }
        let account = try await service.login(phone: phone, code: code, deviceToken: deviceToken)
        try Task.checkCancellation()
        try store.db.transaction { files in
            guard try files.load(LoginAttempt.self, from: LoginAttempt.file) == attempt else {
                throw SessionIdentityFailure.stale
            }
        }
        let grant = try await AccessGrant.exchange(
            gateway: gateway, deviceId: deviceId, phone: phone, ssoId: account.ssoId,
            ssoToken: account.ssoToken, ptToken: account.ptToken, headers: SessionHeaders(), now: clock()
        )
        try Task.checkCancellation()
        guard grant.expires > clock().gwmMilliseconds / 1000 else { throw LoginFailure.invalidCredential("expiry") }
        let draft = SessionDraft(
            ssoId: account.ssoId, phone: phone, accessToken: grant.token, accessTokenExpiresAt: grant.expires,
            ssoToken: grant.ssoToken, ptToken: grant.ptToken, deviceId: deviceId, deviceToken: deviceToken,
            gToken: account.gToken, beanId: account.beanId
        )
        return try await identity.establish(draft, attempt: attempt)
    }
}
