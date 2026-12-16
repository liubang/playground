import AppKit
import SwiftUI

let calendarModuleAutosaveName = "AuraBar.calendar"

/// Month grid and the selected date's agenda. Only the visible agenda
/// for today needs minute updates; the grid follows local-day rollovers.
struct CalendarPopover: View {
    let clock: MenuBarClock
    @ObservedObject var eventStore: EventStore
    @ObservedObject var holidaySync: HolidaySync

    @AppStorage("themePreference") private var themePreference = ThemePreference.system.rawValue
    @AppStorage(ThemeKind.key) private var themeKind = ThemeKind.everforest.rawValue
    @AppStorage(AccentColor.key) private var accentHex = ""
    @AppStorage("AuraBar.calendar.weekStart") private var weekStartRaw = WeekStart.monday.rawValue
    @AppStorage("AuraBar.calendar.showLunar") private var showLunar = true
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var gridFocused: Bool

    @State private var selection = CalendarSelection(date: .now)
    @State private var today = CalendarModel.calendar.startOfDay(for: .now)
    @State private var timeZone = TimeZone.current
    @State private var pickerYear: Int?
    @State private var annotations: (input: AnnotationInput, cells: [DayCellData])?
    @State private var agenda: (input: AgendaInput, days: [Date: [CalendarEvent]])?

    private struct AnnotationInput: Equatable, Sendable {
        let month: YearMonth
        let today: Date
        let weekStart: WeekStart
        let showLunar: Bool
        let holidayRevision: Int
    }

    private struct AgendaInput: Equatable {
        let month: YearMonth
        let timeZone: TimeZone
        let revision: Int
    }

