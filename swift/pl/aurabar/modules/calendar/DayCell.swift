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
    var annotation: Annotation?
    var holiday: Holidays.Entry?

    var id: Date {
        day.date
    }

    static func month(_ grid: [CalendarDay], showLunar: Bool) -> [Self] {
        var previousHoliday: Holidays.Entry?
        return grid.map { day in
            let holiday = Holidays.entry(for: day.date)
            guard day.isInDisplayedMonth else { return Self(day: day, holiday: holiday) }
            defer { previousHoliday = holiday }
            let annotation: Annotation? = if let holiday, holiday.isStatutoryFestival, holiday != previousHoliday {
                .festival(holiday.name)
            } else if showLunar {
                if let term = SolarTerms.term(for: day.date) {
                    .solarTerm(term)
                } else {
                    .lunar(Lunar.dayText(for: day.date))
                }
            } else {
                nil
            }
            return Self(day: day, annotation: annotation, holiday: holiday)
        }
    }
}

/// Keep small text and the selected date legible with any theme accent.
struct CalendarPalette: Equatable {
    let primary: Color
    let secondary: Color
    let annotation: Color
    let accent: Color
    let rest: Color
    let work: Color
    let monthSelection: Color
    let selectedFill: Color
    let selectedInk: Color

    init(theme: Theme) {
        let environment = EnvironmentValues()
        let surface = theme.background.resolve(in: environment)
        let customAccent = theme.accent.resolve(in: environment)
        let tint = PaletteContrast.blend(surface, toward: customAccent, by: 0.06)
        let contrast = PaletteContrast(against: theme.inkSurfaces + [Color(tint)])
        let black = Color.black.resolve(in: environment)
        let white = Color.white.resolve(in: environment)

        primary = contrast.text(theme.textPrimary)
        let annotationInk = contrast.text(theme.textSecondary)
        annotation = annotationInk
        secondary = Color(PaletteContrast.blend(annotationInk.resolve(in: environment), toward: primary.resolve(in: environment), by: 0.18))
        accent = contrast.text(theme.accent)
        rest = contrast.text(theme.rest)
        work = contrast.text(theme.warning)
        monthSelection = Color(tint)

        selectedFill = contrast.mark(theme.accent)
        let fillContrast = PaletteContrast(against: [selectedFill])
        if fillContrast.contrast(surface) >= 4.5 {
            selectedInk = theme.background
        } else {
            selectedInk = fillContrast.contrast(black) > fillContrast.contrast(white) ? .black : .white
        }
    }
}

/// A day number, one secondary annotation, and a separate slot for the event dot.
struct DayCell: View, Equatable {
    static let height: CGFloat = 42

    let data: DayCellData
    let isSelected: Bool
    let hasEvent: Bool
    let palette: CalendarPalette
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    static func == (lhs: DayCell, rhs: DayCell) -> Bool {
        lhs.data == rhs.data && lhs.isSelected == rhs.isSelected && lhs.hasEvent == rhs.hasEvent && lhs.palette == rhs.palette
    }

    private var numberColor: Color {
        if isSelected {
            return palette.selectedInk
        }
        if data.day.isToday {
            return palette.accent
        }
        if !data.day.isInDisplayedMonth {
            return data.holiday == nil ? palette.annotation : palette.secondary
        }
        if let holiday = data.holiday {
            return holiday.kind == .rest ? palette.rest : palette.primary
        }
        return data.day.isWeekend ? palette.secondary : palette.primary
    }

    private var annotationColor: Color {
        switch data.annotation {
        case .festival: palette.rest
        case .solarTerm: palette.accent
        default: palette.annotation
        }
    }

    private var accessibilityText: String {
        let date = data.day.date
        let fields = CalendarModel.calendar.dateComponents([.year, .month, .day], from: date)
        var parts = ["\(fields.year ?? 0)年\(fields.month ?? 0)月\(data.day.day)日", CalendarModel.weekdayName(date)]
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
        if hasEvent {
            parts.append("有日程")
        }
        return parts.joined(separator: "，")
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Text("\(data.day.day)")
                    .font(PanelTypography.number(15, weight: data.day.isToday || isSelected ? .semibold : .medium))
                    .foregroundStyle(numberColor)
                    .frame(width: 24, height: 24)
                    .background {
                        if isSelected {
                            Circle().fill(palette.selectedFill)
                        } else if data.day.isToday {
                            Circle().strokeBorder(palette.selectedFill, lineWidth: 1)
                        }
                    }
                Text(data.annotation?.text ?? "")
                    .font(.system(size: 10))
                    .foregroundStyle(annotationColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(height: 12)
                Circle()
                    .fill(palette.selectedFill)
                    .frame(width: 3, height: 3)
                    .opacity(hasEvent ? 1 : 0)
            }
            .frame(maxWidth: .infinity)
            .frame(height: Self.height)
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(palette.accent.opacity(hovering && !isSelected ? 0.55 : 0), lineWidth: 1)
                    .padding(1)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .topTrailing) {
                if let holiday = data.holiday {
                    Text(holiday.kind.badge)
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(holiday.kind == .rest ? palette.rest : palette.work)
                        .padding(.top, 1)
                        .padding(.trailing, 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
