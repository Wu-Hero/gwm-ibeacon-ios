import Foundation

/// Request builders for the two renewal endpoints. Bodies are serialised with
/// sorted keys so the bytes signed are the bytes sent.
enum SessionEndpoints {
    private struct SecurityTokenBody: Encodable {
        let expireTime: Int
        let eventType: Int
        let version: Int
        let securityPwd: String
    }

    private struct AccessTokenBody: Encodable {
        let appType: Int
        let deviceId: String
        let phone: String
        let ssoId: String
        let ssoToken: String
    }

    static func securityToken(securityPwd: String) throws -> GatewayRequest {
        let body = SecurityTokenBody(
            expireTime: 43200,
            eventType: 1,
            version: 1,
            securityPwd: securityPwd
        )
        return GatewayRequest(
            host: .business,
            method: "POST",
            path: "/app-api/api/v3.0/vehicle/security/generate-token",
            body: try encode(body),
            gateway: .business
        )
    }

    static func accessToken(
        deviceId: String,
        phone: String,
        ssoId: String,
        ssoToken: String
    ) throws -> GatewayRequest {
        let body = AccessTokenBody(
            appType: 0,
            deviceId: deviceId,
            phone: phone,
            ssoId: ssoId,
            ssoToken: ssoToken
        )
        return GatewayRequest(
            host: .business,
            method: "POST",
            path: "/app-api/api/v1.0/userAuth/loginSSOAccount",
            body: try encode(body),
            gateway: .business
        )
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
