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
    }

    let day: CalendarDay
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
        var previousHoliday: Holidays.Entry?
        return grid.map { day in
            let holiday = holidays.entry(for: day.date, calendar: calendar)
            guard day.isInDisplayedMonth else { return Self(day: day, annotation: nil, holiday: holiday) }
            defer { previousHoliday = holiday }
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
            return Self(day: day, annotation: annotation, holiday: holiday)
        }
    }

    var isDayOff: Bool {
        Holidays.isDayOff(isWeekend: day.isWeekend, kind: holiday?.kind)
    }
}

/// Calendar type scale for a compact desktop popover.
enum CalendarTypography {
    static let heading = PanelTypography.number(26)
    static let index = PanelTypography.number(28)
    static let month = PanelTypography.number(19)
    static let day = PanelTypography.number(16, weight: .medium)
    static let activeDay = PanelTypography.number(16)
    static let adjacentDay = PanelTypography.number(14, weight: .regular)
    static let section = Font.system(size: 14, weight: .semibold)
    static let row = Font.system(size: 13, weight: .medium)
    static let metadata = Font.system(size: 11).monospacedDigit()
    static let action = Font.system(size: 11, weight: .semibold)
    static let annotation = Font.system(size: 10)
    static let marker = Font.system(size: 9, weight: .semibold)
    static let chevron = Font.system(size: 10, weight: .semibold)
}

enum CalendarMetrics {
    static let plateRadius: CGFloat = 14
    static let plateInset: CGFloat = 8
    static let tileRadius: CGFloat = 7
    static let gap: CGFloat = 8
    static let sectionGap: CGFloat = 12
    static let controlHeight: CGFloat = 28
    static let dayHeight: CGFloat = 42
    static let monthHeight: CGFloat = 48
}

struct CalendarPalette: Equatable {
    let plate: Color
    let hoverSurface: Color
    let primary: Color
    let secondary: Color
    let adjacent: Color
    let accent: Color
    let rest: Color
    let weekend: Color
    let work: Color
    let accentMark: Color

    let selectionFill: Color
    let selectionHover: Color
    let selectionInk: Color
    let selectionSecondary: Color
    let selectionMark: Color
    private let selectionRest: Color
    private let selectionWork: Color

    let summaryFill: Color
    let summaryHover: Color
    let summaryInk: Color
    let summarySecondary: Color
    let summaryAccent: Color

    init(theme: Theme) {
        let isDark = theme.isDark
        plate = theme.insetSurface
        hoverSurface = PaletteContrast.blend(plate, toward: theme.textPrimary, by: isDark ? 0.055 : 0.065)
        let contrast = PaletteContrast(against: theme.inkSurfaces + [plate, hoverSurface])
        primary = contrast.text(theme.textPrimary)
        secondary = contrast.text(theme.textSecondary)
        adjacent = contrast.text(PaletteContrast.blend(theme.textSecondary, toward: theme.background, by: 0.24))
        accent = contrast.text(theme.accent)
        rest = contrast.text(theme.rest)
        weekend = contrast.text(PaletteContrast.blend(theme.rest, toward: theme.textSecondary, by: 0.50))
        work = contrast.text(theme.warning)
        accentMark = contrast.mark(theme.accent)

        // A tint keeps the plate's appearance; the outline identifies selection even with low-chroma accents.
        selectionFill = theme.badgeFill(accentMark)
        selectionHover = PaletteContrast.blend(selectionFill, toward: accentMark, by: isDark ? 0.035 : 0.07)
        let onSelection = PaletteContrast(against: [selectionFill, selectionHover])
        selectionInk = onSelection.text(theme.accent)
        selectionSecondary = onSelection.text(theme.textSecondary)
        selectionRest = onSelection.text(theme.rest)
        selectionWork = onSelection.text(theme.warning)
        selectionMark = PaletteContrast(against: [plate, selectionFill, selectionHover]).mark(accentMark)

        // Wash the larger summary card more lightly than a selected tile.
        summaryFill = PaletteContrast.blend(theme.cardBackground, toward: accentMark, by: isDark ? 0.08 : 0.06)
        summaryHover = PaletteContrast.blend(summaryFill, toward: accentMark, by: isDark ? 0.035 : 0.05)
        let onSummary = PaletteContrast(against: [summaryFill, summaryHover])
        summaryInk = onSummary.text(theme.textPrimary)
        summarySecondary = onSummary.text(theme.textSecondary)
        summaryAccent = onSummary.text(theme.accent)
    }

