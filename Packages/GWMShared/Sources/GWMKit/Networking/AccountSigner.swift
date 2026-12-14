import CryptoKit
import Foundation

/// Account-gateway materials (§2 of the protocol document). Values come from
/// build-time configuration, never from the repository.
public struct AccountCredentials: Sendable, Equatable {
    public var appId: String
    public var noteId: String
    public var secret32: String
    public var secret36: String
    /// `KEY_ID=2` AES password used by the `G_A` envelope.
    public var aesPassword: String
    /// Published `KEY_ID=1` password, used only when a response envelope says so.
    public var legacyPasswordKey1: String

    public init(
        appId: String = "GWM-APP-ANDROID-1100018",
        noteId: String = "145765423214576567716671",
        secret32: String,
        secret36: String,
        aesPassword: String,
        legacyPasswordKey1: String = GAEnvelope.legacyKey1Password
    ) {
        self.appId = appId
        self.noteId = noteId
        self.secret32 = secret32
        self.secret36 = secret36
        self.aesPassword = aesPassword
        self.legacyPasswordKey1 = legacyPasswordKey1
    }
}

/// Session-derived values the account gateway puts in its headers and in the
/// signature windows. Missing values are sent as empty strings.
public struct AccountRequestContext: Sendable, Equatable {
    public var authorization: String
    public var ssoId: String
    public var gToken: String
    public var beanId: String

    public init(
        authorization: String = "",
        ssoId: String = "",
        gToken: String = "",
        beanId: String = ""
    ) {
        self.authorization = authorization
        self.ssoId = ssoId
        self.gToken = gToken
        self.beanId = beanId
    }
}

/// Account-gateway `Sign` (§5.2): SHA-256 over the raw UTF-8 plain text — no
/// percent encoding, unlike the business gateway.
public enum AccountSigner {
    public static func signature(
        method: String,
        url: String,
        body: String,
        timestampMs: Int64,
        deviceId: String,
        credentials: AccountCredentials,
        context: AccountRequestContext
    ) -> String {
        let baseURL = url.split(separator: "?", maxSplits: 1).first.map(String.init) ?? url
        let chain = headerChain(
            timestampMs: timestampMs,
            deviceId: deviceId,
            credentials: credentials,
            context: context
        )
        let plain = method.uppercased()
            + baseURL
            + chain
            + "json=" + body
            + derivedSecret(
                timestampMs: timestampMs, deviceId: deviceId,
                credentials: credentials, context: context
            )
        return RequestSigner.sha256Hex(plain)
    }

    public static func headers(
        method: String,
        url: String,
        body: String,
        timestampMs: Int64,
        deviceId: String,
        credentials: AccountCredentials,
        context: AccountRequestContext
    ) -> [String: String] {
        [
            "Accept": "application/json",
            "Content-Type": "application/json; charset=utf-8",
            "User-Agent": "okhttp/4.2.2",
            "SourceApp": "GWM",
            "SourceType": "ANDROID",
            "SourceAppVer": "2.2.2",
            "SourceAppCode": "2226",
            "AppId": credentials.appId,
            "TimeStamp": String(timestampMs),
            "DeviceId": deviceId,
            "NoteId": credentials.noteId,
            "G-TOKEN": context.gToken,
            "Authorization": context.authorization,
            "ssoId": context.ssoId,
            "beanId": context.beanId,
            "Sign": signature(
                method: method,
                url: url,
                body: body,
                timestampMs: timestampMs,
                deviceId: deviceId,
                credentials: credentials,
                context: context
            ),
        ]
    }

    /// Fixed material appended to the signed plain text (§5.2). The client
    /// switches the 36-character alphabet on odd timestamps and reads a doubled
    /// copy, so index 31 crosses the seam instead of clamping to 30.
    static func derivedSecret(
        timestampMs: Int64,
        deviceId: String,
        credentials: AccountCredentials,
        context: AccountRequestContext
    ) -> String {
        let index = max(0, Int((timestampMs % 100_000) % 32))
        let source = timestampMs & 1 == 1
            ? transposed36(credentials.secret36)
            : credentials.secret36
        let repeated = Array(source + source)
        let secretWindow = index < repeated.count
            ? String(repeated[index..<min(index + 6, repeated.count)])
            : ""
        let deviceStart = max(0, Int(timestampMs % 8))
        let deviceCharacters = Array(deviceId)
        let deviceWindow = deviceCharacters.count >= deviceStart + 6
            ? String(deviceCharacters[deviceStart..<(deviceStart + 6)])
            : ""
        let authorization = Array(
            context.authorization.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let authorizationWindow = authorization.count > 9
            ? String(authorization[3..<9])
            : ""
        return credentials.secret32 + secretWindow + deviceWindow + authorizationWindow
    }

    /// 6-by-6 read: `value[(row * 6) + column]` with the column as the outer loop.
    static func transposed36(_ value: String) -> String {
        let characters = Array(value)
        guard characters.count == 36 else { return value }
        var output = ""
        output.reserveCapacity(36)
        for column in 0..<6 {
            for row in 0..<6 {
                output.append(characters[(row * 6) + column])
            }
        }
        return output
    }
    static func headerChain(
        timestampMs: Int64,
        deviceId: String,
        credentials: AccountCredentials,
        context: AccountRequestContext
    ) -> String {
        "appid:" + credentials.appId
            + "authorization:" + context.authorization
            + "deviceid:" + deviceId
            + "noteid:" + credentials.noteId
            + "sourceapp:" + "GWM"
            + "sourceappver:" + "2.2.2"
            + "sourcetype:" + "ANDROID"
            + "timestamp:" + String(timestampMs)
    }

}

extension AccountCredentials {
    /// First eight hex characters of each material's SHA-256. Enough to confirm
    /// which build-time values were injected without recording the secrets.
    public var fingerprints: [(label: String, value: String)] {
        [
            ("secret32", String(RequestSigner.sha256Hex(secret32).prefix(8))),
            ("secret36", String(RequestSigner.sha256Hex(secret36).prefix(8))),
            ("password", String(RequestSigner.sha256Hex(aesPassword).prefix(8))),
        ]
    }
}
