import Foundation

/// Parses protocol numbers that may arrive as numbers or unit-suffixed strings
/// such as "250,kPa", "70,%", "22.5,℃" or "35017,km".
public enum UnitNumber {
    public static func double(from value: JSONValue?) -> Double? {
        guard let value else { return nil }
        switch value {
        case let .number(number):
            return number.isFinite ? number : nil
        case let .string(text):
            return double(from: text)
        default:
            return nil
        }
    }

    public static func int(from value: JSONValue?) -> Int? {
        guard let number = double(from: value) else { return nil }
        return Int(exactly: number.rounded())
    }

    public static func double(from text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "-", trimmed != "--", trimmed != "—" else { return nil }
        let head = trimmed.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
        let cleaned = head
            .replacingOccurrences(of: "%", with: "")
            .replacingOccurrences(of: "℃", with: "")
            .replacingOccurrences(of: "°C", with: "")
            .replacingOccurrences(of: "km/h", with: "")
            .replacingOccurrences(of: "km", with: "")
            .replacingOccurrences(of: "kPa", with: "")
            .replacingOccurrences(of: "L", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Double(cleaned), value.isFinite else { return nil }
        return value
    }
}
