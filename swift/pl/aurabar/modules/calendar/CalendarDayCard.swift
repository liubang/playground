import SwiftUI

/// A date register followed by its agenda, on the same canvas as the month plate.
struct CalendarDayCard: View {
    let date: Date
    let today: Date
    let calendar: Calendar
    let showLunar: Bool
    let holiday: Holidays.Entry?
    /// nil until EventKit has returned data for the selected day.
    let events: [CalendarEvent]?
    let status: EventStore.Status
    let isRequestingAccess: Bool
    /// Drives the live "进行中 / 下一项" status; off while the popover is closed.
    let isPopoverOpen: Bool
    let palette: CalendarPalette
    @Binding var showsAllEvents: Bool
    let onRequestAccess: () -> Void
    let onOpenSettings: () -> Void

    private var isToday: Bool {
        date == today
    }

    private var context: String {
        let lunar = showLunar ? "农历 \(Lunar.longText(for: date, calendar: calendar))" : nil
        let occasion = holiday.map { "\($0.kind == .rest ? "休假" : "补班")：\($0.name)" }
        return [lunar, occasion].compactMap(\.self).joined(separator: " · ")
    }

    private var eventStatus: String? {
        guard status == .fullAccess, let events else { return nil }
        return events.isEmpty ? "无日程" : "\(events.count) 项日程"
    }

    private var showsAgenda: Bool {
        switch status {
        case .notDetermined, .denied: true
        case .fullAccess: events?.isEmpty != true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CalendarMetrics.gap) {
            dateRegister
            if showsAgenda {
                PanelRule()
                agenda
            }
        }
        .padding(.horizontal, CalendarMetrics.plateInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(palette.primary)
        .accessibilityElement(children: .contain)
    }

    private var dateRegister: some View {
        let month = YearMonth.containing(date, calendar: calendar)
        let weekday = CalendarModel.weekdayName(date, calendar: calendar)
        let period = month.year == calendar.component(.year, from: today) ? "\(month.month)月" : month.title
        let context = context
        let dateLabel = CalendarModel.dateLabel(date, includeYear: true, calendar: calendar)
        let description = [dateLabel, weekday, isToday ? "今天" : nil, context.isEmpty ? nil : context, eventStatus]
        return HStack(spacing: CalendarMetrics.gap) {
            Text("\(calendar.component(.day, from: date))")
                .font(CalendarTypography.index)
                .frame(minWidth: 35, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: "\(period) · \(weekday)")
                        .font(CalendarTypography.row)
                    if isToday {
                        Text("今天")
                            .font(CalendarTypography.action)
                            .foregroundStyle(palette.accent)
                            .fixedSize()
                    }
                }
                if !context.isEmpty {
                    Text(context)
                        .font(CalendarTypography.metadata)
                        .foregroundStyle(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if let eventStatus {
                Text(eventStatus)
                    .font(CalendarTypography.metadata)
                    .foregroundStyle(palette.secondary)
                    .fixedSize()
            }
        }
        .frame(minHeight: CalendarMetrics.dayHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(description.compactMap(\.self).joined(separator: "，"))
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private var agenda: some View {
        switch status {
        case .notDetermined:
            let requesting = isRequestingAccess
            message(requesting ? "等待系统授权…" : "允许读取后可在此查看日程", symbol: "lock") {
                if !requesting {
                    Button("允许访问", action: onRequestAccess)
                }
            }
        case .denied:
            message("未开启日历访问权限", symbol: "lock") {
                Button("去设置", action: onOpenSettings)
            }
        case .fullAccess:
            if let events {
                if isToday, isPopoverOpen, events.contains(where: { !$0.isAllDay }) {
                    TimelineView(.everyMinute) { _ in
                        // Read wall time on open as well as on each scheduled refresh.
                        rows(CalendarAgenda.rows(for: events, on: date, relativeTo: .now, calendar: calendar))
                    }
                } else {
                    rows(CalendarAgenda.rows(for: events, on: date, calendar: calendar))
                }
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("正在读取日程…").font(CalendarTypography.metadata).foregroundStyle(palette.secondary)
                }
                .frame(minHeight: CalendarMetrics.controlHeight)
            }
        }
    }

    private func message(_ text: String, symbol: String, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: CalendarMetrics.gap) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(text)
            Spacer(minLength: 0)
            action()
                .font(CalendarTypography.action)
                .buttonStyle(.hoverablePlain)
                .foregroundStyle(palette.accent)
        }
        .font(CalendarTypography.metadata)
        .foregroundStyle(palette.secondary)
        .frame(minHeight: CalendarMetrics.controlHeight)
    }

    private func rows(_ rows: [CalendarAgenda.Row]) -> some View {
        let preview = CalendarAgenda.preview(rows)
        let hidden = rows.dropFirst(preview.count)
        let onlyEnded = hidden.allSatisfy(\.hasEnded)
        return LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(preview) { row in
                CalendarEventRow(row: row, day: date, calendar: calendar, palette: palette)
            }
            if !hidden.isEmpty {
                PanelDisclosureButton(
                    title: onlyEnded ? "查看 \(hidden.count) 项已结束日程" : "再看 \(hidden.count) 项日程",
                    expandedTitle: onlyEnded ? "收起已结束日程" : "收起其他日程",
                    isExpanded: $showsAllEvents,
                    compact: false,
                )
                .padding(.top, preview.isEmpty ? 0 : 4)
                if showsAllEvents {
                    ForEach(hidden) { row in
                        CalendarEventRow(row: row, day: date, calendar: calendar, palette: palette)
                    }
                }
            }
        }
    }
}

