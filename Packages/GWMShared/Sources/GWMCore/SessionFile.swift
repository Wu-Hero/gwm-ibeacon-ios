import Foundation

public enum SessionStatus: String, Codable, Sendable {
    case active
    case signedOut
}

/// Shared session file stored in the App Group container. It is the authority
/// for tokens *and* for the identity generation (`identityEpoch`) that every
/// late writer must present before committing anything (see §5.3).
public struct SessionFile: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    /// Random UUID for one identity lifecycle: login, logout, account change or
    /// active-VIN change each start a new generation.
    public var identityEpoch: String
    /// Increments on every accepted commit, including plain token rotation.
    public var sessionRevision: Int
    public var status: SessionStatus
    public var ssoId: String?
    /// Kept so an access-token refresh can replay `loginSSOAccount` without the
    /// user typing the number again.
    public var phone: String?
    public var accessToken: String
    /// Seconds since the epoch, taken from the JWT `exp` claim.
    public var accessTokenExpiresAt: Int64?
    public var securityToken: String
    /// Seconds since the epoch, taken from the JWT `exp` claim.
    public var securityTokenExpiresAt: Int64?
    public var ssoToken: String?
    public var ptToken: String?
    public var deviceToken: String?
    public var deviceId: String
    public var vin: String?
    public var updatedAtMs: Int64
    /// Minimum spacing after a failed refresh, so the gateway is not hammered
    /// (§7.4: at least six hours).
    public var accessRefreshBlockedUntilMs: Int64?
    public var securityRefreshBlockedUntilMs: Int64?

    public init(
        schemaVersion: Int = 1,
        identityEpoch: String = "",
        sessionRevision: Int = 0,
        status: SessionStatus = .active,
        ssoId: String? = nil,
        phone: String? = nil,
        accessToken: String = "",
        accessTokenExpiresAt: Int64? = nil,
        securityToken: String = "",
        securityTokenExpiresAt: Int64? = nil,
        ssoToken: String? = nil,
        ptToken: String? = nil,
        deviceToken: String? = nil,
        deviceId: String,
        vin: String? = nil,
        updatedAtMs: Int64,
        accessRefreshBlockedUntilMs: Int64? = nil,
        securityRefreshBlockedUntilMs: Int64? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.identityEpoch = identityEpoch
        self.sessionRevision = sessionRevision
        self.status = status
        self.ssoId = ssoId
        self.phone = phone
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
        self.accessRefreshBlockedUntilMs = accessRefreshBlockedUntilMs
        self.securityRefreshBlockedUntilMs = securityRefreshBlockedUntilMs
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, identityEpoch, sessionRevision, status, ssoId, phone
        case accessToken, accessTokenExpiresAt, securityToken, securityTokenExpiresAt
        case ssoToken, ptToken, deviceToken, deviceId, vin, updatedAtMs
        case accessRefreshBlockedUntilMs, securityRefreshBlockedUntilMs
    }

    /// Files written before the identity generation existed must still load:
    /// missing generations decode to an empty epoch and revision zero, which a
    /// caller can distinguish from a real generation.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        identityEpoch = try container.decodeIfPresent(String.self, forKey: .identityEpoch) ?? ""
        sessionRevision = try container.decodeIfPresent(Int.self, forKey: .sessionRevision) ?? 0
        status = try container.decodeIfPresent(SessionStatus.self, forKey: .status) ?? .active
        ssoId = try container.decodeIfPresent(String.self, forKey: .ssoId)
        phone = try container.decodeIfPresent(String.self, forKey: .phone)
        accessToken = try container.decodeIfPresent(String.self, forKey: .accessToken) ?? ""
        accessTokenExpiresAt = try container.decodeIfPresent(Int64.self, forKey: .accessTokenExpiresAt)
        securityToken = try container.decodeIfPresent(String.self, forKey: .securityToken) ?? ""
        securityTokenExpiresAt = try container.decodeIfPresent(Int64.self, forKey: .securityTokenExpiresAt)
        ssoToken = try container.decodeIfPresent(String.self, forKey: .ssoToken)
        ptToken = try container.decodeIfPresent(String.self, forKey: .ptToken)
        deviceToken = try container.decodeIfPresent(String.self, forKey: .deviceToken)
        deviceId = try container.decodeIfPresent(String.self, forKey: .deviceId) ?? ""
        vin = try container.decodeIfPresent(String.self, forKey: .vin)
        updatedAtMs = try container.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
        accessRefreshBlockedUntilMs = try container.decodeIfPresent(Int64.self, forKey: .accessRefreshBlockedUntilMs)
        securityRefreshBlockedUntilMs = try container.decodeIfPresent(Int64.self, forKey: .securityRefreshBlockedUntilMs)
    }

    public var isActive: Bool { status == .active && !accessToken.isEmpty }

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
