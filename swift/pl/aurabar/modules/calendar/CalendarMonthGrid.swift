import SwiftUI

/// Fixed six-week month grid inside a recessed Everforest `bg_dim` card well.
struct CalendarMonthGrid: View {
    let cells: [DayCellData]
    let weekStart: WeekStart
    let selection: Date
    let calendar: Calendar
    /// Appointments per day; up to three quiet monochrome dots render per tile.
    let events: [Date: [CalendarEvent]]
    let palette: CalendarPalette
    let onSelect: (Date) -> Void

    @State private var hoveredDate: Date?

    private static let columns = Array(
        repeating: GridItem(.flexible(), spacing: CalendarMetrics.columnGap),
        count: CalendarModel.daysPerWeek,
    )

    var body: some View {
        let bySlot = Dictionary(uniqueKeysWithValues: cells.map { ($0.day.slot, $0) })
        let shape = RoundedRectangle(cornerRadius: CalendarMetrics.cardRadius)
        return VStack(spacing: CalendarMetrics.weekdayGap) {
            header
            CalendarRule(color: palette.cardStroke, fadedEdges: true)
                .frame(height: 1)
            LazyVGrid(columns: Self.columns, spacing: CalendarMetrics.rowGap) {
                ForEach(0 ..< CalendarModel.daysPerGrid, id: \.self) { slot in
                    if let data = bySlot[slot] {
                        let dayEvents = events[data.id] ?? []
                        DayCell(
                            data: data,
                            isSelected: selection == data.id,
                            isHovered: hoveredDate == data.id,
                            eventCount: dayEvents.count,
                            calendar: calendar,
                            palette: palette,
                        ) {
                            onSelect(data.id)
                        }
                        .equatable()
                        .id(data.id)
                        .onHover { isInside in
                            if isInside {
                                hoveredDate = data.id
                            } else if hoveredDate == data.id {
                                hoveredDate = nil
                            }
                        }
                    } else {
                        Color.clear
                            .frame(height: CalendarMetrics.dayHeight)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
            .onHover { isInside in
                if !isInside {
                    hoveredDate = nil
                }
            }
            .onChange(of: cells) { _, _ in
                hoveredDate = nil
            }
        }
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
        .accessibilityLabel("月历")
        .accessibilityHint("使用方向键切换日期，Page Up 或 Page Down 切换月份")
    }

    private var header: some View {
        LazyVGrid(columns: Self.columns, spacing: CalendarMetrics.columnGap) {
            let symbols = CalendarModel.weekdaySymbols(weekStart: weekStart)
            ForEach(symbols.indices, id: \.self) { index in
                Text(symbols[index])
                    .font(CalendarTypography.weekday)
                    .foregroundStyle(palette.summary.secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: CalendarMetrics.weekdayHeight)
            }
        }
        .accessibilityHidden(true)
    }
}
