import Foundation

/// Durable daily check-in preference and progress. It never carries a credential.
public struct CheckinState: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    /// The user's switch. Progress writes never change it.
    public var enabled: Bool
    /// Last successful check-in day, `yyyy-MM-dd` in the active calendar.
    public var doneDay: String
    /// Day the planned minute belongs to, `yyyy-MM-dd`.
    public var planDay: String
    /// Planned minute of that day (minutes since midnight), `-1` before a plan exists.
    public var planMin: Int
    /// Day the attempt counter belongs to, `yyyy-MM-dd`.
    public var triesDay: String
    public var tries: Int

    public init(
        schemaVersion: Int = CheckinState.currentSchemaVersion,
        enabled: Bool = false,
        doneDay: String = "",
        planDay: String = "",
        planMin: Int = -1,
        triesDay: String = "",
        tries: Int = 0
    ) {
        self.schemaVersion = schemaVersion
        self.enabled = enabled
        self.doneDay = doneDay
        self.planDay = planDay
        self.planMin = planMin
        self.triesDay = triesDay
        self.tries = tries
    }
}

/// Local calendar helpers and the per-day random minute inside 9:00–21:00.
public enum CheckinSchedule {
    /// Local calendar day formatted as `yyyy-MM-dd`.
    public static func day(of date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1)
    }

    /// Minutes since local midnight.
    public static func minute(of date: Date, calendar: Calendar = .current) -> Int {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }

    /// A minute inside 9:00–20:59 that is stable for one day string.
    public static func planMinute(for day: String) -> Int {
        var seed: UInt64 = 0xcbf2_9ce4_8422_2325
        for scalar in day.unicodeScalars {
            seed ^= UInt64(scalar.value)
            seed = seed &* 0x0000_0100_0000_01b3
        }
        // SplitMix64 finalizer: adjacent day strings must not land on adjacent minutes.
        seed &+= 0x9e37_79b9_7f4a_7c15
        seed = (seed ^ (seed >> 30)) &* 0xbf58_476d_1ce4_e5b9
        seed = (seed ^ (seed >> 27)) &* 0x94d0_49bb_1331_11eb
        seed ^= seed >> 31
        return 9 * 60 + Int(seed % UInt64(12 * 60))
    }
}
