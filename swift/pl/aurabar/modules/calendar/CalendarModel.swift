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
struct YearMonth: Equatable, Sendable {
    var year: Int
    var month: Int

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

/// One cell in the month grid. `date` is the local start of day, so it
/// doubles as a stable identity and a dictionary key for annotations.
struct CalendarDay: Identifiable, Equatable, Sendable {
    let date: Date
    let day: Int
    let isToday: Bool
    let isInDisplayedMonth: Bool
    let isWeekend: Bool

    var id: Date {
        date
    }
}

/// Pure date math for the month grid. `Calendar.date(byAdding:)` is
/// DST-safe, and the calendar follows the system time zone live
/// (`autoupdatingCurrent`), so traveling users get correct day
/// boundaries without a restart — the popover rebuilds its grid on
/// `NSSystemTimeZoneDidChangeNotification`.
enum CalendarModel {
    static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.locale = Locale(identifier: "zh_CN")
        c.timeZone = .autoupdatingCurrent
        return c
    }()

    // MARK: - Day keys

    /// Timezone-agnostic `yyyymmdd` key for a date — the identity used
    /// by the holiday tables (immune to time zone travel).
    static func dayKey(for date: Date) -> Int {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return (comps.year ?? 0) * 10000 + (comps.month ?? 0) * 100 + (comps.day ?? 0)
    }

    /// Local start-of-day date for a day key.
    static func date(forDayKey key: Int) -> Date? {
        calendar.date(from: DateComponents(
            year: key / 10000,
            month: key / 100 % 100,
            day: key % 100,
        ))
    }

    /// Day key of `key + days` calendar days (handles month/year
    /// rollovers), nil if the date can't be represented.
    static func dayKeyShifted(from key: Int, by days: Int) -> Int? {
        guard let date = date(forDayKey: key),
              let shifted = calendar.date(byAdding: .day, value: days, to: date)
        else { return nil }
        return dayKey(for: shifted)
    }

    /// 42 cells (6 rows × 7 columns) covering the displayed month, padded
    /// with trailing/leading days of the adjacent months.
    static func monthGrid(_ ym: YearMonth, weekStart: WeekStart, relativeTo now: Date = .now) -> [CalendarDay] {
        guard let first = ym.firstDay(in: calendar),
              let gridStart = calendar.date(
                  byAdding: .day,
                  value: -((calendar.component(.weekday, from: first) - weekStart.rawValue + 7) % 7),
                  to: first,
              ) else { return [] }

        let today = calendar.startOfDay(for: now)
        return (0 ..< 42).compactMap { i in
            guard let date = calendar.date(byAdding: .day, value: i, to: gridStart) else { return nil }
            return CalendarDay(
                date: calendar.startOfDay(for: date),
                day: calendar.component(.day, from: date),
                isToday: calendar.isDate(date, inSameDayAs: today),
                isInDisplayedMonth: calendar.component(.month, from: date) == ym.month
                    && calendar.component(.year, from: date) == ym.year,
                isWeekend: calendar.isDateInWeekend(date),
            )
        }
    }

    /// Short weekday headers in display order, e.g. 一二三四五六日.
    static func weekdaySymbols(weekStart: WeekStart) -> [String] {
        let base = ["日", "一", "二", "三", "四", "五", "六"]
        return (0 ..< 7).map { base[(weekStart.rawValue - 1 + $0) % 7] }
    }

    static func weekdayName(_ date: Date) -> String {
        let names = ["星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"]
        return names[calendar.component(.weekday, from: date) - 1]
    }
}
