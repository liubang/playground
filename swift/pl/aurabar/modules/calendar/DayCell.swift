import SwiftUI

/// Month annotations are built off the main actor and reused when selecting a day.
struct DayCellData: Equatable, Identifiable, Sendable {
    enum Annotation: Equatable, Sendable {
        case lunar(String)
        case solarTerm(String)
        case festival(String)

        var text: String {
            switch self {
            case let .lunar(text), let .solarTerm(text), let .festival(text): text
            }
        }

        /// A compound holiday has room for its first name in a day cell; the
        /// selected-day details and VoiceOver still use the complete name.
        var shortText: String {
            guard case let .festival(name) = self else { return text }
            return name.split(separator: "、", maxSplits: 1).first.map(String.init) ?? name
        }
    }

    enum NumberRole: Equatable {
        case today, adjacent, statutoryRest, weekend, workday
    }

    let day: CalendarDay
    /// Prefix the first date of each spillover run without replacing its annotation.
    let boundaryMonth: Int?
    let annotation: Annotation?
    let holiday: Holidays.Entry?

    var id: Date {
        day.date
    }

    static func month(
        _ grid: [CalendarDay],
        showLunar: Bool,
        calendar: Calendar,
        holidays: Holidays.Snapshot,
    ) -> [Self] {
        // Label a holiday run once, even when it straddles the displayed month.
        var previousHoliday: Holidays.Entry?
        var previousWasCurrent = true
        return grid.map { day in
            let holiday = holidays.entry(for: day.date, calendar: calendar)
            let boundaryMonth = !day.isInDisplayedMonth && previousWasCurrent ? calendar.component(.month, from: day.date) : nil
            defer {
                previousHoliday = holiday
                previousWasCurrent = day.isInDisplayedMonth
            }
            let annotation: Annotation? = if let holiday, holiday.isStatutoryFestival, holiday != previousHoliday {
                .festival(holiday.name)
            } else if showLunar {
                if let term = SolarTerms.term(for: day.date, calendar: calendar) {
                    .solarTerm(term)
                } else {
                    .lunar(Lunar.dayText(for: day.date, timeZone: calendar.timeZone))
                }
            } else {
                nil
            }
            return Self(day: day, boundaryMonth: boundaryMonth, annotation: annotation, holiday: holiday)
        }
    }

    var isDayOff: Bool {
        Holidays.isDayOff(isWeekend: day.isWeekend, kind: holiday?.kind)
    }

    var numberRole: NumberRole {
        if day.isToday {
            return .today
        }
        if !day.isInDisplayedMonth {
            return .adjacent
        }
        if holiday?.kind == .rest {
            return .statutoryRest
        }
        return isDayOff ? .weekend : .workday
    }
}

// MARK: - Calendar design tokens

/// Rounded date figures with the compact proportions of a menu-bar calendar.
enum CalendarTypography {
    static let heading = PanelTypography.number(16)
    static let dateTitle = PanelTypography.number(14)
    static let day = PanelTypography.number(15, weight: .regular)
    static let today = PanelTypography.number(15, weight: .bold)
    static let adjacentDay = PanelTypography.number(12, weight: .regular)
    static let monthPrefix = PanelTypography.number(9, weight: .medium)
    static let section = Font.system(size: 13, weight: .semibold)
    static let row = Font.system(size: 13, weight: .medium)
    static let metadata = Font.system(size: 11).monospacedDigit()
    static let time = Font.system(size: 11, weight: .medium).monospacedDigit()
    static let action = Font.system(size: 11, weight: .semibold)
    static let weekday = Font.system(size: 10, weight: .medium)
    static let weekendHeader = weekday.weight(.semibold)
    static let annotation = Font.system(size: 10)
    static let namedAnnotation = annotation.weight(.medium)
    static let holidayBadge = Font.system(size: 8, weight: .semibold)
    static let marker = Font.system(size: 9, weight: .semibold)
    static let chevron = Font.system(size: 11, weight: .semibold)
}

enum CalendarMetrics {
    static let width: CGFloat = 340
    static let cardRadius: CGFloat = 9
    static let cardInset: CGFloat = 10
    static let dateStripInset: CGFloat = 4
    static let tileRadius: CGFloat = 7
    static let gap: CGFloat = 8
    static let sectionGap: CGFloat = 10
    static let controlHeight: CGFloat = 28
    static let weekdayHeight: CGFloat = 16
    static let weekdayGap: CGFloat = 4
    static let dayHeight: CGFloat = 43
    static let numberHeight: CGFloat = 24
    static let todayDiameter: CGFloat = 22
    static let adjacentTodayDiameter: CGFloat = 18
    static let badgeSize: CGFloat = 10
    static let annotationHeight: CGFloat = 12
    static let eventDotDiameter: CGFloat = 3.5
    static let eventRowHeight: CGFloat = 32
    static let monthHeight: CGFloat = 50
    static let monthGridHeight = weekdayHeight + weekdayGap + CGFloat(CalendarModel.weeksPerGrid) * dayHeight
}

struct CalendarPalette: Equatable {
    static let backdrop: PanelBackdropStyle = .paper

