import SwiftUI

/// The year index replaces the six-week grid without making the popover jump.
struct CalendarMonthPicker: View {
    let year: Int
    let displayed: YearMonth
    let current: YearMonth
    let palette: CalendarPalette
    let onSelect: (YearMonth) -> Void

    private static let columns = Array(repeating: GridItem(.flexible(), spacing: CalendarMetrics.gap), count: 3)

    var body: some View {
        LazyVGrid(columns: Self.columns, spacing: CalendarMetrics.gap) {
            ForEach(1 ... 12, id: \.self) { month in
                monthButton(YearMonth(year: year, month: month))
            }
        }
        .frame(height: CalendarMetrics.monthGridHeight)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("选择月份")
    }

    private func monthButton(_ target: YearMonth) -> some View {
        let selected = target == displayed
        let isCurrent = target == current
        let inks = selected ? palette.selection : palette.panel
        return Button {
            onSelect(target)
        } label: {
            VStack(spacing: 2) {
                Text("\(target.month)月")
                    .font(CalendarTypography.dateTitle)
                    .foregroundStyle(inks.primary)
                Text(isCurrent ? "本月" : "")
                    .font(CalendarTypography.annotation)
                    .foregroundStyle(inks.accent)
                    .frame(height: CalendarMetrics.annotationHeight)
            }
            .frame(maxWidth: .infinity)
            .frame(height: CalendarMetrics.monthHeight)
        }
        .buttonStyle(CalendarControlStyle(palette: palette, appearance: selected ? .selected : .plain))
        .accessibilityLabel(isCurrent ? "\(target.title)，本月" : target.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
