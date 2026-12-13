import Foundation

/// VIN handling shared by every vehicle request: strip anything that is not an
/// ASCII letter or digit, keep the original case, and require 17 characters
/// (§3.4 of the protocol document).
public enum VehicleIdentity {
    public static func normalizedVIN(_ raw: String) -> String? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return cleaned.count == 17 ? cleaned : nil
    }
}
