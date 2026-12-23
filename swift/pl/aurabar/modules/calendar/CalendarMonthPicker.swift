import SwiftUI

/// The year index replaces the six-week grid inside the same recessed well without height jumps.
struct CalendarMonthPicker: View {
    let year: Int
    let displayed: YearMonth
    let current: YearMonth
    let palette: CalendarPalette
    let onSelect: (YearMonth) -> Void

    private static let columns = Array(repeating: GridItem(.flexible(), spacing: CalendarMetrics.gap), count: 3)

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: CalendarMetrics.cardRadius)
        return LazyVGrid(columns: Self.columns, spacing: CalendarMetrics.gap) {
            ForEach(1 ... 12, id: \.self) { month in
                monthButton(YearMonth(year: year, month: month))
            }
        }
        .frame(height: CalendarMetrics.monthGridInnerHeight)
        .padding(.horizontal, CalendarMetrics.gridHorizontalInset)
        .padding(.vertical, CalendarMetrics.gridVerticalInset)
        .background {
            shape.fill(palette.summaryFill)
                .overlay {
                    shape.strokeBorder(palette.cardStroke, lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("选择月份")
    }

    private func monthButton(_ target: YearMonth) -> some View {
        let selected = target == displayed
        let isCurrent = target == current
        let inks = selected ? palette.selection : palette.summary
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
        .buttonStyle(CalendarControlStyle(palette: palette, appearance: selected ? .selected : .gridPlain))
        .accessibilityLabel(isCurrent ? "\(target.title)，本月" : target.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
