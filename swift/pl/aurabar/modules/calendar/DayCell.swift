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

        /// Lunar day 1 renders its month name ("冬月", "腊月", "闰六月").
        var isLunarMonth: Bool {
            guard case let .lunar(label) = self else { return false }
            return label.hasSuffix("月")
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

/// Rounded date figures with the crafted proportions of the Everforest menu-bar calendar.
enum CalendarTypography {
    static let yearHeading = PanelTypography.number(18, weight: .regular)
    static let monthHeading = PanelTypography.number(19, weight: .semibold)
    static let heading = PanelTypography.number(16, weight: .semibold)
    static let headerCaption = Font.system(size: 10.5, weight: .regular).monospacedDigit()
    static let dateTitle = PanelTypography.number(13.5, weight: .semibold)
    static let day = PanelTypography.number(15, weight: .medium)
    static let today = PanelTypography.number(15, weight: .semibold)
    static let adjacentDay = PanelTypography.number(15, weight: .regular)
    static let countdownNumber = PanelTypography.number(17, weight: .semibold)
    static let section = Font.system(size: 13, weight: .semibold)
    static let row = Font.system(size: 12, weight: .medium)
    static let metadata = Font.system(size: 10.5).monospacedDigit()
    static let timeStart = Font.system(size: 11, weight: .medium).monospacedDigit()
    static let timeEnd = Font.system(size: 9.5, weight: .regular).monospacedDigit()
    static let action = Font.system(size: 10.5, weight: .semibold)
    static let pill = Font.system(size: 10, weight: .medium).monospacedDigit()
    static let allDayTag = Font.system(size: 9.5, weight: .semibold)
    static let weekday = Font.system(size: 10.5, weight: .medium)
    static let weekendHeader = Font.system(size: 10.5, weight: .semibold)
    static let annotation = Font.system(size: 10, weight: .regular)
    static let namedAnnotation = Font.system(size: 10, weight: .medium)
    static let holidayBadge = Font.system(size: 8.5, weight: .semibold)
    static let marker = Font.system(size: 9, weight: .semibold)
    static let chevron = Font.system(size: 10.5, weight: .semibold)
}

enum CalendarMetrics {
    static let width: CGFloat = 360
    static let cardRadius: CGFloat = 15
    static let cardInset: CGFloat = 11
    static let gridHorizontalInset: CGFloat = 8
    static let gridVerticalInset: CGFloat = 6.5
    static let tileRadius: CGFloat = 10
    static let gap: CGFloat = 8
    static let sectionGap: CGFloat = 7
    static let controlHeight: CGFloat = 26
    static let weekdayHeight: CGFloat = 15
    static let weekdayGap: CGFloat = 4
    static let rowGap: CGFloat = 2
    static let columnGap: CGFloat = 2
    static let dayHeight: CGFloat = 38
    static let numberHeight: CGFloat = 18
    static let badgeSize: CGFloat = 11
    static let badgeRadius: CGFloat = 3.5
    static let annotationHeight: CGFloat = 11.5
    static let indicatorHeight: CGFloat = 4
    static let eventDotDiameter: CGFloat = 3.5
    static let lunarBarWidth: CGFloat = 11
    static let lunarBarHeight: CGFloat = 1.5
    static let eventRowHeight: CGFloat = 30
    static let allDayRowHeight: CGFloat = 24
    static let monthHeight: CGFloat = 44
    static let monthGridInnerHeight =
        weekdayHeight + weekdayGap + 1 + weekdayGap
            + CGFloat(CalendarModel.weeksPerGrid) * dayHeight
            + CGFloat(CalendarModel.weeksPerGrid - 1) * rowGap
    static let monthGridHeight = monthGridInnerHeight + 2 * gridVerticalInset
}

struct CalendarPalette: Equatable {
    static let backdrop: PanelBackdropStyle = .paper

    struct Inks: Equatable {
        let primary: Color
        let weekend: Color
        let secondary: Color
        let weekendHeader: Color
        let accent: Color
        let aqua: Color
        let lunarMonth: Color
        let rest: Color
        let work: Color

        fileprivate init(theme: Theme, contrast: PaletteContrast) {
            primary = contrast.text(theme.textPrimarySeed)
            weekend = contrast.text(PaletteContrast.blend(theme.textPrimarySeed, toward: theme.textSecondarySeed, by: 0.34))
            secondary = contrast.text(theme.textSecondarySeed)
            weekendHeader = contrast.text(theme.orange)
            accent = contrast.text(theme.accent)
            aqua = contrast.text(theme.aqua)
            lunarMonth = contrast.text(theme.warning)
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
        let border: Color

        fileprivate init(fill: Color, seed: Color, borderOpacity: Double) {
            self.fill = fill
            let resolvedInk = PaletteContrast(against: [fill]).text(seed)
            ink = resolvedInk
            border = resolvedInk.opacity(borderOpacity)
        }
    }

    let panelTheme: Theme
    let panel: Inks
    let selection: Inks
    let summary: Inks
    let todayIdle: Inks
    let adjacent: Color
    let gridAdjacent: Color
    let rule: Color
    let capsuleFill: Color
    let hoverSurface: Color
    let gridHoverSurface: Color
    let todayFill: Color
    let todayFillTop: Color
    let todayInk: Color
    let todaySubInk: Color
    let todayIdleFill: Color
    let todayIdleBorder: Color
    let selectionFill: Color
    let selectionHover: Color
    let selectionBorder: Color
    let summaryFill: Color
    let summaryHover: Color
    let rowFill: Color
    let rowBorder: Color
    let liveRowFill: Color
    let liveRowBorder: Color
    let allDayFill: Color
    let allDayBorder: Color
    let restBadge: Badge
    let workBadge: Badge
    let eventSlots: [Color]

    init(theme: Theme) {
        let background = theme.background
        let isDark = theme.isDark
        rule = theme.cardBorder
        summaryFill = theme.cardBackground
        capsuleFill = isDark
            ? PaletteContrast.blend(background, toward: theme.textPrimarySeed, by: 0.03)
            : PaletteContrast.blend(background, toward: .white, by: 0.5)
        hoverSurface = PaletteContrast.blend(background, toward: theme.textPrimarySeed, by: isDark ? 0.03 : 0.045)
        gridHoverSurface = PaletteContrast.blend(summaryFill, toward: theme.textPrimarySeed, by: isDark ? 0.025 : 0.045)
        summaryHover = PaletteContrast.blend(summaryFill, toward: theme.textPrimarySeed, by: isDark ? 0.025 : 0.035)

        let panelContrast = PaletteContrast(against: theme.panelInkSurfaces(for: Self.backdrop) + [hoverSurface, capsuleFill])
        panel = Inks(theme: theme, contrast: panelContrast)
        adjacent = panelContrast.text(PaletteContrast.blend(theme.textSecondarySeed, toward: background, by: 0.35))

        var chrome = theme
        chrome.textPrimary = panel.primary
        chrome.textSecondary = panel.secondary
        panelTheme = chrome

        let summarySurfaces = [summaryFill, summaryHover, gridHoverSurface]
        let summaryContrast = PaletteContrast(against: summarySurfaces)
        summary = Inks(theme: theme, contrast: summaryContrast)
        gridAdjacent = summaryContrast.text(PaletteContrast.blend(theme.textSecondarySeed, toward: summaryFill, by: 0.42))

        // Solid jewel tile when Today is selected (Everforest Sage #A7C080 + #1E2326 dark ink).
        let todayBase = PaletteContrast(against: summarySurfaces + [background]).mark(theme.accent)
        todayFill = todayBase
        let candidateTop = PaletteContrast.blend(todayBase, toward: .white, by: isDark ? 0.02 : 0.012)
        let candidateContrast = PaletteContrast(against: [todayBase, candidateTop])
        let env = EnvironmentValues()
        let canSpan = max(
            candidateContrast.contrast(Color.white.resolve(in: env)),
            candidateContrast.contrast(Color.black.resolve(in: env)),
        ) >= 4.55
        todayFillTop = canSpan ? candidateTop : todayBase
        let todayContrast = PaletteContrast(against: [todayFill, todayFillTop])
        let preferredTodaySeed = isDark ? summaryFill : background
        todayInk = todayContrast.text(preferredTodaySeed)
        todaySubInk = todayContrast.text(PaletteContrast.blend(todayInk, toward: todayFill, by: 0.10))

        // Tinted bg_green anchor when Today is not selected.
        todayIdleFill = PaletteContrast.blend(summaryFill, toward: todayFill, by: isDark ? 0.21 : 0.16)
        todayIdleBorder = todayFill.opacity(isDark ? 0.46 : 0.42)
        todayIdle = Inks(theme: theme, contrast: PaletteContrast(against: [todayIdleFill]))

        // Elevated neutral frame when another date is selected (guaranteed > 1.1x contrast against summaryFill).
        selectionFill = PaletteContrast.blend(summaryFill, toward: theme.textPrimarySeed, by: isDark ? 0.08 : 0.16)
        selectionHover = PaletteContrast.blend(selectionFill, toward: theme.textPrimarySeed, by: 0.03)
        selection = Inks(theme: theme, contrast: PaletteContrast(against: [selectionFill, selectionHover]))
        selectionBorder = selection.primary.opacity(isDark ? 0.30 : 0.26)

        // Agenda row surfaces (canonical Everforest bg1, bg_green, bg_yellow).
        rowFill = isDark
            ? PaletteContrast.blend(summaryFill, toward: background, by: 0.78)
            : PaletteContrast.blend(background, toward: .white, by: 0.55)
        rowBorder = rule.opacity(isDark ? 0.68 : 0.75)
        liveRowFill = todayIdleFill
        liveRowBorder = todayFill.opacity(isDark ? 0.40 : 0.35)
        allDayFill = PaletteContrast.blend(summaryFill, toward: theme.warning, by: isDark ? 0.18 : 0.16)
        allDayBorder = summary.lunarMonth.opacity(isDark ? 0.28 : 0.24)

        // Micro-seal holiday & makeup workday stamps (canonical bg_red + red / bg2 + grey2).
        let restSealFill = PaletteContrast.blend(summaryFill, toward: theme.rest, by: isDark ? 0.16 : 0.14)
        let workSealFill = PaletteContrast.blend(summaryFill, toward: theme.textSecondarySeed, by: isDark ? 0.22 : 0.15)
        restBadge = Badge(fill: restSealFill, seed: theme.rest, borderOpacity: 0.32)
        workBadge = Badge(fill: workSealFill, seed: theme.textSecondarySeed, borderOpacity: 0.26)

        let rowContrast = PaletteContrast(against: [summaryFill, rowFill, liveRowFill])
        eventSlots = [
            rowContrast.mark(theme.accent),
            rowContrast.mark(theme.aqua),
            rowContrast.mark(theme.orange),
            rowContrast.mark(theme.warning),
        ]
    }

    func badge(for kind: Holidays.Kind) -> Badge {
        kind == .rest ? restBadge : workBadge
    }

    func eventMark(_ color: Color?, fallbackSlot: Int = 0) -> Color {
        guard let color else {
            return eventSlots[abs(fallbackSlot) % eventSlots.count]
        }
        return PaletteContrast(against: [summaryFill, rowFill]).mark(color)
    }
}

struct CalendarRule: View {
    let color: Color
    var fadedEdges = false
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Group {
            if fadedEdges {
                LinearGradient(
                    stops: [
                        .init(color: color.opacity(0), location: 0),
                        .init(color: color, location: 0.10),
                        .init(color: color, location: 0.90),
                        .init(color: color.opacity(0), location: 1),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing,
                )
            } else {
                Rectangle().fill(color)
            }
        }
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

/// Retains native button semantics while styling recessed calendar tiles and cards.
struct CalendarControlStyle: ButtonStyle {
    enum Appearance {
        case plain, gridPlain, todaySelected, todayIdle, selected, summary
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
            label
                .background {
                    switch appearance {
                    case .plain:
                        shape.fill(highlighted ? palette.hoverSurface : .clear)
                    case .gridPlain:
                        shape.fill(highlighted ? palette.gridHoverSurface : .clear)
                    case .todaySelected:
                        shape.fill(
                            LinearGradient(
                                colors: [palette.todayFillTop, palette.todayFill],
                                startPoint: .top,
                                endPoint: .bottom,
                            ),
                        )
                    case .todayIdle:
                        shape.fill(palette.todayIdleFill)
                    case .selected:
                        shape.fill(highlighted ? palette.selectionHover : palette.selectionFill)
                    case .summary:
                        shape.fill(highlighted ? palette.summaryHover : palette.summaryFill)
                    }
                }
                .overlay {
                    switch appearance {
                    case .todaySelected:
                        shape.strokeBorder(Color.white.opacity(palette.panelTheme.isDark ? 0.24 : 0.28), lineWidth: 0.75)
                            .allowsHitTesting(false)
                    case .todayIdle:
                        shape.strokeBorder(palette.todayIdleBorder, lineWidth: 1)
                            .allowsHitTesting(false)
                    case .selected:
                        shape.strokeBorder(palette.selectionBorder, lineWidth: 1)
                            .allowsHitTesting(false)
                    case .summary:
                        shape.strokeBorder(highlighted ? palette.panel.accent.opacity(0.45) : palette.rule, lineWidth: 1)
                            .allowsHitTesting(false)
                    case .plain, .gridPlain:
                        EmptyView()
                    }
                }
                .contentShape(Rectangle())
                .scaleEffect(enabled && pressed && !reduceMotion ? 0.96 : 1)
                .onHover { hovered = $0 }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: pressed)
        }
    }
}

/// Whole-cell rounded tile with optical shoulder-anchored holiday micro-seal and multi-color event dots.
struct DayCell: View, Equatable {
    private static let maximumDots = 3

    let data: DayCellData
    let isSelected: Bool
    let eventColors: [Color]
    let calendar: Calendar
    let palette: CalendarPalette
    let action: () -> Void

    init(
        data: DayCellData,
        isSelected: Bool,
        eventCount: Int,
        calendar: Calendar,
        palette: CalendarPalette,
        action: @escaping () -> Void,
    ) {
        self.data = data
        self.isSelected = isSelected
        eventColors = (0 ..< min(eventCount, Self.maximumDots)).map { palette.eventMark(nil, fallbackSlot: $0) }
        self.calendar = calendar
        self.palette = palette
        self.action = action
    }

    init(
        data: DayCellData,
        isSelected: Bool,
        eventColors: [Color],
        calendar: Calendar,
        palette: CalendarPalette,
        action: @escaping () -> Void,
    ) {
        self.data = data
        self.isSelected = isSelected
        self.eventColors = eventColors
        self.calendar = calendar
        self.palette = palette
        self.action = action
    }

    static func == (lhs: DayCell, rhs: DayCell) -> Bool {
        lhs.data == rhs.data && lhs.isSelected == rhs.isSelected
            && lhs.eventColors == rhs.eventColors && lhs.calendar == rhs.calendar && lhs.palette == rhs.palette
    }

    private var isTodaySelected: Bool {
        data.day.isToday && isSelected
    }

    private var isTodayIdle: Bool {
        data.day.isToday && !isSelected
    }

    private var isSelectedOnly: Bool {
        !data.day.isToday && isSelected
    }

    private var tileAppearance: CalendarControlStyle.Appearance {
        if isTodaySelected {
            return .todaySelected
        }
        if isTodayIdle {
            return .todayIdle
        }
        if isSelectedOnly {
            return .selected
        }
        return .gridPlain
    }

    private var inks: CalendarPalette.Inks {
        if isTodayIdle {
            return palette.todayIdle
        }
        if isSelectedOnly {
            return palette.selection
        }
        return palette.summary
    }

    private var isDimmedAdjacent: Bool {
        !data.day.isInDisplayedMonth && !isSelected && !data.day.isToday
    }

    private var numberColor: Color {
        if isTodaySelected {
            return palette.todayInk
        }
        if isTodayIdle {
            return inks.accent
        }
        if isDimmedAdjacent {
            return palette.gridAdjacent
        }
        return data.isDayOff ? inks.weekend : inks.primary
    }

    private var annotationColor: Color {
        if isTodaySelected {
            return palette.todaySubInk
        }
        if isDimmedAdjacent {
            return switch data.annotation {
            case .solarTerm, .festival: inks.aqua.opacity(0.62)
            case let .lunar(label) where label.hasSuffix("月"): inks.lunarMonth.opacity(0.65)
            default: palette.gridAdjacent
            }
        }
        return switch data.annotation {
        case .festival, .solarTerm: inks.aqua
        case let .lunar(label) where label.hasSuffix("月"): inks.lunarMonth
        case .lunar, nil: inks.secondary
        }
    }

    private var annotationFont: Font {
        switch data.annotation {
        case .solarTerm, .festival: CalendarTypography.namedAnnotation
        case let .lunar(label) where label.hasSuffix("月"): CalendarTypography.namedAnnotation
        case .lunar, nil: CalendarTypography.annotation
        }
    }

    private var numberRow: some View {
        Text(verbatim: String(data.day.day))
            .font(data.day.isToday ? CalendarTypography.today : (isDimmedAdjacent ? CalendarTypography.adjacentDay : CalendarTypography.day))
            .foregroundStyle(numberColor)
            .overlay(alignment: .topTrailing) {
                shoulderSeal
                    .alignmentGuide(.top) { _ in 2 }
                    .alignmentGuide(.trailing) { _ in
                        data.day.day < 10 ? -2.0 : -1.2
                    }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .frame(height: CalendarMetrics.numberHeight)
    }

    @ViewBuilder
    private var shoulderSeal: some View {
        if let holiday = data.holiday {
            let seal = palette.badge(for: holiday.kind)
            let shape = RoundedRectangle(cornerRadius: CalendarMetrics.badgeRadius)
            let fill = isTodaySelected ? palette.todayInk.opacity(0.16) : seal.fill
            let ink = isTodaySelected ? palette.todayInk : seal.ink
            let stroke = isTodaySelected ? palette.todayInk.opacity(0.28) : seal.border
            Text(holiday.kind.badge)
                .font(CalendarTypography.holidayBadge)
                .foregroundStyle(ink)
                .frame(width: CalendarMetrics.badgeSize, height: CalendarMetrics.badgeSize)
                .background(fill, in: shape)
                .overlay {
                    shape.strokeBorder(stroke, lineWidth: 0.6)
                        .allowsHitTesting(false)
                }
                .opacity(isDimmedAdjacent ? 0.68 : 1)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var bottomIndicator: some View {
        if !eventColors.isEmpty {
            let count = min(eventColors.count, Self.maximumDots)
            HStack(spacing: 2.2) {
                ForEach(0 ..< count, id: \.self) { index in
                    let dotFill: Color = if isTodaySelected {
                        palette.todayInk.opacity(index == 0 ? 0.90 : (index == 1 ? 0.65 : 0.45))
                    } else {
                        eventColors[index].opacity(isDimmedAdjacent ? 0.55 : 1)
                    }
                    Circle()
                        .fill(dotFill)
                        .frame(width: CalendarMetrics.eventDotDiameter, height: CalendarMetrics.eventDotDiameter)
                }
            }
            .frame(height: CalendarMetrics.indicatorHeight)
            .accessibilityHidden(true)
        } else if data.annotation?.isLunarMonth == true {
            let barFill = isTodaySelected
                ? palette.todayInk.opacity(0.72)
                : inks.lunarMonth.opacity(isDimmedAdjacent ? 0.48 : 0.78)
            Capsule()
                .fill(barFill)
                .frame(width: CalendarMetrics.lunarBarWidth, height: CalendarMetrics.lunarBarHeight)
                .frame(height: CalendarMetrics.indicatorHeight)
                .accessibilityHidden(true)
        } else {
            Color.clear
                .frame(height: CalendarMetrics.indicatorHeight)
                .accessibilityHidden(true)
        }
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
        if !eventColors.isEmpty {
            parts.append("\(eventColors.count) 项日程")
        }
        return parts.joined(separator: "，")
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 1) {
                numberRow
                Text(data.annotation?.shortText ?? "")
                    .font(annotationFont)
                    .foregroundStyle(annotationColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.88)
                    .frame(height: CalendarMetrics.annotationHeight)
                bottomIndicator
            }
            .padding(.horizontal, 1.5)
            .frame(maxWidth: .infinity)
            .frame(height: CalendarMetrics.dayHeight)
        }
        .buttonStyle(CalendarControlStyle(palette: palette, appearance: tileAppearance))
        .accessibilityLabel(accessibilityText)
        .accessibilityHint(data.day.isInDisplayedMonth ? "" : "切换到该日期所在月份")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
