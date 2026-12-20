import SwiftUI

/// Twelve months of one year as a grid, for jumping away from today
/// without paging month by month.
struct CalendarMonthPicker: View {
    let year: Int
    let displayed: YearMonth
    let current: YearMonth
    let palette: CalendarPalette
    let onSelect: (YearMonth) -> Void

    @Environment(\.theme) private var theme

    private static let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

    var body: some View {
        LazyVGrid(columns: Self.columns, spacing: 8) {
            ForEach(1 ... 12, id: \.self) { month in
                let target = YearMonth(year: year, month: month)
                let selected = target == displayed
                Button {
                    onSelect(target)
                } label: {
                    VStack(spacing: 3) {
                        Text("\(month)月")
                            .font(PanelTypography.number(16))
                        if target == current {
                            Text("本月")
                                .font(.caption2)
                                .foregroundStyle(palette.accent)
                        }
                    }
                    .foregroundStyle(selected ? palette.accent : palette.primary)
                    .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.hoverablePlain)
                .background(selected ? palette.selectionSurface : .clear, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(selected ? palette.accentMark : theme.rule, lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .accessibilityLabel(target == current ? "\(target.title)，本月" : target.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.bottom, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("选择月份")
    }
}
