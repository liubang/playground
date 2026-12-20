import SwiftUI

/// The month grid: a weekday header plus one tile per visible day. Focus,
/// keyboard navigation and month paging stay with the popover that owns it.
struct CalendarMonthGrid: View {
    let cells: [DayCellData]
    let weekStart: WeekStart
    let selection: Date
    let calendar: Calendar
    /// Appointments per day; the tile only shows how many dots to draw.
    let events: [Date: [CalendarEvent]]
    let palette: CalendarPalette
    let onSelect: (Date) -> Void

    private static let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 7)

    var body: some View {
        VStack(spacing: 4) {
            header
            LazyVGrid(columns: Self.columns, spacing: 0) {
                ForEach(cells) { data in
                    DayCell(
                        data: data,
                        isSelected: selection == data.id,
                        eventCount: events[data.id]?.count ?? 0,
                        calendar: calendar,
                        palette: palette,
                    ) {
                        onSelect(data.id)
                    }
                    .equatable()
                    .id(data.id)
                }
            }
        }
        .padding(CalendarMetrics.plateInset)
        .background(palette.plate, in: RoundedRectangle(cornerRadius: CalendarMetrics.plateRadius))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("月历")
        .accessibilityHint("使用方向键切换日期，Page Up 或 Page Down 切换月份")
    }

    private var header: some View {
        LazyVGrid(columns: Self.columns, spacing: 0) {
            let symbols = CalendarModel.weekdaySymbols(weekStart: weekStart)
            ForEach(symbols.indices, id: \.self) { index in
                Text(symbols[index])
                    .font(CalendarTypography.metadata)
                    .foregroundStyle(isWeekendColumn(index) ? palette.weekend : palette.secondary)
                    .frame(maxWidth: .infinity, minHeight: 18)
            }
        }
        .accessibilityHidden(true)
    }

    private func isWeekendColumn(_ index: Int) -> Bool {
        let weekday = (weekStart.rawValue - 1 + index) % 7 + 1
        return weekday == 1 || weekday == 7
    }
}
