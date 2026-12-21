import Foundation

/// Lunar (Chinese calendar) annotations for a Gregorian date, using the
/// system Chinese calendar — no lookup tables needed for day/month
/// names. Solar terms come from an embedded table (see SolarTerms.swift).
enum Lunar {
    private static let chinese: Calendar = {
        var c = Calendar(identifier: .chinese)
        c.locale = Locale(identifier: "zh_CN")
        return c
    }()

    private static let dayNames = [
        "初一", "初二", "初三", "初四", "初五", "初六", "初七", "初八", "初九", "初十",
        "十一", "十二", "十三", "十四", "十五", "十六", "十七", "十八", "十九", "二十",
        "廿一", "廿二", "廿三", "廿四", "廿五", "廿六", "廿七", "廿八", "廿九", "三十",
    ]

    private static let monthNames = [
        "正月", "二月", "三月", "四月", "五月", "六月",
        "七月", "八月", "九月", "十月", "冬月", "腊月",
    ]

    private static let heavenlyStems = ["甲", "乙", "丙", "丁", "戊", "己", "庚", "辛", "壬", "癸"]
    private static let earthlyBranches = ["子", "丑", "寅", "卯", "辰", "巳", "午", "未", "申", "酉", "戌", "亥"]
    private static let zodiacAnimals = ["鼠", "牛", "虎", "兔", "龙", "蛇", "马", "羊", "猴", "鸡", "狗", "猪"]

    /// Lunar month name on day one, otherwise the lunar day name.
    static func dayText(for date: Date, timeZone: TimeZone) -> String {
        let comps = components(for: date, timeZone: timeZone)
        let day = comps.day ?? 1
        if day == 1 {
            return monthName(comps)
        }
        return dayNames[max(0, min(day - 1, dayNames.count - 1))]
    }

    /// Long text for the selected day, e.g. "七月初一 · 立秋".
    static func longText(for date: Date, calendar: Calendar) -> String {
        let comps = components(for: date, timeZone: calendar.timeZone)
        let day = comps.day ?? 1
        let dayText = dayNames[max(0, min(day - 1, dayNames.count - 1))]
        let month = monthName(comps)
        if let term = SolarTerms.term(for: date, calendar: calendar) {
            return "\(month)\(dayText) · \(term)"
        }
        return "\(month)\(dayText)"
    }

    /// Header caption for a reference date, e.g. "丙午马年 · 冬月 · 第 51 周".
    static func headerSubtitle(for date: Date, showLunar: Bool, calendar: Calendar) -> String {
        let week = calendar.component(.weekOfYear, from: date)
        guard showLunar else {
            return "第 \(week) 周"
        }
        let comps = components(for: date, timeZone: calendar.timeZone)
        let cycle = max(1, comps.year ?? 1) - 1
        let stem = heavenlyStems[cycle % heavenlyStems.count]
        let branch = earthlyBranches[cycle % earthlyBranches.count]
        let zodiac = zodiacAnimals[cycle % zodiacAnimals.count]
        return "\(stem)\(branch)\(zodiac)年 · \(monthName(comps)) · 第 \(week) 周"
    }

    private static func components(for date: Date, timeZone: TimeZone) -> DateComponents {
        var calendar = chinese
        calendar.timeZone = timeZone
        return calendar.dateComponents([.year, .month, .day], from: date)
    }

    private static func monthName(_ comps: DateComponents) -> String {
        let month = max(1, min(comps.month ?? 1, monthNames.count))
        let name = monthNames[month - 1]
        return comps.isLeapMonth == true ? "闰\(name)" : name
    }
}
