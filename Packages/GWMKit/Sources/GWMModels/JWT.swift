import Foundation

/// Minimal JWT expiry reader. It never validates signatures; it only reads the
/// `exp` claim for local refresh scheduling.
public enum JWT {
    public static func payload(_ token: String) -> [String: JSONValue]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: base64),
              let value = try? JSONValue.from(data: data),
              let object = value.objectValue
        else { return nil }
        return object
    }

    public static func expiration(_ token: String) -> Date? {
        guard let exp = UnitNumber.double(from: payload(token)?["exp"]) else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    public static func secondsRemaining(_ token: String, now: Date = .now) -> TimeInterval? {
        guard let expiresAt = Self.expiration(token) else { return nil }
        return expiresAt.timeIntervalSince(now)
    }
}