    func ink(for kind: Holidays.Kind, selected: Bool = false) -> Color {
        switch (kind, selected) {
        case (.rest, false): rest
        case (.work, false): work
        case (.rest, true): selectionRest
        case (.work, true): selectionWork
        }
    }
}

/// Retains the native button semantics without putting a border around every control.
struct CalendarControlStyle: ButtonStyle {
    enum Appearance {
        case plain, selected, summary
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
            case .selected: highlighted ? palette.selectionHover : palette.selectionFill
            case .summary: highlighted ? palette.summaryHover : palette.summaryFill
            }
            label
                .background(fill, in: shape)
                .overlay {
                    if appearance == .selected {
                        shape.strokeBorder(palette.selectionMark, lineWidth: 1.25)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(shape)
                .scaleEffect(pressed && !reduceMotion ? 0.98 : 1)
                .onHover { hovered = $0 }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: pressed)
        }
    }
}

/// One day on the month plate: a number, one annotation and centered event dots.
/// The corner badge keeps makeup days distinct without depending on color.
struct DayCell: View, Equatable {
    private static let dotSize: CGFloat = 3.5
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

    /// A shifted workday (班) stays in the regular ink even on a weekend.
    private var numberColor: Color {
        if isSelected {
            return palette.selectionInk
        }
        if !data.day.isInDisplayedMonth {
            return palette.adjacent
        }
        if data.isDayOff {
            return data.holiday == nil ? palette.weekend : palette.rest
        }
        return palette.primary
    }

    private var numberFont: Font {
        if isSelected || data.day.isToday {
            return CalendarTypography.activeDay
        }
        return data.day.isInDisplayedMonth ? CalendarTypography.day : CalendarTypography.adjacentDay
    }

    private var annotationColor: Color {
        switch data.annotation {
        case .festival: palette.ink(for: .rest, selected: isSelected)
        case .solarTerm: isSelected ? palette.selectionSecondary : palette.primary
        case .lunar, nil: isSelected ? palette.selectionSecondary : palette.secondary
        }
    }

    private var eventMark: Color {
        if isSelected {
            return palette.selectionMark
        }
        return data.day.isInDisplayedMonth ? palette.accentMark : palette.adjacent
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
                Text("\(data.day.day)")
                    .font(numberFont)
                    .foregroundStyle(numberColor)
                    .frame(height: 18)
                Text(data.annotation?.text ?? "")
                    .font(CalendarTypography.annotation)
                    .foregroundStyle(annotationColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                    .frame(height: 12)
                dots
            }
            .padding(.horizontal, 2)
            .frame(maxWidth: .infinity)
            .frame(height: CalendarMetrics.dayHeight)
            .overlay(alignment: .topTrailing) { badge }
        }
        .buttonStyle(CalendarControlStyle(palette: palette, appearance: isSelected ? .selected : .plain))
        .overlay {
            if data.day.isToday, !isSelected {
                RoundedRectangle(cornerRadius: CalendarMetrics.tileRadius)
                    .strokeBorder(palette.accentMark, lineWidth: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// Up to three dots on the tile's centerline; more appointments read as three.
    private var dots: some View {
        HStack(spacing: 2) {
            ForEach(0 ..< min(eventCount, Self.maximumDots), id: \.self) { _ in
                Circle()
                    .fill(eventMark)
                    .frame(width: Self.dotSize, height: Self.dotSize)
            }
        }
        .frame(height: Self.dotSize)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var badge: some View {
        if let holiday = data.holiday {
            let ink = data.day.isInDisplayedMonth || isSelected ? palette.ink(for: holiday.kind, selected: isSelected) : palette.adjacent
            Text(holiday.kind.badge)
                .font(CalendarTypography.marker)
                .foregroundStyle(ink)
                .padding(.top, 3)
                .padding(.trailing, 3)
                .accessibilityHidden(true)
        }
    }
}
