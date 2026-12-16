import Foundation
import XCTest
@testable import GWMCore

final class CheckinScheduleTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        return value
    }

    private func date(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    func testDayAndMinuteFollowTheInjectedCalendar() {
        let instant = date(16, 13, 7)
        XCTAssertEqual(CheckinSchedule.day(of: instant, calendar: calendar), "2026-12-16")
        XCTAssertEqual(CheckinSchedule.minute(of: instant, calendar: calendar), 13 * 60 + 7)
        XCTAssertEqual(CheckinSchedule.minute(of: date(16, 0, 0), calendar: calendar), 0)
        XCTAssertEqual(CheckinSchedule.minute(of: date(16, 23, 59), calendar: calendar), 24 * 60 - 1)
    }

    func testPlanMinuteStaysInsideTheNineToTwentyOneWindowAndIsStablePerDay() {
        var seen = Set<Int>()
        for month in 1...12 {
            for day in 1...28 {
                let key = String(format: "2026-%02d-%02d", month, day)
                let minute = CheckinSchedule.planMinute(for: key)
                XCTAssertGreaterThanOrEqual(minute, 9 * 60, key)
                XCTAssertLessThan(minute, 21 * 60, key)
                XCTAssertEqual(minute, CheckinSchedule.planMinute(for: key), key)
                seen.insert(minute)
            }
        }
        XCTAssertGreaterThan(seen.count, 100, "The seeded minute must spread across days")
    }
}
