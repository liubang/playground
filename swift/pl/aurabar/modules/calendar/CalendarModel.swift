import Foundation

/// Which day a calendar week starts on. Raw values match Calendar's
/// weekday components (1 = Sunday … 7 = Saturday).
enum WeekStart: Int, CaseIterable, Sendable {
    case monday = 2
    case sunday = 1

    var label: String {
        switch self {
        case .monday: "周一"
        case .sunday: "周日"
        }
    }
}

/// A year+month pair identifying the month currently shown in the grid.
struct YearMonth: Hashable, Sendable {
    let year: Int
    let month: Int

    static func containing(_ date: Date, calendar: Calendar = CalendarModel.calendar) -> YearMonth {
        YearMonth(
            year: calendar.component(.year, from: date),
            month: calendar.component(.month, from: date),
        )
    }

    var title: String {
        "\(year)年\(month)月"
    }

    func firstDay(in calendar: Calendar) -> Date? {
        calendar.date(from: DateComponents(year: year, month: month, day: 1))
    }

    func shifted(by delta: Int) -> YearMonth {
        var m = month + delta
        var y = year
        while m > 12 {
            m -= 12; y += 1
        }
        while m < 1 {
            m += 12; y -= 1
        }
        return YearMonth(year: y, month: m)
    }
}

/// The grid and its agenda always follow the same selection. Month paging
/// clamps to shorter months without forgetting the user's preferred day.
struct CalendarSelection: Equatable {
    private(set) var date: Date
    private var preferredDay: Int

    init(date: Date, calendar: Calendar = CalendarModel.calendar) {
        self.date = calendar.startOfDay(for: date)
        preferredDay = calendar.component(.day, from: date)
    }

    mutating func select(_ date: Date, calendar: Calendar = CalendarModel.calendar) {
        self = Self(date: date, calendar: calendar)
    }

    mutating func show(_ month: YearMonth, calendar: Calendar = CalendarModel.calendar) {
        guard let first = month.firstDay(in: calendar),
              let days = calendar.range(of: .day, in: .month, for: first),
              let last = days.last,
              let date = calendar.date(byAdding: .day, value: min(last, preferredDay) - 1, to: first)
        else { return }
        self.date = calendar.startOfDay(for: date)
    }
}

/// One date in the month grid. `slot` is its position in the six-week layout;
/// `date` is the local start of day and the identity shared with the agenda.
struct CalendarDay: Equatable, Sendable {
    let slot: Int
    let date: Date
    let day: Int
    let isToday: Bool
    let isInDisplayedMonth: Bool
    let isWeekend: Bool
}

/// Pure date math for the month grid. `Calendar.date(byAdding:)` is
/// DST-safe, and the calendar follows the system time zone live
/// (`autoupdatingCurrent`), so traveling users get correct day
/// boundaries without a restart — the popover rebuilds its grid on
/// `NSSystemTimeZoneDidChangeNotification`.
enum CalendarModel {
    static let daysPerWeek = 7
    static let weeksPerGrid = 6
    static let daysPerGrid = daysPerWeek * weeksPerGrid

