import Foundation

/// Mainland China's statutory holidays and shifted workdays (调休).
/// The built-in and remote tables use civil `yyyymmdd` keys, so they
/// stay valid across viewer time-zone changes.
enum Holidays {
    enum Kind: String, Codable, Sendable {
        /// Statutory holiday or weekend merged into a holiday block — red "休".
        case rest
        /// Weekend day shifted into a workday (补班) — yellow "班".
        case work

        var badge: String {
            switch self {
            case .rest: "休"
            case .work: "班"
            }
        }
    }

    static func isDayOff(isWeekend: Bool, kind: Kind?) -> Bool {
        kind.map { $0 == .rest } ?? isWeekend
    }

    struct Entry: Codable, Equatable, Sendable {
        let name: String
        let kind: Kind

        /// A named statutory festival (元旦 / 春节 / X节) can replace the
        /// lunar annotation. The separate 休 badge carries the rest-day state.
        var isStatutoryFestival: Bool {
            kind == .rest && (name.hasSuffix("节") || ["元旦", "春节", "除夕"].contains(name))
        }
    }

    /// Full years covered offline; a few adjacent dates may also be present.
    static let embeddedYears = 2024 ... 2026

    static let embedded = Snapshot(overrides: [:])

    /// An immutable view shared by the month grid, day card and holiday page.
    /// Passing it by value keeps background rebuilds independent of later syncs.
    struct Snapshot: Equatable, Sendable {
        private struct RestBlock: Equatable, Sendable {
            let name: String
            let start: Int
            var end: Int
        }

        private let table: [Int: Entry]
        private let restBlocks: [RestBlock]

        init(overrides: [Int: Entry]) {
            table = Holidays.table.merging(overrides) { _, remote in remote }
            var blocks: [RestBlock] = []
            for (key, entry) in table.sorted(by: { $0.key < $1.key }) where entry.kind == .rest {
                if let last = blocks.last, last.name == entry.name, CalendarModel.dayKeyShifted(from: last.end, by: 1) == key {
                    blocks[blocks.count - 1].end = key
                } else {
                    blocks.append(RestBlock(name: entry.name, start: key, end: key))
                }
            }
            restBlocks = blocks
        }

        func entry(for date: Date, calendar: Calendar) -> Entry? {
            table[CalendarModel.dayKey(for: date, calendar: calendar)]
        }
    }

    /// A consecutive run of rest days sharing one name.
    struct HolidayBlock: Equatable, Sendable {
        let name: String
        let start: Date
        let end: Date

        func days(in calendar: Calendar) -> Int {
            CalendarModel.days(from: start, to: end, calendar: calendar) + 1
        }

        func daysUntil(from date: Date, calendar: Calendar) -> Int {
            CalendarModel.days(from: date, to: start, calendar: calendar)
        }

        func dateRangeLabel(relativeTo date: Date, calendar: Calendar) -> String {
            let firstYear = calendar.component(.year, from: start)
            let lastYear = calendar.component(.year, from: end)
            let crossesYear = firstYear != lastYear
            let showYear = crossesYear || firstYear != calendar.component(.year, from: date)
            let firstDate = CalendarModel.dateLabel(start, includeYear: showYear, calendar: calendar)
            guard !calendar.isDate(start, inSameDayAs: end) else { return firstDate }
            let lastDate = if calendar.isDate(start, equalTo: end, toGranularity: .month) {
                "\(calendar.component(.day, from: end))日"
            } else {
                CalendarModel.dateLabel(end, includeYear: crossesYear, calendar: calendar)
            }
            return "\(firstDate)–\(lastDate)"
        }

        /// Compact month/day range for summary cards (e.g. "1月1日–3日").
        func shortDateRangeLabel(in calendar: Calendar) -> String {
            let m1 = calendar.component(.month, from: start)
            let d1 = calendar.component(.day, from: start)
            guard !calendar.isDate(start, inSameDayAs: end) else { return "\(m1)月\(d1)日" }
            let m2 = calendar.component(.month, from: end)
            let d2 = calendar.component(.day, from: end)
            if m1 == m2 {
                return "\(m1)月\(d1)日–\(d2)日"
            }
            return "\(m1)月\(d1)日–\(m2)月\(d2)日"
        }
    }

    struct ShiftedWorkday: Equatable, Sendable {
        let date: Date
        let holidayName: String

        func belongs(to holiday: HolidayBlock) -> Bool {
            // The embedded table may omit 节 before 调休; the remote table uses the full name.
            let stem = holiday.name.hasSuffix("节") ? String(holiday.name.dropLast()) : holiday.name
            return holidayName == holiday.name || holidayName == stem
        }
    }
}