    struct Inks: Equatable {
        let primary: Color
        let secondary: Color
        let accent: Color
        let rest: Color
        let work: Color

        fileprivate init(theme: Theme, contrast: PaletteContrast) {
            primary = contrast.text(theme.textPrimarySeed)
            secondary = contrast.text(theme.textSecondarySeed)
            accent = contrast.text(theme.accent)
            rest = contrast.text(theme.rest)
            work = contrast.text(theme.warning)
        }

        func holiday(_ kind: Holidays.Kind) -> Color {
            kind == .rest ? rest : work
        }
    }

    struct Badge: Equatable {
        let fill: Color
        let ink: Color

        fileprivate init(fill: Color, on theme: Theme) {
            self.fill = fill
            ink = theme.textInk(theme.background, on: fill)
        }
    }

    let panelTheme: Theme
    let panel: Inks
    let selection: Inks
    let summary: Inks
    let adjacent: Color
    let rule: Color
    let hoverSurface: Color
    let todayFill: Color
    let todayInk: Color
    let selectionFill: Color
    let selectionHover: Color
    let summaryFill: Color
    let summaryHover: Color
    let restBadge: Badge
    let workBadge: Badge

    init(theme: Theme) {
        let background = theme.background
        let isDark = theme.isDark
        // The panel, card and rule are the theme's actual colors. Resolve inks
        // locally, without borrowing the app's brighter glass-card text.
        rule = theme.cardBorder
        summaryFill = theme.cardBackground
        hoverSurface = PaletteContrast.blend(background, toward: summaryFill, by: 0.45)
        summaryHover = PaletteContrast.blend(summaryFill, toward: theme.textPrimarySeed, by: 0.025)
        let contrast = PaletteContrast(against: theme.panelInkSurfaces(for: Self.backdrop) + [hoverSurface])
        panel = Inks(theme: theme, contrast: contrast)
        adjacent = contrast.text(PaletteContrast.blend(theme.textSecondarySeed, toward: background, by: 0.35))
        var chrome = theme
        chrome.textPrimary = panel.primary
        chrome.textSecondary = panel.secondary
        panelTheme = chrome

        todayFill = contrast.mark(theme.accent)
        todayInk = theme.textInk(background, on: todayFill)
        selectionFill = PaletteContrast.blend(background, toward: todayFill, by: isDark ? 0.11 : 0.21)
        selectionHover = PaletteContrast.blend(selectionFill, toward: theme.textPrimarySeed, by: 0.025)
        selection = Inks(theme: theme, contrast: PaletteContrast(against: [selectionFill, selectionHover]))
        summary = Inks(theme: theme, contrast: PaletteContrast(against: [summaryFill, summaryHover]))
        restBadge = Badge(fill: theme.rest, on: theme)
        workBadge = Badge(fill: theme.warning, on: theme)
    }

    func badge(for kind: Holidays.Kind) -> Badge {
        kind == .rest ? restBadge : workBadge
    }

    func eventMark(_ color: Color?) -> Color {
        guard let color else { return summary.accent }
        return PaletteContrast(against: [summaryFill]).mark(color)
    }
}

struct CalendarRule: View {
    let color: Color
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle()
            .fill(color)
            .frame(height: 1 / displayScale)
            .accessibilityHidden(true)
    }
}

struct CalendarChevron: View {
    var symbol = "chevron.right"
    let palette: CalendarPalette

    var body: some View {
        Image(systemName: symbol)
            .font(CalendarTypography.chevron)
            .foregroundStyle(palette.panel.secondary)
            .accessibilityHidden(true)
    }
}

/// Retains the native button semantics without putting a border around every control.
struct CalendarControlStyle: ButtonStyle {
    enum Appearance {
        case plain, today, selected, summary
    }

    let palette: CalendarPalette
    var appearance: Appearance = .plain
    var radius = CalendarMetrics.tileRadius

    func makeBody(configuration: Configuration) -> some View {
        Control(label: configuration.label, pressed: configuration.isPressed, palette: palette, appearance: appearance, radius: radius)
    }

    private struct Control: View {
        let label: Configuration.Label
        let pressed: Bool
        let palette: CalendarPalette
        let appearance: Appearance
        let radius: CGFloat
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: radius)
            let highlighted = enabled && (hovered || pressed)
            let fill = switch appearance {
            case .plain: highlighted ? palette.hoverSurface : Color.clear
            case .today: Color.clear // The number disc is the whole indicator.
            case .selected: highlighted ? palette.selectionHover : palette.selectionFill
            case .summary: highlighted ? palette.summaryHover : palette.summaryFill
            }
            label
                .background(fill, in: shape)
                .contentShape(Rectangle())
                .scaleEffect(enabled && pressed && !reduceMotion ? 0.97 : 1)
                .onHover { hovered = $0 }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: pressed)
        }
    }
}

/// The date, annotation and event dots share a centerline; the holiday mark lives in the margin.
struct DayCell: View, Equatable {
    private static let maximumDots = 3

    let data: DayCellData
    let isSelected: Bool
    let eventCount: Int
    let calendar: Calendar
    let palette: CalendarPalette
    let action: () -> Void

