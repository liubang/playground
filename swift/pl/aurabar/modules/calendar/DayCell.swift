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
        let tint = Self.blend(surface, toward: customAccent, by: 0.06)
        let backgrounds = [surface, tint, theme.cardBackground.resolve(in: environment)].map(Self.luminance)
        let black = Color.black.resolve(in: environment)
        let white = Color.white.resolve(in: environment)
        let anchor = Self.contrast(black, against: backgrounds) > Self.contrast(white, against: backgrounds) ? black : white

        func ink(_ color: Color) -> Color {
            let resolved = color.resolve(in: environment)
            guard Self.contrast(resolved, against: backgrounds) < 4.5 else { return color }
            var low: Float = 0
            var high: Float = 1
            for _ in 0 ..< 8 {
                let middle = (low + high) / 2
                let candidate = Self.blend(resolved, toward: anchor, by: middle)
                if Self.contrast(candidate, against: backgrounds) >= 4.5 {
                    high = middle
                } else {
                    low = middle
                }
            }
            return Color(Self.blend(resolved, toward: anchor, by: high))
        }

        primary = ink(theme.textPrimary)
        let annotationInk = ink(theme.textSecondary)
        annotation = annotationInk
        secondary = Color(Self.blend(annotationInk.resolve(in: environment), toward: primary.resolve(in: environment), by: 0.18))
        let accentInk = ink(theme.accent)
        accent = accentInk
        rest = ink(theme.rest)
        work = ink(theme.warning)
        monthSelection = Color(tint)

        let fill = Self.contrast(customAccent, against: [Self.luminance(surface)]) >= 3
            ? customAccent : accentInk.resolve(in: environment)
        let fillLuminance = [Self.luminance(fill)]
        selectedFill = Color(fill)
        if Self.contrast(surface, against: fillLuminance) >= 4.5 {
            selectedInk = theme.background
        } else {
            selectedInk = Self.contrast(black, against: fillLuminance) > Self.contrast(white, against: fillLuminance) ? .black : .white
        }
    }

    private static func blend(_ color: Color.Resolved, toward target: Color.Resolved, by fraction: Float) -> Color.Resolved {
        var result = color
        result.linearRed += (target.linearRed - color.linearRed) * fraction
        result.linearGreen += (target.linearGreen - color.linearGreen) * fraction
        result.linearBlue += (target.linearBlue - color.linearBlue) * fraction
        return result
    }

    private static func luminance(_ color: Color.Resolved) -> Float {
        0.2126 * color.linearRed + 0.7152 * color.linearGreen + 0.0722 * color.linearBlue
    }

    private static func contrast(_ color: Color.Resolved, against backgrounds: [Float]) -> Float {
        let foreground = luminance(color)
        return backgrounds.map { (max(foreground, $0) + 0.05) / (min(foreground, $0) + 0.05) }.min() ?? 1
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
            return data.holiday == nil ? palette.secondary.opacity(0.7) : palette.secondary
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
                    .font(.system(size: 14, weight: data.day.isToday || isSelected ? .semibold : .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(numberColor)
                    .frame(width: 24, height: 24)
                    .background {
                        if isSelected {
                            Circle().fill(palette.selectedFill)
                        } else if data.day.isToday {
                            Circle().strokeBorder(palette.accent, lineWidth: 1)
                        }
                    }
                Text(data.annotation?.text ?? "")
                    .font(.system(size: 9))
                    .foregroundStyle(annotationColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(height: 11)
                Circle()
                    .fill(palette.accent)
                    .frame(width: 3, height: 3)
                    .opacity(hasEvent ? 1 : 0)
            }
            .frame(maxWidth: .infinity)
            .frame(height: Self.height)
            .background {
                RoundedRectangle(cornerRadius: 7)
                    .fill(palette.primary.opacity(hovering && !isSelected ? 0.08 : 0))
                    .padding(1)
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
