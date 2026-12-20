import SwiftUI

/// A year index arranged in four quarters, without twelve separate cards.
struct CalendarMonthPicker: View {
    let year: Int
    let displayed: YearMonth
    let current: YearMonth
    let palette: CalendarPalette
    let onSelect: (YearMonth) -> Void

    var body: some View {
        VStack(spacing: 2) {
            ForEach(0 ..< 4, id: \.self) { quarter in
                HStack(spacing: 4) {
                    Text("Q\(quarter + 1)")
                        .font(CalendarTypography.metadata)
                        .foregroundStyle(palette.secondary)
                        .frame(width: 29)
                        .accessibilityHidden(true)
                    ForEach(1 ... 3, id: \.self) { offset in
                        monthButton(YearMonth(year: year, month: quarter * 3 + offset))
                    }
                }
            }
        }
        .padding(CalendarMetrics.plateInset)
        .background(palette.plate, in: RoundedRectangle(cornerRadius: CalendarMetrics.plateRadius))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("选择月份")
    }

    private func monthButton(_ target: YearMonth) -> some View {
        let selected = target == displayed
        let isCurrent = target == current
        let secondary = selected ? palette.selectionSecondary : palette.secondary
        return Button {
            onSelect(target)
        } label: {
            VStack(spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(target.month.formatted(.number.precision(.integerLength(2))))
                        .font(CalendarTypography.month)
                    Text("月")
                        .font(CalendarTypography.metadata)
                        .foregroundStyle(secondary)
                }
                Text(isCurrent ? "本月" : "")
                    .font(CalendarTypography.annotation)
                    .foregroundStyle(selected ? palette.selectionInk : palette.accent)
                    .frame(height: 12)
            }
            .foregroundStyle(selected ? palette.selectionInk : palette.primary)
            .frame(maxWidth: .infinity, minHeight: CalendarMetrics.monthHeight)
        }
        .buttonStyle(CalendarControlStyle(palette: palette, appearance: selected ? .selected : .plain))
        .accessibilityLabel(isCurrent ? "\(target.title)，本月" : target.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
