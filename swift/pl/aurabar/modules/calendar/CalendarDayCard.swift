import SwiftUI

/// Compact selected-day details, with one card surface when there's an agenda to scan.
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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct AgendaScrollID: Hashable {
        let date: Date
        let isExpanded: Bool
    }

    private var isToday: Bool {
        date == today
    }

    private var eventStatus: String? {
        guard status == .fullAccess, let events else { return nil }
        return events.isEmpty ? "无日程" : "\(events.count) 项日程"
    }

    private var hasEvents: Bool {
        status == .fullAccess && events?.isEmpty == false
    }

    private var showsAgenda: Bool {
        status != .fullAccess || events?.isEmpty != true
    }

    private var inks: CalendarPalette.Inks {
        hasEvents ? palette.summary : palette.panel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CalendarMetrics.gap) {
            dateRegister
                .fixedSize(horizontal: false, vertical: true)
            if hasEvents {
                CalendarRule(color: palette.rule)
            }
            if showsAgenda {
                agenda
            }
        }
        .padding(.horizontal, CalendarMetrics.cardInset)
        .padding(.vertical, hasEvents ? CalendarMetrics.cardInset : CalendarMetrics.dateStripInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(inks.primary)
        .background {
            if hasEvents {
                let shape = RoundedRectangle(cornerRadius: CalendarMetrics.cardRadius)
                shape.fill(palette.summaryFill)
                    .overlay { shape.strokeBorder(palette.rule, lineWidth: 1) }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var dateRegister: some View {
        let weekday = CalendarModel.weekdayName(date, calendar: calendar)
        let otherYear = !calendar.isDate(date, equalTo: today, toGranularity: .year)
        let title = CalendarModel.dateLabel(date, includeYear: otherYear, calendar: calendar)
        let fullDate = CalendarModel.dateLabel(date, includeYear: true, calendar: calendar)
        var notes: [(text: String, ink: Color)] = []
        if isToday {
            notes.append(("今天", inks.accent))
        }
        if showLunar {
            notes.append(("农历 \(Lunar.longText(for: date, calendar: calendar))", inks.secondary))
        }
        if let holiday {
            let kind = holiday.kind == .rest ? "休假" : "补班"
            notes.append(("\(kind)：\(holiday.name)", inks.holiday(holiday.kind)))
        }
        let description = [fullDate, weekday] + notes.map(\.text) + (eventStatus.map { [$0] } ?? [])
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "calendar")
                .foregroundStyle(inks.accent)
                .frame(width: 14)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: title)
                        .font(CalendarTypography.dateTitle)
                        .fixedSize()
                    Text(weekday)
                        .foregroundStyle(inks.secondary)
                    Spacer(minLength: 0)
                    if let eventStatus {
                        Text(eventStatus)
                            .foregroundStyle(inks.secondary)
                            .fixedSize()
                    }
                }
                if !notes.isEmpty {
                    Text(dateNotes(notes))
                        .foregroundStyle(inks.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(CalendarTypography.metadata)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(description.joined(separator: "，"))
        .accessibilityAddTraits(.isHeader)
    }

    private func dateNotes(_ notes: [(text: String, ink: Color)]) -> AttributedString {
        var result = AttributedString()
        for (index, note) in notes.enumerated() {
            if index > 0 {
                result.append(AttributedString(" · "))
            }
            var segment = AttributedString(note.text)
            segment.swiftUI.foregroundColor = note.ink
            result.append(segment)
        }
        return result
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
                    Text("正在读取日程…").font(CalendarTypography.metadata).foregroundStyle(palette.panel.secondary)
                }
                .frame(minHeight: CalendarMetrics.controlHeight)
                .fixedSize(horizontal: false, vertical: true)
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
                .foregroundStyle(palette.panel.accent)
        }
        .font(CalendarTypography.metadata)
        .foregroundStyle(palette.panel.secondary)
        .frame(minHeight: CalendarMetrics.controlHeight)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func rows(_ rows: [CalendarAgenda.Row]) -> some View {
        let preview = CalendarAgenda.preview(rows)
        let hidden = rows.dropFirst(preview.count)
        let onlyEnded = hidden.allSatisfy(\.hasEnded)
        let visible = showsAllEvents ? rows[...] : preview
        return VStack(alignment: .leading, spacing: 2) {
            if !visible.isEmpty {
                // Keep the date and disclosure outside the scroll region.
                ViewThatFits(in: .vertical) {
                    VStack(alignment: .leading, spacing: 2) { eventRows(visible) }
                        .fixedSize(horizontal: false, vertical: true)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) { eventRows(visible) }
                    }
                    .scrollContentBackground(.hidden)
                    .scrollIndicators(.automatic, axes: .vertical)
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(minHeight: CalendarMetrics.eventRowHeight)
                    .accessibilityLabel("日程列表")
                    .id(AgendaScrollID(date: date, isExpanded: showsAllEvents))
                }
            }
            if !hidden.isEmpty {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { showsAllEvents.toggle() }
                } label: {
                    let title = if showsAllEvents {
                        onlyEnded ? "收起已结束日程" : "收起其他日程"
                    } else {
                        onlyEnded ? "查看 \(hidden.count) 项已结束日程" : "再看 \(hidden.count) 项日程"
                    }
                    HStack(spacing: 5) {
                        Text(title)
                        Image(systemName: showsAllEvents ? "chevron.up" : "chevron.down")
                            .font(CalendarTypography.marker)
                            .accessibilityHidden(true)
                    }
                    .font(CalendarTypography.action)
                    .foregroundStyle(palette.summary.accent)
                    .frame(minHeight: CalendarMetrics.controlHeight)
                }
                .buttonStyle(.hoverablePlain)
                .accessibilityValue(showsAllEvents ? "已展开" : "已折叠")
                .padding(.top, visible.isEmpty ? 0 : 4)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func eventRows(_ rows: ArraySlice<CalendarAgenda.Row>) -> some View {
        ForEach(rows) { row in
            CalendarEventRow(row: row, day: date, calendar: calendar, palette: palette)
        }
    }
}

private struct CalendarEventRow: View {
    let row: CalendarAgenda.Row
    let day: Date
    let calendar: Calendar
    let palette: CalendarPalette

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
        let ink = palette.eventMark(row.event.color.map { Color(cgColor: $0) })
        let timing = timeLabel
        let detail = [timing, source, status].compactMap(\.self)
        return HStack(alignment: .firstTextBaseline, spacing: CalendarMetrics.gap) {
            Text(timing)
                .font(CalendarTypography.time)
                .foregroundStyle(palette.summary.secondary)
                .fixedSize()
                .padding(.leading, 11)
                .overlay(alignment: .leading) {
                    Circle()
                        .fill(row.hasEnded ? palette.summary.secondary : ink)
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                }
                .frame(width: 91, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(CalendarTypography.row)
                    .foregroundStyle(row.hasEnded ? palette.summary.secondary : palette.summary.primary)
                    .lineLimit(1)
                if let source {
                    Text(source)
                        .font(CalendarTypography.metadata)
                        .foregroundStyle(palette.summary.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let status {
                Text(status)
                    .font(CalendarTypography.action)
                    .foregroundStyle(row.hasEnded ? palette.summary.secondary : palette.summary.accent)
                    .fixedSize()
            }
        }
        .frame(minHeight: CalendarMetrics.eventRowHeight)
        .help(([title] + detail).joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([title] + detail).joined(separator: "，"))
    }
}
