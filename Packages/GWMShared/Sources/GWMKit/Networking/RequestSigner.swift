import CryptoKit
import Foundation

/// Which gateway signs the request. The only difference between the two
/// algorithms is the prefix used in the header names and in the plain text.
public enum Gateway: String, Sendable, CaseIterable {
    case business = "bt"
    case vehicle = "gwm"

    public var appKeyHeader: String { "\(rawValue)-auth-appkey" }
    public var nonceHeader: String { "\(rawValue)-auth-nonce" }
    public var signatureHeader: String { "\(rawValue)-auth-sign" }
    public var timestampHeader: String { "\(rawValue)-auth-timestamp" }
}

/// Gateway credentials. They come from build-time configuration and are never
/// committed; the signer only ever sees them as injected values.
public struct SigningCredentials: Sendable, Equatable {
    public let appKey: String
    public let authSecret: String

    public init(appKey: String, authSecret: String) {
        self.appKey = appKey
        self.authSecret = authSecret
    }
}

/// Request signing exactly as described in the gateway protocol document:
/// `SHA256(PercentEncodeUTF8(METHOD + PATH + ... ) + AUTH_SECRET)` in hex.
public enum RequestSigner {
    /// `SHA256(seed).hex().prefix(16)`. `seed` must be fifteen random decimal
    /// digits; the random source belongs to the caller so tests can pin it.
    public static func nonce(seed: String) -> String {
        String(sha256Hex(seed).prefix(16))
    }

    /// Percent-encodes the UTF-8 bytes of `value`, keeping only
    /// `A-Z a-z 0-9 - _ . ~`. Everything else becomes uppercase `%XX`.
    /// Foundation's `addingPercentEncoding` must not be used here: it leaves
    /// `!*'()` unencoded.
    public static func percentEncoded(_ value: String) -> String {
        var encoded = String()
        encoded.reserveCapacity(value.utf8.count)
        for byte in value.utf8 {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "~"):
                encoded.append(Character(UnicodeScalar(byte)))
            default:
                encoded.append("%")
                encoded.append(hexDigit(byte >> 4))
                encoded.append(hexDigit(byte & 0x0F))
            }
        }
        return encoded
    }

    /// Plain text that gets percent-encoded before hashing. `tail` is the raw
    /// query string for GET, or `json=` + the exact body bytes for POST.
    public static func plainText(
        method: String,
        path: String,
        tail: String,
        gateway: Gateway,
        credentials: SigningCredentials,
        timestampMs: String,
        nonce: String
    ) -> String {
        method.uppercased()
            + path
            + "\(gateway.rawValue)-auth-appkey:" + credentials.appKey
            + "\(gateway.rawValue)-auth-nonce:" + nonce + "b"
            + "t-auth-timestamp:" + timestampMs
            + tail
    }

    public static func signature(
        method: String,
        path: String,
        tail: String,
        gateway: Gateway,
        credentials: SigningCredentials,
        timestampMs: String,
        nonce: String
    ) -> String {
        let plain = plainText(
            method: method,
            path: path,
            tail: tail,
            gateway: gateway,
            credentials: credentials,
            timestampMs: timestampMs,
            nonce: nonce
        )
        return sha256Hex(percentEncoded(plain) + credentials.authSecret)
    }

    /// The four headers the gateway expects, with the signature header last so
    /// callers can tell a signing failure from an encoding one.
    public static func headers(
        method: String,
        path: String,
        tail: String,
        gateway: Gateway,
        credentials: SigningCredentials,
        timestampMs: String,
        nonce: String
    ) -> [String: String] {
        [
            gateway.appKeyHeader: credentials.appKey,
            gateway.nonceHeader: nonce,
            gateway.timestampHeader: timestampMs,
            gateway.signatureHeader: signature(
                method: method,
                path: path,
                tail: tail,
                gateway: gateway,
                credentials: credentials,
                timestampMs: timestampMs,
                nonce: nonce
            ),
        ]
    }

    public static func sha256Hex(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func hexDigit(_ nibble: UInt8) -> Character {
        Character(String(format: "%X", nibble))
    }
}
