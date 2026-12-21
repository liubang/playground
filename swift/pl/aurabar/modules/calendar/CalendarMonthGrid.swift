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

    private static let columns = Array(
        repeating: GridItem(.flexible(), spacing: 0),
        count: CalendarModel.daysPerWeek,
    )

    var body: some View {
        let bySlot = Dictionary(uniqueKeysWithValues: cells.map { ($0.day.slot, $0) })
        return VStack(spacing: CalendarMetrics.weekdayGap) {
            header
            LazyVGrid(columns: Self.columns, spacing: 0) {
                ForEach(0 ..< CalendarModel.daysPerGrid, id: \.self) { slot in
                    if let data = bySlot[slot] {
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
                    } else {
                        Color.clear
                            .frame(height: CalendarMetrics.dayHeight)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("月历")
        .accessibilityHint("使用方向键切换日期，Page Up 或 Page Down 切换月份")
    }

    private var header: some View {
        LazyVGrid(columns: Self.columns, spacing: 0) {
            let symbols = CalendarModel.weekdaySymbols(weekStart: weekStart)
            ForEach(symbols.indices, id: \.self) { index in
                let weekday = (weekStart.rawValue - 1 + index) % CalendarModel.daysPerWeek + 1
                let weekend = weekday == 1 || weekday == 7
                Text(symbols[index])
                    .font(weekend ? CalendarTypography.weekendHeader : CalendarTypography.weekday)
                    .foregroundStyle(weekend ? palette.panel.primary : palette.panel.secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: CalendarMetrics.weekdayHeight)
            }
        }
        .accessibilityHidden(true)
    }
}