extension Holidays.Snapshot {
    /// List confirmed shifts in the next two weeks. Once the shown holiday is
    /// that close, also include its later shifts through two weeks after it ends.
    func upcomingWorkdays(from date: Date, for holiday: Holidays.HolidayBlock?, calendar: Calendar) -> [Holidays.ShiftedWorkday] {
        let today = CalendarModel.dayKey(for: date, calendar: calendar)
        guard let soon = CalendarModel.dayKeyShifted(from: today, by: 14) else { return [] }
        let holidayLimit = holiday.flatMap { block in
            CalendarModel.dayKey(for: block.start, calendar: calendar) <= soon
                ? CalendarModel.dayKeyShifted(from: CalendarModel.dayKey(for: block.end, calendar: calendar), by: 14)
                : nil
        }
        let limit = max(soon, holidayLimit ?? soon)
        return table.compactMap { key, entry -> Holidays.ShiftedWorkday? in
            guard key >= today, key <= limit, entry.kind == .work,
                  let workDate = CalendarModel.date(forDayKey: key, calendar: calendar)
            else { return nil }
            let name = entry.name.hasSuffix("调休") ? String(entry.name.dropLast(2)) : entry.name
            let workday = Holidays.ShiftedWorkday(date: workDate, holidayName: name)
            if key <= soon {
                return workday
            }
            // Date proximity alone doesn't associate a shift with a holiday.
            guard let holiday, workday.belongs(to: holiday) else { return nil }
            return workday
        }.sorted { $0.date < $1.date }
    }

    /// The next `limit` rest blocks in chronological order, including the
    /// whole block containing `date` if a holiday is already underway.
    func upcomingBlocks(from date: Date, limit: Int, calendar: Calendar) -> [Holidays.HolidayBlock] {
        guard limit > 0 else { return [] }
        let today = CalendarModel.dayKey(for: date, calendar: calendar)
        let upcoming = restBlocks.lazy.drop { $0.end < today }.compactMap { block -> Holidays.HolidayBlock? in
            guard let start = CalendarModel.date(forDayKey: block.start, calendar: calendar),
                  let end = CalendarModel.date(forDayKey: block.end, calendar: calendar)
            else { return nil }
            return Holidays.HolidayBlock(name: block.name, start: start, end: end)
        }
        return Array(upcoming.prefix(limit))
    }
}

// MARK: - Embedded table

extension Holidays {
    private static let table: [Int: Entry] = buildTable()

    private static func buildTable() -> [Int: Entry] {
        var table: [Int: Entry] = [:]

        func key(_ y: Int, _ m: Int, _ d: Int) -> Int {
            y * 10000 + m * 100 + d
        }
        func put(_ y: Int, _ m: Int, _ d: Int, _ name: String, _ kind: Kind) {
            table[key(y, m, d)] = Entry(name: name, kind: kind)
        }
        func range(_ y1: Int, _ m1: Int, _ d1: Int, _ y2: Int, _ m2: Int, _ d2: Int, _ name: String) {
            var current = key(y1, m1, d1)
            let end = key(y2, m2, d2)
            while current <= end {
                table[current] = Entry(name: name, kind: .rest)
                guard let next = CalendarModel.dayKeyShifted(from: current, by: 1) else { break }
                current = next
            }
        }

        // MARK: 2024

        range(2023, 12, 30, 2024, 1, 1, "元旦")
        range(2024, 2, 10, 2024, 2, 17, "春节")
        put(2024, 2, 4, "春节调休", .work)
        put(2024, 2, 18, "春节调休", .work)
        range(2024, 4, 4, 2024, 4, 6, "清明节")
        put(2024, 4, 7, "清明调休", .work)
        range(2024, 5, 1, 2024, 5, 5, "劳动节")
        put(2024, 4, 28, "劳动节调休", .work)
        put(2024, 5, 11, "劳动节调休", .work)
        put(2024, 6, 10, "端午节", .rest)
        range(2024, 9, 15, 2024, 9, 17, "中秋节")
        put(2024, 9, 14, "中秋调休", .work)
        range(2024, 10, 1, 2024, 10, 7, "国庆节")
        put(2024, 9, 29, "国庆调休", .work)
        put(2024, 10, 12, "国庆调休", .work)

        // MARK: 2025

        put(2025, 1, 1, "元旦", .rest)
        range(2025, 1, 28, 2025, 2, 4, "春节")
        put(2025, 1, 26, "春节调休", .work)
        put(2025, 2, 8, "春节调休", .work)
        range(2025, 4, 4, 2025, 4, 6, "清明节")
        range(2025, 5, 1, 2025, 5, 5, "劳动节")
        put(2025, 4, 27, "劳动节调休", .work)
        range(2025, 5, 31, 2025, 6, 2, "端午节")
        range(2025, 10, 1, 2025, 10, 8, "国庆节、中秋节")
        put(2025, 9, 28, "国庆节、中秋节调休", .work)
        put(2025, 10, 11, "国庆节、中秋节调休", .work)

        // MARK: 2026

        range(2026, 1, 1, 2026, 1, 3, "元旦")
        put(2026, 1, 4, "元旦调休", .work)
        range(2026, 2, 15, 2026, 2, 23, "春节")
        put(2026, 2, 14, "春节调休", .work)
        put(2026, 2, 28, "春节调休", .work)
        range(2026, 4, 4, 2026, 4, 6, "清明节")
        range(2026, 5, 1, 2026, 5, 5, "劳动节")
        put(2026, 5, 9, "劳动节调休", .work)
        range(2026, 6, 19, 2026, 6, 21, "端午节")
        range(2026, 9, 25, 2026, 9, 27, "中秋节")
        range(2026, 10, 1, 2026, 10, 7, "国庆节")
        put(2026, 9, 20, "国庆调休", .work)
        put(2026, 10, 10, "国庆调休", .work)

        return table
    }
}