private struct CalendarEventRow: View {
    let row: CalendarAgenda.Row
    let day: Date
    let calendar: Calendar
    let palette: CalendarPalette

    @Environment(\.theme) private var theme

    private var status: String? {
        switch row.state {
        case .inProgress: "进行中"
        case .next: "下一项"
        case .ended: "已结束"
        case .scheduled: nil
        }
    }

    private var title: String {
        row.event.title.isEmpty ? "未命名日程" : row.event.title
    }

    private var timeLabel: String {
        switch row.event.timing(on: day, calendar: calendar) {
        case .allDay: "全天"
        case let .range(start, end): start == end ? time(start) : "\(time(start))–\(endTime(end))"
        case let .starts(start): "\(time(start)) 起"
        case let .ends(end): "至 \(endTime(end))"
        case .continues: "跨日进行"
        }
    }

    private func endTime(_ date: Date) -> String {
        date == calendar.dateInterval(of: .day, for: day)?.end ? "24:00" : time(date)
    }

    private func time(_ date: Date) -> String {
        let fields = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", fields.hour ?? 0, fields.minute ?? 0)
    }

    var body: some View {
        let source = row.event.calendarTitle.flatMap { $0.isEmpty ? nil : $0 }
        let ink = row.event.color.map { theme.markInk(Color(cgColor: $0)) } ?? palette.accentMark
        let timing = timeLabel
        let detail = [timing, source, status].compactMap(\.self)
        return HStack(alignment: .firstTextBaseline, spacing: CalendarMetrics.gap) {
            Text(timing)
                .font(CalendarTypography.metadata)
                .foregroundStyle(palette.secondary)
                .fixedSize()
                .padding(.leading, 11)
                .overlay(alignment: .leading) {
                    Circle()
                        .fill(row.hasEnded ? palette.adjacent : ink)
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                }
                .frame(width: 91, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(CalendarTypography.row)
                    .foregroundStyle(row.hasEnded ? palette.secondary : palette.primary)
                    .lineLimit(1)
                if let source {
                    Text(source)
                        .font(CalendarTypography.metadata)
                        .foregroundStyle(palette.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let status {
                Text(status)
                    .font(CalendarTypography.action)
                    .foregroundStyle(row.hasEnded ? palette.secondary : palette.accent)
                    .fixedSize()
            }
        }
        .frame(minHeight: 32)
        .help(([title] + detail).joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([title] + detail).joined(separator: "，"))
    }
}
