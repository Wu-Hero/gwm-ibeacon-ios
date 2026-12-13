import Foundation

/// Gateways the app talks to. Base URLs are injected so tests never touch the
/// production hosts.
public enum GatewayHost: String, Sendable, CaseIterable {
    case account
    case business
    case vehicleTSP

    public var defaultBaseURL: String {
        switch self {
        case .account: "https://gapp-api.gwmapp-h.com"
        case .business: "https://gw-app-gateway.gwmapp-h.com"
        case .vehicleTSP: "https://apgdm.gwmcloudcn.com"
        }
    }
}

/// The exact bytes that go on the wire for one logical request. `rawQuery` and
/// `body` are kept verbatim because the signature covers them: re-serialising
/// after signing would invalidate the digest.
public struct GatewayRequest: Sendable, Equatable {
    public let host: GatewayHost
    public let method: String
    public let path: String
    public let rawQuery: String
    public let body: Data?
    /// Signing prefix, or `nil` for unsigned endpoints (for example the H5
    /// style check-in API).
    public let gateway: Gateway?
    public let requiresSecurityToken: Bool

    public init(
        host: GatewayHost,
        method: String,
        path: String,
        rawQuery: String = "",
        body: Data? = nil,
        gateway: Gateway?,
        requiresSecurityToken: Bool = false
    ) {
        self.host = host
        self.method = method.uppercased()
        self.path = path
        self.rawQuery = rawQuery
        self.body = body
        self.gateway = gateway
        self.requiresSecurityToken = requiresSecurityToken
    }
}

/// Session-derived header values. Missing values are simply not sent; the
/// gateway decides whether they are required.
public struct SessionHeaders: Sendable, Equatable {
    public var accessToken: String?
    public var tokenId: String?
    public var vin: String?
    public var securityToken: String?

    public init(
        accessToken: String? = nil,
        tokenId: String? = nil,
        vin: String? = nil,
        securityToken: String? = nil
    ) {
        self.accessToken = accessToken
        self.tokenId = tokenId
        self.vin = vin
        self.securityToken = securityToken
    }
}

/// Public business headers shared by the business and vehicle gateways.
public enum CommonHeaders {
    public static let defaults: [String: String] = [
        "tenantId": "1",
        "terminal": "GW_APP_GWM",
        "enterPriseId": "CC01",
        "operatorRole": "0",
        "rs": "2",
        "sys": "app-android",
        "cVer": "2.2.2",
        "appId": "097a7099af30d960",
        "brand": "10",
        "language": "zh-cn",
        "User-Agent": "okhttp/4.2.2",
    ]

    public static func business(
        session: SessionHeaders,
        requiresSecurityToken: Bool
    ) -> [String: String] {
        var headers = defaults
        headers["Accept"] = "application/json"
        if let accessToken = session.accessToken { headers["accessToken"] = accessToken }
        if let tokenId = session.tokenId { headers["tokenId"] = tokenId }
        if let vin = session.vin { headers["vin"] = vin }
        if requiresSecurityToken, let securityToken = session.securityToken {
            headers["securityToken"] = securityToken
        }
        return headers
    }
}
