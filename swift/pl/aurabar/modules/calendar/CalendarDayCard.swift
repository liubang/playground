import AppKit
import SwiftUI

/// Recessed selected-day card with pinned all-day banners, dual-line tabular timeline,
/// live meeting highlights, one-click video meeting join, and serene empty states.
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
    /// Optional wall-clock override for deterministic tests and previews.
    var referenceNow: Date?
    let palette: CalendarPalette
    @Binding var showsAllEvents: Bool
    let onRequestAccess: () -> Void
    let onOpenSettings: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isPanelPreview) private var isPreview

    private struct AgendaScrollID: Hashable {
        let date: Date
        let isExpanded: Bool
    }

    private var isToday: Bool {
        date == today
    }

    private var isDayOff: Bool {
        Holidays.isDayOff(isWeekend: calendar.isDateInWeekend(date), kind: holiday?.kind)
    }

    private var relativeDayLabel: String {
        let delta = CalendarModel.days(from: today, to: date, calendar: calendar)
        return switch delta {
        case 0: "今天"
        case 1: "明天"
        case 2: "后天"
        case -1: "昨天"
        case let d where d > 2: "\(d) 天后"
        case let d: "\(-d) 天前"
        }
    }

    private var eventCountBadge: String? {
        guard status == .fullAccess, let events else { return nil }
        return events.isEmpty ? "空闲" : "\(events.count) 项日程"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: CalendarMetrics.cardRadius)
        VStack(alignment: .leading, spacing: 6) {
            dateHeader
                .fixedSize(horizontal: false, vertical: true)
            CalendarRule(color: palette.rule.opacity(0.85), fadedEdges: true)
            agendaBody
        }
        .padding(.horizontal, CalendarMetrics.cardInset)
        .padding(.vertical, 8.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(palette.summary.primary)
        .background {
            shape.fill(palette.summaryFill)
                .overlay {
                    shape.strokeBorder(palette.rule, lineWidth: 1)
                        .allowsHitTesting(false)
                }
        }
        .accessibilityElement(children: .contain)
    }

    private var dateHeader: some View {
        let weekday = CalendarModel.weekdayName(date, calendar: calendar)
        let otherYear = !calendar.isDate(date, equalTo: today, toGranularity: .year)
        let title = "\(CalendarModel.dateLabel(date, includeYear: otherYear, calendar: calendar)) · \(weekday)"
        let fullDate = CalendarModel.dateLabel(date, includeYear: true, calendar: calendar)
        let relative = relativeDayLabel

        var notes: [(text: String, ink: Color)] = []
        if showLunar {
            notes.append(("农历\(Lunar.longText(for: date, calendar: calendar))", palette.summary.secondary))
        }
        if let holiday {
            let kind = holiday.kind == .rest ? "休假" : "补班"
            notes.append(("\(kind)：\(holiday.name)", palette.summary.holiday(holiday.kind)))
        }

        let voiceOver = [fullDate, weekday, relative] + notes.map(\.text) + (eventCountBadge.map { [$0] } ?? [])

        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(verbatim: title)
                    .font(CalendarTypography.dateTitle)
                    .foregroundStyle(palette.summary.primary)
                    .fixedSize()
                relativePill(relative)
                Spacer(minLength: 4)
                if let eventCountBadge {
                    Text(eventCountBadge)
                        .font(CalendarTypography.pill)
                        .foregroundStyle(palette.summary.secondary)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2.5)
                        .background(palette.rowFill, in: RoundedRectangle(cornerRadius: 6))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(palette.rowBorder, lineWidth: 0.75)
                                .allowsHitTesting(false)
                        }
                        .fixedSize()
                }
            }
            if !notes.isEmpty {
                Text(attributedNotes(notes))
                    .font(CalendarTypography.metadata)
                    .foregroundStyle(palette.summary.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(voiceOver.joined(separator: "，"))
        .accessibilityAddTraits(.isHeader)
    }

    private func relativePill(_ label: String) -> some View {
        let shape = Capsule()
        let fill = isToday ? palette.liveRowFill : palette.rowFill
        let stroke = isToday ? palette.liveRowBorder : palette.rowBorder
        let ink = isToday ? palette.summary.accent : palette.summary.secondary
        return HStack(spacing: 4) {
            if isToday {
                Circle()
                    .fill(palette.summary.accent)
                    .frame(width: 5, height: 5)
            }
            Text(label)
        }
        .font(CalendarTypography.pill)
        .foregroundStyle(ink)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(fill, in: shape)
        .overlay {
            shape.strokeBorder(stroke, lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .fixedSize()
    }

    private func attributedNotes(_ notes: [(text: String, ink: Color)]) -> AttributedString {
        var result = AttributedString()
        for (index, note) in notes.enumerated() {
            if index > 0 {
                var separator = AttributedString(" · ")
                separator.swiftUI.foregroundColor = palette.summary.secondary
                result.append(separator)
            }
            var segment = AttributedString(note.text)
            segment.swiftUI.foregroundColor = note.ink
            result.append(segment)
        }
        return result
    }

    @ViewBuilder
    private var agendaBody: some View {
        switch status {
        case .notDetermined:
            let requesting = isRequestingAccess
            statusMessage(requesting ? "等待系统授权…" : "允许读取后可在此查看日程", symbol: "lock") {
                if !requesting {
                    Button("允许访问", action: onRequestAccess)
                }
            }
        case .denied:
            statusMessage("未开启日历访问权限", symbol: "lock") {
                Button("去设置", action: onOpenSettings)
            }
        case .fullAccess:
            if let events {
                if events.isEmpty {
                    emptyStateRow
                } else if let referenceNow {
                    rows(CalendarAgenda.rows(for: events, on: date, relativeTo: referenceNow, calendar: calendar))
                } else if isToday, isPopoverOpen, events.contains(where: { !$0.isAllDay }) {
                    TimelineView(.everyMinute) { _ in
                        rows(CalendarAgenda.rows(for: events, on: date, relativeTo: .now, calendar: calendar))
                    }
                } else {
                    rows(CalendarAgenda.rows(for: events, on: date, calendar: calendar))
                }
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("正在读取日程…")
                        .font(CalendarTypography.metadata)
                        .foregroundStyle(palette.summary.secondary)
                }
                .frame(minHeight: CalendarMetrics.controlHeight)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var emptyStateRow: some View {
        let text = isToday && isDayOff ? "今日无日程，享受静谧时光" : "当天暂无日程安排"
        return HStack(spacing: 9) {
            ZStack {
                Circle()
                    .fill(palette.liveRowFill)
                    .overlay {
                        Circle().strokeBorder(palette.liveRowBorder, lineWidth: 0.75)
                    }
                Image(systemName: isDayOff ? "moon.stars" : "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.summary.accent)
            }
            .frame(width: 22, height: 22)
            .accessibilityHidden(true)

            Text(text)
                .font(CalendarTypography.row)
                .foregroundStyle(palette.summary.secondary)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func statusMessage(_ text: String, symbol: String, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: CalendarMetrics.gap) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(text)
            Spacer(minLength: 0)
            action()
                .font(CalendarTypography.action)
                .buttonStyle(.hoverablePlain)
                .foregroundStyle(palette.summary.accent)
        }
        .font(CalendarTypography.metadata)
        .foregroundStyle(palette.summary.secondary)
        .frame(minHeight: CalendarMetrics.controlHeight)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func rows(_ allRows: [CalendarAgenda.Row]) -> some View {
        let preview = CalendarAgenda.preview(allRows)
        let hidden = allRows.dropFirst(preview.count)
        let onlyEnded = hidden.allSatisfy(\.hasEnded)
        let visible = showsAllEvents ? allRows[...] : preview

        let allDayVisible = visible.enumerated().filter(\.element.event.isAllDay)
        let timedVisible = visible.enumerated().filter { !$0.element.event.isAllDay }

        return VStack(alignment: .leading, spacing: 3.5) {
            if !allDayVisible.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(allDayVisible, id: \.element.id) { _, row in
                        CalendarAllDayBanner(row: row, palette: palette)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }

            if !timedVisible.isEmpty {
                ViewThatFits(in: .vertical) {
                    VStack(alignment: .leading, spacing: 3) {
                        timedRows(timedVisible)
                    }
                    .fixedSize(horizontal: false, vertical: true)

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            timedRows(timedVisible)
                        }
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
                        onlyEnded ? "收起已结束日程" : "收起其余日程"
                    } else {
                        onlyEnded ? "查看 \(hidden.count) 项已结束日程" : "展开其余 \(hidden.count) 项日程"
                    }
                    HStack(spacing: 4) {
                        Text(title)
                        Image(systemName: showsAllEvents ? "chevron.up" : "chevron.down")
                            .font(CalendarTypography.marker)
                            .accessibilityHidden(true)
                    }
                    .font(CalendarTypography.action)
                    .foregroundStyle(palette.summary.accent)
                    .frame(minHeight: 18)
                }
                .buttonStyle(.hoverablePlain)
                .accessibilityValue(showsAllEvents ? "已展开" : "已折叠")
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func timedRows(_ items: [(offset: Int, element: CalendarAgenda.Row)]) -> some View {
        ForEach(items, id: \.element.id) { index, row in
            CalendarEventRow(
                row: row,
                slotIndex: index,
                day: date,
                calendar: calendar,
                palette: palette,
                isPreview: isPreview,
            )
        }
    }
}

/// Compact pinned banner for all-day milestones and holidays (canonical Everforest `bg_yellow`).
private struct CalendarAllDayBanner: View {
    let row: CalendarAgenda.Row
    let palette: CalendarPalette

    private var title: String {
        row.event.title.isEmpty ? "未命名日程" : row.event.title
    }

    var body: some View {
        let source = row.event.calendarTitle.flatMap { $0.isEmpty ? nil : $0 }
        let shape = RoundedRectangle(cornerRadius: 8)
        return HStack(spacing: 7) {
            Text("全天")
                .font(CalendarTypography.allDayTag)
                .foregroundStyle(palette.summary.lunarMonth)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 1.5)
                .background(palette.summary.lunarMonth.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                .fixedSize()

            Text(title)
                .font(CalendarTypography.row)
                .foregroundStyle(palette.summary.primary)
                .lineLimit(1)

            Spacer(minLength: 4)

            if let source {
                Text(source)
                    .font(CalendarTypography.metadata)
                    .foregroundStyle(palette.summary.lunarMonth.opacity(0.85))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8.5)
        .frame(minHeight: CalendarMetrics.allDayRowHeight)
        .background(palette.allDayFill, in: shape)
        .overlay {
            shape.strokeBorder(palette.allDayBorder, lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([title, "全天", source].compactMap(\.self).joined(separator: "，"))
    }
}

/// Timed event row with dual-line tabular time axis, category bar, live highlight, and meeting join chip.
private struct CalendarEventRow: View {
    let row: CalendarAgenda.Row
    let slotIndex: Int
    let day: Date
    let calendar: Calendar
    let palette: CalendarPalette
    let isPreview: Bool

    private var isLive: Bool {
        row.state == .inProgress
    }

    private var statusText: String? {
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

    private var timeColumns: (top: String, bottom: String?) {
        switch row.event.timing(on: day, calendar: calendar) {
        case .allDay:
            ("全天", nil)
        case let .range(start, end):
            start == end ? (time(start), nil) : (time(start), endTime(end))
        case let .starts(start):
            (time(start), "起")
        case let .ends(end):
            ("至", endTime(end))
        case .continues:
            ("跨日", "进行")
        }
    }

    private func endTime(_ date: Date) -> String {
        date == calendar.dateInterval(of: .day, for: day)?.end ? "24:00" : time(date)
    }

    private func time(_ date: Date) -> String {
        let fields = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", fields.hour ?? 0, fields.minute ?? 0)
    }

    private var metadataLine: String? {
        let source = row.event.calendarTitle.flatMap { $0.isEmpty ? nil : $0 }
        let place = row.event.location.flatMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("http://"), !trimmed.hasPrefix("https://") else { return nil }
            return trimmed
        }
        let segments = [statusText, place ?? source].compactMap(\.self)
        return segments.isEmpty ? nil : segments.joined(separator: " · ")
    }

    var body: some View {
        let times = timeColumns
        let barColor = palette.eventMark(row.event.color.map { Color(cgColor: $0) }, fallbackSlot: slotIndex)
        let shape = RoundedRectangle(cornerRadius: 9)
        let fill: Color = if isLive {
            palette.liveRowFill
        } else if row.hasEnded {
            .clear
        } else {
            palette.rowFill
        }
        let border: Color = if isLive {
            palette.liveRowBorder
        } else if row.hasEnded {
            .clear
        } else {
            palette.rowBorder
        }

        return HStack(spacing: 8) {
            // 1. Tabular Dual-Line Start / End Time Axis
            VStack(alignment: .trailing, spacing: 1) {
                Text(verbatim: times.top)
                    .font(CalendarTypography.timeStart)
                    .foregroundStyle(isLive ? palette.summary.accent : palette.summary.primary)
                if let bottom = times.bottom {
                    Text(verbatim: bottom)
                        .font(CalendarTypography.timeEnd)
                        .foregroundStyle(palette.summary.secondary)
                }
            }
            .frame(width: 36, alignment: .trailing)

            // 2. Category Vertical Bar
            Capsule()
                .fill(barColor)
                .frame(width: 2.5, height: 22)
                .accessibilityHidden(true)

            // 3. Title & Context Metadata
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(CalendarTypography.row)
                    .foregroundStyle(palette.summary.primary)
                    .lineLimit(1)

                if let meta = metadataLine {
                    HStack(spacing: 4) {
                        if isLive {
                            Circle()
                                .fill(palette.summary.accent)
                                .frame(width: 5, height: 5)
                        }
                        Text(meta)
                            .font(CalendarTypography.metadata)
                            .foregroundStyle(isLive ? palette.summary.accent : palette.summary.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // 4. Optional One-Click Meeting Join Chip
            if let meeting = row.event.meetingLink, !row.hasEnded {
                Button {
                    guard !isPreview, NSWorkspace.shared.open(meeting.url) else { return }
                    NotificationCenter.default.post(name: .statusItemPopoverCloseRequest, object: nil)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "video.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text(meeting.label)
                            .font(CalendarTypography.action)
                    }
                    .foregroundStyle(isLive ? palette.todayInk : palette.summary.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(
                        isLive ? palette.todayFill : palette.gridHoverSurface,
                        in: RoundedRectangle(cornerRadius: 6),
                    )
                }
                .buttonStyle(.plain)
                .disabled(isPreview)
                .help("打开线上会议：\(meeting.url.absoluteString)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .frame(minHeight: CalendarMetrics.eventRowHeight)
        .background(fill, in: shape)
        .overlay {
            if border != .clear {
                shape.strokeBorder(border, lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
        }
        .opacity(row.hasEnded ? 0.46 : 1)
        .help([title, [times.top, times.bottom].compactMap(\.self).joined(separator: "–"), metadataLine].compactMap(\.self).joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([title, times.top, times.bottom, metadataLine].compactMap(\.self).joined(separator: "，"))
    }
}