    static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.locale = Locale(identifier: "zh_CN")
        c.timeZone = .autoupdatingCurrent
        return c
    }()

    static func calendar(in timeZone: TimeZone) -> Calendar {
        var calendar = Self.calendar
        calendar.timeZone = timeZone
        return calendar
    }

    // MARK: - Civil dates

    /// Holiday keys are civil dates, not instants. Do their arithmetic in UTC so
    /// a change of time zone or a skipped local midnight cannot change a key.
    private static let civilCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    /// A date's local year, month and day encoded as `yyyymmdd`.
    static func dayKey(for date: Date, calendar: Calendar = CalendarModel.calendar) -> Int {
        let fields = calendar.dateComponents([.year, .month, .day], from: date)
        return (fields.year ?? 0) * 10000 + (fields.month ?? 0) * 100 + (fields.day ?? 0)
    }

    /// Local start of the given civil date, or nil if it cannot be represented.
    static func date(forDayKey key: Int, calendar: Calendar = CalendarModel.calendar) -> Date? {
        guard let date = localStart(forDayKey: key, calendar: calendar), dayKey(for: date, calendar: calendar) == key else { return nil }
        return date
    }

    private static func localStart(forDayKey key: Int, calendar: Calendar) -> Date? {
        let fields = DateComponents(year: key / 10000, month: key / 100 % 100, day: key % 100)
        return calendar.date(from: fields).map { calendar.startOfDay(for: $0) }
    }

    static func isValidDayKey(_ key: Int) -> Bool {
        date(forDayKey: key, calendar: civilCalendar) != nil
    }

    static func dayKeyShifted(from key: Int, by days: Int) -> Int? {
        guard let date = date(forDayKey: key, calendar: civilCalendar),
              let shifted = civilCalendar.date(byAdding: .day, value: days, to: date)
        else { return nil }
        return dayKey(for: shifted, calendar: civilCalendar)
    }

    /// Difference between local dates, independent of the time or length of each day.
    static func days(from start: Date, to end: Date, calendar: Calendar) -> Int {
        let startKey = dayKey(for: start, calendar: calendar)
        let endKey = dayKey(for: end, calendar: calendar)
        guard let start = date(forDayKey: startKey, calendar: civilCalendar),
              let end = date(forDayKey: endKey, calendar: civilCalendar)
        else { return 0 }
        return civilCalendar.dateComponents([.day], from: start, to: end).day ?? 0
    }

    static func dateLabel(_ date: Date, includeYear: Bool, calendar: Calendar) -> String {
        let fields = calendar.dateComponents([.year, .month, .day], from: date)
        let prefix = includeYear ? "\(fields.year ?? 0)年" : ""
        return "\(prefix)\(fields.month ?? 0)月\(fields.day ?? 0)日"
    }

    /// The six-week, half-open interval shared by the month grid and EventKit.
    /// Start on the configured weekday and keep all of the adjacent days visible.
    static func monthGridInterval(
        _ ym: YearMonth,
        weekStart: WeekStart,
        calendar: Calendar = CalendarModel.calendar,
    ) -> DateInterval? {
        // A skipped boundary date normalizes to the next local start, exactly
        // where the first visible day or the exclusive end should land.
        guard let first = firstGridDay(ym, weekStart: weekStart),
              let afterLast = civilCalendar.date(byAdding: .day, value: daysPerGrid, to: first),
              let start = localStart(forDayKey: dayKey(for: first, calendar: civilCalendar), calendar: calendar),
              let end = localStart(forDayKey: dayKey(for: afterLast, calendar: civilCalendar), calendar: calendar)
        else { return nil }
        return DateInterval(start: start, end: end)
    }

    private static func firstGridDay(_ ym: YearMonth, weekStart: WeekStart) -> Date? {
        guard let first = ym.firstDay(in: civilCalendar) else { return nil }
        let weekday = civilCalendar.component(.weekday, from: first)
        let leadingDays = (weekday - weekStart.rawValue + daysPerWeek) % daysPerWeek
        return civilCalendar.date(byAdding: .day, value: -leadingDays, to: first)
    }

    /// Six weeks of civil dates around the month. If a time zone skipped a whole day,
    /// its slot stays empty instead of shifting every subsequent date to the wrong weekday.
    static func monthGrid(
        _ ym: YearMonth,
        weekStart: WeekStart,
        relativeTo now: Date = .now,
        calendar: Calendar = CalendarModel.calendar,
    ) -> [CalendarDay] {
        guard let first = firstGridDay(ym, weekStart: weekStart) else { return [] }
        let today = calendar.startOfDay(for: now)
        return (0 ..< daysPerGrid).compactMap { slot in
            guard let civilDate = civilCalendar.date(byAdding: .day, value: slot, to: first),
                  let date = date(forDayKey: dayKey(for: civilDate, calendar: civilCalendar), calendar: calendar)
            else { return nil }
            return CalendarDay(
                slot: slot,
                date: date,
                day: calendar.component(.day, from: date),
                isToday: date == today,
                isInDisplayedMonth: YearMonth.containing(date, calendar: calendar) == ym,
                isWeekend: calendar.isDateInWeekend(date),
            )
        }
    }

    /// Short weekday headers in display order, e.g. 一二三四五六日.
    static func weekdaySymbols(weekStart: WeekStart) -> [String] {
        let base = ["日", "一", "二", "三", "四", "五", "六"]
        return (0 ..< daysPerWeek).map { base[(weekStart.rawValue - 1 + $0) % daysPerWeek] }
    }

    static func weekdayName(_ date: Date, calendar: Calendar) -> String {
        let names = ["星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"]
        return names[calendar.component(.weekday, from: date) - 1]
    }

    static func shortWeekdayName(_ date: Date, calendar: Calendar) -> String {
        let names = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        return names[calendar.component(.weekday, from: date) - 1]
    }
}