    static func == (lhs: DayCell, rhs: DayCell) -> Bool {
        lhs.data == rhs.data && lhs.isSelected == rhs.isSelected
            && lhs.eventCount == rhs.eventCount && lhs.calendar == rhs.calendar && lhs.palette == rhs.palette
    }

    private var isSelectedTile: Bool {
        isSelected && !data.day.isToday
    }

    private var inks: CalendarPalette.Inks {
        isSelectedTile ? palette.selection : palette.panel
    }

    private var quietInk: Color {
        data.day.isInDisplayedMonth || isSelectedTile ? inks.secondary : palette.adjacent
    }

    private var numberColor: Color {
        switch data.numberRole {
        case .today: palette.todayInk
        case .adjacent: quietInk
        case .statutoryRest: inks.rest
        case .weekend: inks.secondary
        case .workday: inks.primary
        }
    }

    private var annotationColor: Color {
        guard data.day.isInDisplayedMonth else { return quietInk }
        return switch data.annotation {
        case .festival: inks.rest
        case .solarTerm: inks.accent
        case .lunar, nil: inks.secondary
        }
    }

    private var annotationFont: Font {
        switch data.annotation {
        case .solarTerm, .festival: CalendarTypography.namedAnnotation
        case .lunar, nil: CalendarTypography.annotation
        }
    }

    private var number: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if let month = data.boundaryMonth {
                Text(verbatim: "\(month)/")
                    .font(CalendarTypography.monthPrefix)
                    .foregroundStyle(quietInk)
            }
            if data.day.isToday {
                let inMonth = data.day.isInDisplayedMonth
                let diameter = inMonth ? CalendarMetrics.todayDiameter : CalendarMetrics.adjacentTodayDiameter
                Text(verbatim: String(data.day.day))
                    .font(inMonth ? CalendarTypography.today : CalendarTypography.adjacentDay.weight(.bold))
                    .foregroundStyle(numberColor)
                    .frame(width: diameter, height: diameter)
                    .background(palette.todayFill, in: Circle())
            } else {
                Text(verbatim: String(data.day.day))
                    .font(data.day.isInDisplayedMonth ? CalendarTypography.day : CalendarTypography.adjacentDay)
                    .foregroundStyle(numberColor)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        // A spillover date with a corner badge needs room for both labels.
        .padding(.trailing, data.boundaryMonth != nil && data.holiday != nil ? CalendarMetrics.badgeSize : 0)
        .frame(maxWidth: .infinity)
        .frame(height: CalendarMetrics.numberHeight)
    }

    private var accessibilityText: String {
        let date = data.day.date
        var parts = [
            CalendarModel.dateLabel(date, includeYear: true, calendar: calendar),
            CalendarModel.weekdayName(date, calendar: calendar),
        ]
        if data.day.isToday {
            parts.append("今天")
        }
        if !data.day.isInDisplayedMonth {
            parts.append("非本月")
        }
        if let holiday = data.holiday {
            parts.append("\(holiday.name)\(holiday.kind == .rest ? "休假" : "补班")")
        }
        if let annotation = data.annotation, annotation.text != data.holiday?.name {
            parts.append(annotation.text)
        }
        if eventCount > 0 {
            parts.append("\(eventCount) 项日程")
        }
        return parts.joined(separator: "，")
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 1) {
                number
                Text(data.annotation?.shortText ?? "")
                    .font(annotationFont)
                    .foregroundStyle(annotationColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                    .frame(height: CalendarMetrics.annotationHeight)
                dots
            }
            .padding(.horizontal, 2)
            .frame(maxWidth: .infinity)
            .frame(height: CalendarMetrics.dayHeight)
            .overlay(alignment: .topTrailing) { badge }
        }
        .buttonStyle(CalendarControlStyle(palette: palette, appearance: data.day.isToday ? .today : (isSelectedTile ? .selected : .plain)))
        .accessibilityLabel(accessibilityText)
        .accessibilityHint(data.day.isInDisplayedMonth ? "" : "切换到该日期所在月份")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// Up to three dots on the tile's centerline; more appointments read as three.
    private var dots: some View {
        HStack(spacing: 2) {
            ForEach(0 ..< min(eventCount, Self.maximumDots), id: \.self) { _ in
                Circle()
                    .fill(quietInk)
                    .frame(width: CalendarMetrics.eventDotDiameter, height: CalendarMetrics.eventDotDiameter)
            }
        }
        .frame(height: CalendarMetrics.eventDotDiameter)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var badge: some View {
        if let holiday = data.holiday {
            let badge = palette.badge(for: holiday.kind)
            let usesBox = holiday.kind == .rest || data.day.isInDisplayedMonth
            Text(holiday.kind.badge)
                .font(CalendarTypography.holidayBadge)
                .foregroundStyle(usesBox ? badge.ink : inks.holiday(holiday.kind))
                .frame(width: CalendarMetrics.badgeSize, height: CalendarMetrics.badgeSize)
                .background(usesBox ? badge.fill : .clear, in: RoundedRectangle(cornerRadius: 2))
                .padding(.top, 1)
                .accessibilityHidden(true)
        }
    }
}
