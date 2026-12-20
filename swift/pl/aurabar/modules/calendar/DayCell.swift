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

/// Keep small text and the selected date legible with any theme accent.
struct CalendarPalette: Equatable {
    let primary: Color
    let secondary: Color
    let annotation: Color
    let adjacent: Color
    let accent: Color
    let rest: Color
    let work: Color
    let selectionSurface: Color
    let hoverSurface: Color
    let accentMark: Color
    let selectedInk: Color

    init(theme: Theme) {
        let environment = EnvironmentValues()
        let surface = theme.background.resolve(in: environment)
        let customAccent = theme.accent.resolve(in: environment)
        let tint = PaletteContrast.blend(surface, toward: customAccent, by: 0.06)
        let hover = PaletteContrast.blend(
            surface,
            toward: theme.textSecondary.resolve(in: environment),
            by: theme.isDark ? 0.11 : 0.08,
        )
        let contrast = PaletteContrast(against: theme.inkSurfaces + [Color(tint), Color(hover)])

        primary = contrast.text(theme.textPrimary)
        let annotationInk = contrast.text(theme.textSecondary)
        annotation = annotationInk
        adjacent = contrast.text(PaletteContrast.blend(theme.textSecondary, toward: theme.background, by: 0.24))
        secondary = Color(PaletteContrast.blend(annotationInk.resolve(in: environment), toward: primary.resolve(in: environment), by: 0.18))
        accent = contrast.text(theme.accent)
        rest = contrast.text(theme.rest)
        work = contrast.text(theme.warning)
        selectionSurface = Color(tint)
        hoverSurface = Color(hover)
        let mark = contrast.mark(theme.accent)
        accentMark = mark
        selectedInk = PaletteContrast(against: [mark]).text(theme.background)
    }

    func ink(for kind: Holidays.Kind) -> Color {
        kind == .rest ? rest : work
    }
}

/// One day of the month grid: the number on its selection chip, one
/// annotation line, and a row of appointment dots. The 休/班 badge sits in
/// the tile's top-trailing corner, clear of the number and its chip.
struct DayCell: View, Equatable {
    private static let height: CGFloat = 46
    private static let chip = RoundedRectangle(cornerRadius: 7)
    private static let tile = RoundedRectangle(cornerRadius: 9)
    private static let dotSize: CGFloat = 3.5
    private static let maximumDots = 3

    let data: DayCellData
    let isSelected: Bool
    let eventCount: Int
    let calendar: Calendar
    let palette: CalendarPalette
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    static func == (lhs: DayCell, rhs: DayCell) -> Bool {
        lhs.data == rhs.data && lhs.isSelected == rhs.isSelected
            && lhs.eventCount == rhs.eventCount && lhs.calendar == rhs.calendar && lhs.palette == rhs.palette
    }

    /// Red says "not a working day": statutory rest days and plain weekends.
    /// A shifted workday (班) stays in the regular ink and carries its badge.
    private var numberColor: Color {
        if isSelected {
            return palette.selectedInk
        }
        if !data.day.isInDisplayedMonth {
            return palette.adjacent
        }
        if data.day.isToday {
            return palette.accent
        }
        if data.isDayOff {
            return palette.rest
        }
        return palette.primary
    }

    private var numberFont: Font {
        if isSelected || data.day.isToday {
            return PanelTypography.number(16, weight: .bold)
        }
        if !data.day.isInDisplayedMonth {
            return PanelTypography.number(13, weight: .regular)
        }
        return PanelTypography.number(15, weight: .medium)
    }

    private var annotationColor: Color {
        switch data.annotation {
        case .festival: palette.rest
        case .solarTerm: palette.accent
        case .lunar, nil: palette.annotation
        }
    }

    private var tileColor: Color {
        if isSelected {
            return palette.selectionSurface
        }
        return hovering ? palette.hoverSurface : .clear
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
                    .frame(width: 23, height: 22)
                    .background(isSelected ? palette.accentMark : .clear, in: Self.chip)
                    .overlay {
                        if data.day.isToday, !isSelected {
                            Self.chip.strokeBorder(palette.accentMark, lineWidth: 1)
                        }
                    }
                Text(data.annotation?.text ?? "")
                    .font(.system(size: 10))
                    .foregroundStyle(annotationColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(height: 12)
                dots
            }
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity)
            .frame(height: Self.height)
            .background(tileColor, in: Self.tile)
            .overlay(alignment: .topTrailing) {
                badge
            }
            .contentShape(Self.tile)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isSelected)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// Up to three dots on the tile's centerline; more appointments read as three.
    private var dots: some View {
        HStack(spacing: 2) {
            ForEach(0 ..< min(eventCount, Self.maximumDots), id: \.self) { _ in
                Circle()
                    .fill(data.day.isInDisplayedMonth ? palette.accentMark : palette.adjacent)
                    .frame(width: Self.dotSize, height: Self.dotSize)
            }
        }
        .frame(height: Self.dotSize)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var badge: some View {
        if let holiday = data.holiday {
            Text(holiday.kind.badge)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(data.day.isInDisplayedMonth ? palette.ink(for: holiday.kind) : palette.adjacent)
                .padding(.top, 3)
                .padding(.trailing, 3)
                .accessibilityHidden(true)
        }
    }
}