    private static let weekdayHeight: CGFloat = 16
    private static let weekdaySpacing: CGFloat = 4
    private static let monthHeight = 6 * DayCell.height + weekdayHeight + weekdaySpacing
    private static let dayColumns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 7)
    private static let monthColumns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)

    private var calendar: Calendar {
        CalendarModel.calendar
    }

    private var displayed: YearMonth {
        YearMonth.containing(selection.date)
    }

    private var weekStart: WeekStart {
        WeekStart(rawValue: weekStartRaw) ?? .monday
    }

    private var appearance: ThemePreference {
        ThemePreference(rawValue: themePreference) ?? .system
    }

    var body: some View {
        let theme = appearance.theme(
            for: colorScheme,
            kind: ThemeKind(rawValue: themeKind) ?? .everforest,
            accentOverride: Color(hexString: accentHex),
        )
        let palette = CalendarPalette(theme: theme)
        let annotationInput = AnnotationInput(
            month: displayed,
            today: today,
            weekStart: weekStart,
            showLunar: showLunar,
            holidayRevision: holidaySync.revision,
        )
        let agendaInput = AgendaInput(month: displayed, timeZone: timeZone, revision: eventStore.revision)
        let days: [Date: [CalendarEvent]]? = if eventStore.status == .fullAccess, let agenda, agenda.input == agendaInput {
            agenda.days
        } else {
            nil
        }
        let cells = if let annotations,
                       annotations.input.month == annotationInput.month,
                       annotations.input.today == annotationInput.today,
                       annotations.input.weekStart == annotationInput.weekStart,
                       annotations.input.showLunar == annotationInput.showLunar
        {
            annotations.cells
        } else {
            CalendarModel.monthGrid(displayed, weekStart: weekStart, relativeTo: today)
                .map { DayCellData(day: $0) }
        }

        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 7) {
                header(palette)
                Group {
                    if let pickerYear {
                        monthPicker(year: pickerYear, palette: palette)
                    } else {
                        monthGrid(cells: cells, events: days ?? [:], palette: palette)
                    }
                }
                .frame(height: Self.monthHeight)
            }

            Divider().overlay(theme.cardBorder.opacity(0.6))

            VStack(alignment: .leading, spacing: 5) {
                selectedDay(palette)
                agendaSection(events: days.map { $0[selection.date] ?? [] }, palette: palette)
            }
            .padding(.horizontal, 2)

            footer(palette)
        }
        .padding(12)
        .frame(width: 316)
        .foregroundStyle(palette.primary)
        .background(theme.background)
        .environment(\.theme, theme)
        .preferredColorScheme(appearance.pinnedColorScheme)
        .task(id: eventStore.isPopoverOpen ? annotationInput : nil) {
            guard eventStore.isPopoverOpen else { return }
            let build = Task.detached(priority: .userInitiated) {
                let grid = CalendarModel.monthGrid(annotationInput.month, weekStart: annotationInput.weekStart, relativeTo: annotationInput.today)
                return DayCellData.month(grid, showLunar: annotationInput.showLunar)
            }
            let cells = await withTaskCancellationHandler {
                await build.value
            } onCancel: {
                build.cancel()
            }
            guard !Task.isCancelled else { return }
            annotations = (annotationInput, cells)
        }
        .task(id: eventStore.isPopoverOpen && eventStore.status == .fullAccess ? agendaInput : nil) {
            guard eventStore.isPopoverOpen, eventStore.status == .fullAccess, agenda?.input != agendaInput else { return }
            var calendar = calendar
            calendar.timeZone = agendaInput.timeZone
            let days = await eventStore.agenda(for: agendaInput.month, calendar: calendar)
            guard !Task.isCancelled else { return }
            agenda = (agendaInput, days)
        }
        .onChange(of: eventStore.status) { _, status in
            if status != .fullAccess {
                agenda = nil
            }
        }
        .onChange(of: eventStore.isPopoverOpen, initial: true) { _, open in
            if open {
                resetToToday()
            } else {
                gridFocused = false
            }
        }
        .onAppear {
            if eventStore.isPopoverOpen {
                gridFocused = true
            }
        }
        .onReceive(clock.dayChanged) { newToday in
            let followsToday = selection.date == today && pickerYear == nil
            today = newToday
            if followsToday {
                selection.select(newToday)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            resetToToday()
        }
    }

    private func resetToToday() {
        timeZone = .current
        today = calendar.startOfDay(for: .now)
        select(today)
        if eventStore.isPopoverOpen {
            gridFocused = true
        }
    }

    private func select(_ date: Date) {
        selection.select(date)
        pickerYear = nil
    }

    private func showMonth(_ month: YearMonth) {
        selection.show(month)
        pickerYear = nil
    }

    // MARK: - Month navigation

    private func header(_ palette: CalendarPalette) -> some View {
        let title = pickerYear.map { "\($0)年" } ?? displayed.title
        let canReturn = selection.date != today || pickerYear != nil
        return HStack(spacing: 6) {
            Button {
                if pickerYear == nil {
                    pickerYear = displayed.year
                } else {
                    pickerYear = nil
                    gridFocused = true
                }
            } label: {
                HStack(spacing: 5) {
                    Text(title)
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                    Image(systemName: pickerYear == nil ? "chevron.down" : "chevron.up")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(palette.secondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 24)
            }
            .buttonStyle(.hoverablePlain)
            .help(pickerYear == nil ? "选择年月" : "返回月历")
            .accessibilityLabel(pickerYear == nil ? "选择年月" : "返回月历")
            .accessibilityValue(title)

            Spacer(minLength: 6)
            Button(action: resetToToday) {
                Text("今天")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(canReturn ? palette.accent : palette.secondary)
                    .frame(minWidth: 32, minHeight: 24)
                    .background(canReturn ? palette.monthSelection : .clear, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.hoverablePlain)
            .disabled(!canReturn)
            .allowsHitTesting(canReturn)
            .help("回到今天")
            .accessibilityLabel("回到今天")

            HStack(spacing: 2) {
                navButton("chevron.left", label: pickerYear == nil ? "上个月" : "上一年", delta: -1)
                navButton("chevron.right", label: pickerYear == nil ? "下个月" : "下一年", delta: 1)
            }
            .foregroundStyle(palette.secondary)
        }
    }

    private func navButton(_ symbol: String, label: String, delta: Int) -> some View {
        Button {
            if let year = pickerYear {
                pickerYear = year + delta
            } else {
                showMonth(displayed.shifted(by: delta))
            }
        } label: {
            Image(systemName: symbol)
                .font(.caption.weight(.semibold))
                .frame(width: 18, height: 24)
        }
        .buttonStyle(.hoverablePlain)
        .help(label)
        .accessibilityLabel(label)
    }

    private func monthPicker(year: Int, palette: CalendarPalette) -> some View {
        let current = YearMonth.containing(today)
        return LazyVGrid(columns: Self.monthColumns, spacing: 8) {
            ForEach(1 ... 12, id: \.self) { month in
                let target = YearMonth(year: year, month: month)
                let selected = target == displayed
                Button {
                    showMonth(target)
                    gridFocused = true
                } label: {
                    Text("\(month)月")
                        .font(.system(.callout, design: .rounded).weight(selected ? .semibold : .regular))
                        .monospacedDigit()
                        .foregroundStyle(selected || target == current ? palette.accent : palette.primary)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background(selected ? palette.monthSelection : .clear, in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.hoverablePlain)
                .accessibilityLabel(target == current ? "\(target.title)，本月" : target.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .accessibilityLabel("选择月份")
    }

    private func monthGrid(cells: [DayCellData], events: [Date: [CalendarEvent]], palette: CalendarPalette) -> some View {
        VStack(spacing: Self.weekdaySpacing) {
            LazyVGrid(columns: Self.dayColumns) {
                ForEach(CalendarModel.weekdaySymbols(weekStart: weekStart), id: \.self) { symbol in
                    Text(symbol)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.secondary)
                        .frame(maxWidth: .infinity, minHeight: Self.weekdayHeight)
                }
            }
            .accessibilityHidden(true)

            LazyVGrid(columns: Self.dayColumns, spacing: 0) {
                ForEach(cells) { data in
                    DayCell(data: data, isSelected: selection.date == data.id, hasEvent: events[data.id] != nil, palette: palette) {
                        select(data.id)
                        gridFocused = true
                    }
                    .equatable()
                }
            }
        }
        .focusable()
        .focused($gridFocused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]) { press in
            guard gridFocused else { return .ignored }
            let days = switch press.key {
            case .leftArrow: -1
            case .rightArrow: 1
            case .upArrow: -7
            case .downArrow: 7
            default: 0
            }
            guard let next = calendar.date(byAdding: .day, value: days, to: selection.date) else { return .ignored }
            select(next)
            return .handled
        }
    }

    // MARK: - Selected date

    private func selectedDay(_ palette: CalendarPalette) -> some View {
        let date = selection.date
        let fields = calendar.dateComponents([.month, .day], from: date)
        let lunar = showLunar ? "农历 \(Lunar.longText(for: date))" : nil
        let holiday = Holidays.entry(for: date)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Text("\(fields.month ?? 0)月\(fields.day ?? 0)日 · \(CalendarModel.weekdayName(date))")
                        .font(.callout.weight(.semibold))
                        .monospacedDigit()
                    if date == today {
                        Text("今天")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(palette.monthSelection, in: Capsule())
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)

                Spacer(minLength: 4)

                Button(action: openCalendarApp) {
                    HStack(spacing: 4) {
                        Text("打开系统日历")
                        Image(systemName: "arrow.up.right")
                            .font(.caption2.weight(.semibold))
                            .accessibilityHidden(true)
                    }
                    .font(.caption)
                    .foregroundStyle(palette.secondary)
                }
                .buttonStyle(.hoverablePlain)
                .help("打开 macOS 日历")
            }

            if lunar != nil || holiday != nil {
                let context = Text(lunar ?? "").foregroundStyle(palette.secondary)
                let separator = lunar != nil && holiday != nil ? " · " : ""
                let note = holiday.map { "\($0.name) \($0.kind == .rest ? "休假" : "补班")" } ?? ""
                let status = Text(note).foregroundStyle(holiday?.kind == .work ? palette.work : palette.rest)
                Text("\(context)\(separator)\(status)")
                    .font(.caption)
                    .foregroundStyle(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Agenda

    @ViewBuilder
    private func agendaSection(events: [CalendarEvent]?, palette: CalendarPalette) -> some View {
        switch eventStore.status {
        case .notDetermined:
            let requesting = eventStore.isRequestingAccess
            agendaMessage(requesting ? "等待系统授权…" : "授权后显示日程", palette: palette) {
                if !requesting {
                    Button("允许访问", action: eventStore.requestAccess)
                }
            }
        case .denied:
            agendaMessage("未开启日历访问权限", palette: palette) {
                Button("去设置", action: openCalendarPrivacySettings)
            }
        case .fullAccess:
            if let events, !events.isEmpty {
                let date = selection.date
                if date == today, eventStore.isPopoverOpen, events.contains(where: { !$0.isAllDay }) {
                    TimelineView(.everyMinute) { _ in
                        // Read wall time on open as well as on each scheduled refresh.
                        eventList(CalendarAgenda.rows(for: events, on: date, relativeTo: .now), day: date, palette: palette)
                    }
                } else {
                    eventList(CalendarAgenda.rows(for: events, on: date), day: date, palette: palette)
                }
            } else {
                Text(events == nil ? "正在读取日程…" : "当天没有日程")
                    .font(.caption)
                    .foregroundStyle(palette.secondary)
                    .frame(minHeight: CalendarEventRow.height)
            }
        }
    }

    private func agendaMessage(_ text: String, palette: CalendarPalette, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: 6) {
            Text(text).foregroundStyle(palette.secondary)
            Spacer(minLength: 0)
            action()
                .buttonStyle(.hoverablePlain)
                .foregroundStyle(palette.accent)
        }
        .font(.caption)
        .frame(minHeight: CalendarEventRow.height)
    }

    private func eventList(_ rows: [CalendarAgenda.Row], day: Date, palette: CalendarPalette) -> some View {
        let visible = min(rows.count, 4)
        let overflowCount = rows.count - visible
        let scrollable = overflowCount > 0
        return VStack(alignment: .leading, spacing: 3) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        CalendarEventRow(event: row.event, day: day, highlight: row.highlight, palette: palette)
                    }
                }
            }
            // Leave room for the native overlay scroller without moving it inward.
            .contentMargins(.trailing, scrollable ? 18 : 0, for: .scrollContent)
            .scrollBounceBehavior(.basedOnSize)
            .scrollDisabled(!scrollable)
            .scrollIndicators(scrollable ? .automatic : .hidden)
            .frame(height: CGFloat(visible) * CalendarEventRow.height)
            .id(day)
            if scrollable {
                Text("还有 \(overflowCount) 项 · 滚动查看")
                    .font(.caption2)
                    .foregroundStyle(palette.secondary)
            }
        }
    }

    private func openCalendarApp() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal"),
              NSWorkspace.shared.open(url)
        else { return }
        NotificationCenter.default.post(name: .statusItemPopoverCloseRequest, object: nil)
    }

    private func openCalendarPrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars"),
              NSWorkspace.shared.open(url)
        else { return }
        NotificationCenter.default.post(name: .statusItemPopoverCloseRequest, object: nil)
    }

    // MARK: - Upcoming holiday and footer

    private func holidaySummary(_ holiday: Holidays.HolidayBlock, palette: CalendarPalette) -> some View {
        let delta = calendar.dateComponents([.day], from: today, to: holiday.start).day ?? 0
        let context = delta > 0 ? "下个假期" : "假期中"
        let dates = holiday.start == holiday.end
            ? shortDate(holiday.start) : "\(shortDate(holiday.start))–\(shortDate(holiday.end))"
        let timing = delta > 0 ? "还有 \(delta) 天" : "第 \(1 - delta) 天"
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            summaryIcon("calendar", color: palette.accent)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(holiday.name)
                        .font(.callout.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Text(timing)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .fixedSize()
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(palette.monthSelection, in: Capsule())
                }
                Text("\(context) · \(dates) · 共 \(holiday.days) 天")
                    .font(.caption)
                    .foregroundStyle(palette.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(context)，\(holiday.name)，\(timing)，\(dates)，共 \(holiday.days) 天")
    }

    private func workdaySummary(_ workdays: [Holidays.ShiftedWorkday], holiday: Holidays.HolidayBlock?, palette: CalendarPalette) -> some View {
        let dates = workdays.map { workday in
            let weekday = calendar.shortWeekdaySymbols[calendar.component(.weekday, from: workday.date) - 1]
            let showsName = !workday.holidayName.isEmpty && !(holiday.map { workday.belongs(to: $0) } ?? false)
            let suffix = showsName ? "，\(workday.holidayName)" : ""
            return "\(shortDate(workday.date))（\(weekday)\(suffix)）"
        }.joined(separator: "、")
        let label = Text("补班").fontWeight(.medium).foregroundStyle(palette.work)
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            summaryIcon("briefcase", color: palette.work)
            Text("\(label) · \(dates)")
                .font(.caption)
                .foregroundStyle(palette.secondary)
                .lineLimit(2)
                .help("补班：\(dates)")
                .accessibilityLabel("补班：\(dates)")
        }
    }

    private func summaryIcon(_ symbol: String, color: Color) -> some View {
        Image(systemName: symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .frame(width: 14)
            .accessibilityHidden(true)
    }

    private func shortDate(_ date: Date) -> String {
        let fields = calendar.dateComponents([.month, .day], from: date)
        return "\(fields.month ?? 0).\(fields.day ?? 0)"
    }

    private func footer(_ palette: CalendarPalette) -> some View {
        let holiday = Holidays.nextHoliday(from: today)
        let workdays = Holidays.upcomingWorkdays(from: today, for: holiday)
        return VStack(alignment: .trailing, spacing: 5) {
            VStack(alignment: .leading, spacing: 5) {
                if let holiday {
                    holidaySummary(holiday, palette: palette)
                } else if workdays.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        summaryIcon("calendar", color: palette.secondary)
                        Text("暂无已知的假期安排")
                            .font(.caption)
                            .foregroundStyle(palette.secondary)
                    }
                }
                if !workdays.isEmpty {
                    workdaySummary(workdays, holiday: holiday, palette: palette)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .monospacedDigit()
            .cardStyle()

            SettingsGearMenu()
                .padding(.trailing, 2)
        }
    }
}

