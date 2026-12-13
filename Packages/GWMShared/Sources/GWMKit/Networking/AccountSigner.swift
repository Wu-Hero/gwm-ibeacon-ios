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

    public init(
        appId: String = "GWM-APP-ANDROID-1100018",
        noteId: String = "145765423214576567716671",
        secret32: String,
        secret36: String,
        aesPassword: String
    ) {
        self.appId = appId
        self.noteId = noteId
        self.secret32 = secret32
        self.secret36 = secret36
        self.aesPassword = aesPassword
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
        let rawStart = Int(timestampMs % 100_000) & 31
        let secret36Start = min(rawStart, 30)
        let deviceIdStart = Int(timestampMs % 8)
        let plain = method.uppercased()
            + baseURL
            + chain
            + "json=" + body
            + credentials.secret32
            + window(credentials.secret36, start: secret36Start, length: 6)
            + window(deviceId, start: deviceIdStart, length: 6)
            + (context.authorization.count >= 9
                ? window(context.authorization, start: 3, length: 6)
                : "")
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

    /// Matches the observed client: the window start is clamped into range, so a
    /// 12-character `deviceId` still yields six characters instead of nothing.
    static func window(_ value: String, start: Int, length: Int) -> String {
        let characters = Array(value)
        guard characters.count >= length else { return "" }
        let safeStart = min(max(start, 0), characters.count - length)
        return String(characters[safeStart..<(safeStart + length)])
    }
}
