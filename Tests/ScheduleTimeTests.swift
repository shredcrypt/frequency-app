import XCTest

/// Scheduling must use the person's calendar and time zone, not a fixed number of seconds.
/// The old code added 86,400 seconds for "tomorrow", which lands an hour off across a
/// daylight-saving change and can move the chosen hour after a time-zone change.
final class ScheduleTimeTests: XCTestCase {
    private func calendar(_ zone: String) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: zone)!
        return c
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int,
                      _ cal: Calendar) -> Date {
        cal.date(from: DateComponents(year: year, month: month, day: day,
                                      hour: hour, minute: minute, second: 0))!
    }

    func testTomorrowKeepsTheWallClockAcrossSpringForward() {
        let cal = calendar("America/New_York")
        // 2026-03-08 at 02:00 is the spring-forward change in New York.
        let now = date(2026, 3, 7, 12, 0, cal)
        let result = ScheduleTime.next(hour: 8, minute: 0, dayOffset: 1, after: now, calendar: cal)
        let parts = cal.dateComponents([.year, .month, .day, .hour, .minute], from: result)
        XCTAssertEqual(parts.year, 2026)
        XCTAssertEqual(parts.month, 3)
        XCTAssertEqual(parts.day, 8)
        XCTAssertEqual(parts.hour, 8)
        XCTAssertEqual(parts.minute, 0)
        // 8 AM the next day is 19 real hours away, not 24, because the clock jumped forward.
        XCTAssertEqual(result.timeIntervalSince(now), 19 * 3600, accuracy: 1)
    }

    func testTomorrowKeepsTheWallClockAcrossFallBack() {
        let cal = calendar("America/New_York")
        // 2026-11-01 at 02:00 is the fall-back change in New York.
        let now = date(2026, 10, 31, 12, 0, cal)
        let result = ScheduleTime.next(hour: 8, minute: 0, dayOffset: 1, after: now, calendar: cal)
        let parts = cal.dateComponents([.day, .hour, .minute], from: result)
        XCTAssertEqual(parts.day, 1)
        XCTAssertEqual(parts.hour, 8)
        XCTAssertEqual(parts.minute, 0)
        // The clock fell back an hour, so 8 AM is 21 real hours away, not 24.
        XCTAssertEqual(result.timeIntervalSince(now), 21 * 3600, accuracy: 1)
    }

    func testTheChosenHourIsLocalNotTheCurrentInstant() {
        let tokyo = calendar("Asia/Tokyo")
        let newYork = calendar("America/New_York")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let inTokyo = ScheduleTime.next(hour: 9, minute: 0, after: now, calendar: tokyo)
        let inNewYork = ScheduleTime.next(hour: 9, minute: 0, after: now, calendar: newYork)
        XCTAssertEqual(tokyo.dateComponents([.hour, .minute], from: inTokyo).hour, 9)
        XCTAssertEqual(newYork.dateComponents([.hour, .minute], from: inNewYork).hour, 9)
        // The same wall clock is a different instant in each zone.
        XCTAssertNotEqual(inTokyo, inNewYork)
    }

    func testNextAfterNowMovesToTomorrowOnceTheTimeHasPassed() {
        let cal = calendar("Europe/London")
        let now = date(2026, 6, 1, 17, 0, cal)
        let result = ScheduleTime.nextAfterNow(hour: 16, minute: 30, now: now, calendar: cal)
        let parts = cal.dateComponents([.day, .hour, .minute], from: result)
        XCTAssertEqual(parts.day, 2)
        XCTAssertEqual(parts.hour, 16)
        XCTAssertEqual(parts.minute, 30)
    }

    func testNextAfterNowStaysTodayWhenTheTimeIsStillAhead() {
        let cal = calendar("Europe/London")
        let now = date(2026, 6, 1, 9, 0, cal)
        let result = ScheduleTime.nextAfterNow(hour: 16, minute: 30, now: now, calendar: cal)
        let parts = cal.dateComponents([.day, .hour, .minute], from: result)
        XCTAssertEqual(parts.day, 1)
        XCTAssertEqual(parts.hour, 16)
        XCTAssertEqual(parts.minute, 30)
    }

    func testNextMondayIsTheFollowingMonday() {
        let cal = calendar("Europe/London")
        // 2026-06-02 is a Tuesday.
        let now = date(2026, 6, 2, 12, 0, cal)
        let result = ScheduleTime.nextWeekday(2, hour: 8, after: now, calendar: cal)
        let parts = cal.dateComponents([.weekday, .day, .hour], from: result)
        XCTAssertEqual(parts.weekday, 2)
        XCTAssertEqual(parts.day, 8)
        XCTAssertEqual(parts.hour, 8)
    }

    func testHourAndMinuteReadThePersonsClock() {
        let cal = calendar("Asia/Kolkata")
        let d = date(2026, 12, 4, 16, 30, cal)
        let hm = ScheduleTime.hourMinute(of: d, calendar: cal)
        XCTAssertEqual(hm.hour, 16)
        XCTAssertEqual(hm.minute, 30)
    }

    func testInvalidHoursAndMinutesAreClamped() {
        let cal = calendar("UTC")
        let now = date(2026, 6, 1, 12, 0, cal)
        let late = ScheduleTime.next(hour: 99, minute: 99, after: now, calendar: cal)
        XCTAssertEqual(cal.component(.hour, from: late), 23)
        XCTAssertEqual(cal.component(.minute, from: late), 59)
        let early = ScheduleTime.next(hour: -5, minute: -5, after: now, calendar: cal)
        XCTAssertEqual(cal.component(.hour, from: early), 0)
        XCTAssertEqual(cal.component(.minute, from: early), 0)
    }
}
