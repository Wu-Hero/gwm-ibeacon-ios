import Foundation

/// Shared session file stored in the App Group container.
public struct SessionFile: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var ssoId: String?
    public var accessToken: String
    public var accessTokenExpiresAt: Int64?
    public var securityToken: String
    public var securityTokenExpiresAt: Int64?
    public var ssoToken: String?
    public var ptToken: String?
    public var deviceToken: String?
    public var deviceId: String
    public var vin: String?
    public var updatedAtMs: Int64

    public init(
        schemaVersion: Int = 1,
        ssoId: String? = nil,
        accessToken: String = "",
        accessTokenExpiresAt: Int64? = nil,
        securityToken: String = "",
        securityTokenExpiresAt: Int64? = nil,
        ssoToken: String? = nil,
        ptToken: String? = nil,
        deviceToken: String? = nil,
        deviceId: String,
        vin: String? = nil,
        updatedAtMs: Int64
    ) {
        self.schemaVersion = schemaVersion
        self.ssoId = ssoId
        self.accessToken = accessToken
        self.accessTokenExpiresAt = accessTokenExpiresAt
        self.securityToken = securityToken
        self.securityTokenExpiresAt = securityTokenExpiresAt
        self.ssoToken = ssoToken
        self.ptToken = ptToken
        self.deviceToken = deviceToken
        self.deviceId = deviceId
        self.vin = vin
        self.updatedAtMs = updatedAtMs
    }

    public func accessTokenRemaining(now: Date = .now) -> TimeInterval? {
        guard let expiresAt = accessTokenExpiresAt else { return nil }
        return TimeInterval(expiresAt) - now.timeIntervalSince1970
    }

    public func securityTokenRemaining(now: Date = .now) -> TimeInterval? {
        guard let expiresAt = securityTokenExpiresAt else { return nil }
        return TimeInterval(expiresAt) - now.timeIntervalSince1970
    }

    public func shouldRefreshAccessToken(now: Date = .now) -> Bool {
        guard let remaining = accessTokenRemaining(now: now) else { return false }
        guard let expiresAt = accessTokenExpiresAt else { return false }
        let lifetime = TimeInterval(expiresAt) - TimeInterval(updatedAtMs) / 1000
        let threshold = max(lifetime * 0.2, 0)
        return remaining <= threshold
    }

    public func shouldRefreshSecurityToken(now: Date = .now) -> Bool {
        guard let remaining = securityTokenRemaining(now: now) else { return false }
        return remaining <= 5 * 24 * 3600
    }

    public func identity() -> ProjectionIdentity {
        ProjectionIdentity(vin: vin, ssoId: ssoId)
    }
}

public struct ProjectionIdentity: Codable, Sendable, Equatable {
    public var vin: String?
    public var ssoId: String?

    public init(vin: String?, ssoId: String?) {
        self.vin = vin
        self.ssoId = ssoId
    }

    public func matches(_ other: ProjectionIdentity) -> Bool {
        vin == other.vin && ssoId == other.ssoId
    }
}
