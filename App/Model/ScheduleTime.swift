import Foundation

/// Turns a wall-clock choice ("16:30", "tomorrow at 8", "Monday 8 AM") into a real `Date` in the
/// person's own calendar and time zone.
///
/// Adding 86,400 seconds is not the same as adding one day: on a daylight-saving change it lands an
/// hour off, and after a time-zone change it can move the chosen hour. Every scheduled time in
/// Frequency goes through `Calendar`, so "tomorrow at 8" is 8 AM where the person is, on both sides
/// of a clock change.
enum ScheduleTime {
    static func clampHour(_ hour: Int) -> Int { min(max(hour, 0), 23) }
    static func clampMinute(_ minute: Int) -> Int { min(max(minute, 0), 59) }

    /// `dayOffset` days after the day `now` falls on, at the chosen local hour and minute.
    static func next(hour: Int, minute: Int, dayOffset: Int = 0, after now: Date = Date(),
                     calendar: Calendar = .current) -> Date {
        let start = calendar.startOfDay(for: now)
        let day = calendar.date(byAdding: .day, value: max(0, dayOffset), to: start) ?? start
        return calendar.date(bySettingHour: clampHour(hour), minute: clampMinute(minute),
                             second: 0, of: day) ?? day
    }

    /// The first moment at `hour:minute` that is still ahead: today if it hasn't passed, else tomorrow.
    static func nextAfterNow(hour: Int, minute: Int, now: Date = Date(),
                             calendar: Calendar = .current) -> Date {
        let today = next(hour: hour, minute: minute, dayOffset: 0, after: now, calendar: calendar)
        return today > now ? today : next(hour: hour, minute: minute, dayOffset: 1, after: now, calendar: calendar)
    }

    /// The next `weekday` (1 = Sunday … 7 = Saturday) at the chosen local time.
    static func nextWeekday(_ weekday: Int, hour: Int, minute: Int = 0, after now: Date = Date(),
                            calendar: Calendar = .current) -> Date {
        var parts = DateComponents()
        parts.weekday = min(max(weekday, 1), 7)
        parts.hour = clampHour(hour)
        parts.minute = clampMinute(minute)
        parts.second = 0
        return calendar.nextDate(after: now, matching: parts, matchingPolicy: .nextTime) ?? now
    }

    /// The hour and minute as the person sees them. A `Date` is an instant; this is the wall clock
    /// the person picked, in their current time zone.
    static func hourMinute(of date: Date, calendar: Calendar = .current) -> (hour: Int, minute: Int) {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return (parts.hour ?? 0, parts.minute ?? 0)
    }

    /// Start of the day `dayOffset` days from `now`'s day, in the person's calendar.
    static func startOfDay(dayOffset: Int = 0, after now: Date = Date(),
                           calendar: Calendar = .current) -> Date {
        let start = calendar.startOfDay(for: now)
        guard dayOffset != 0 else { return start }
        return calendar.date(byAdding: .day, value: dayOffset, to: start) ?? start
    }
}