private struct CalendarEventRow: View {
    static let height: CGFloat = 24

    let event: CalendarEvent
    let day: Date
    let highlight: CalendarAgenda.Highlight?
    let palette: CalendarPalette

    private var highlightLabel: String? {
        switch highlight {
        case .inProgress: "进行中"
        case .next: "下一项"
        case nil: nil
        }
    }

    private var title: String {
        event.title.isEmpty ? "未命名日程" : event.title
    }

    private var timeLabel: String {
        switch event.timing(on: day) {
        case .allDay: "全天"
        case let .range(start, end): start == end ? time(start) : "\(time(start))–\(time(end))"
        case let .starts(start): "\(time(start)) 起"
        case let .ends(end): "至 \(time(end))"
        case .continues: "跨日进行"
        }
    }

    private func time(_ date: Date) -> String {
        let fields = CalendarModel.calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", fields.hour ?? 0, fields.minute ?? 0)
    }

    var body: some View {
        let detail = [highlightLabel, timeLabel, event.calendarTitle].compactMap(\.self).joined(separator: " · ")
        return HStack(spacing: 7) {
            Capsule()
                .fill(event.color.map { Color(cgColor: $0) } ?? palette.accent)
                .frame(width: 3, height: 12)
            Text(timeLabel)
                .monospacedDigit()
                .foregroundStyle(palette.secondary)
                .lineLimit(1)
                .frame(width: 76, alignment: .leading)
            Text(title)
                .fontWeight(.medium)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let highlightLabel {
                Text(highlightLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.accent)
                    .fixedSize()
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(palette.monthSelection, in: Capsule())
            }
        }
        .font(.caption)
        .frame(height: Self.height)
        .help("\(title)\n\(detail)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([highlightLabel, timeLabel, title, event.calendarTitle].compactMap(\.self).joined(separator: "，"))
    }
}
