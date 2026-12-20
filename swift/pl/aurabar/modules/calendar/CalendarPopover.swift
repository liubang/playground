import AppKit
import SwiftUI

/// The month plate and its selected day's agenda share the main page.
/// The title opens the year index; the fixed footer opens the holiday page.
struct CalendarPopover: View {
    let clock: MenuBarClock
    @ObservedObject var eventStore: EventStore
    @ObservedObject var holidaySync: HolidaySync

    @AppStorage("AuraBar.calendar.weekStart") private var weekStartRaw = WeekStart.monday.rawValue
    @AppStorage("AuraBar.calendar.showLunar") private var showLunar = true
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var gridFocused: Bool

    @State private var selection = CalendarSelection(date: .now)
    @State private var today = CalendarModel.calendar.startOfDay(for: .now)
    @State private var calendar = CalendarModel.calendar(in: .current)
    @State private var page = Page.month
    @State private var showsAllEvents = false
    @State private var annotations: (input: AnnotationInput, cells: [DayCellData])?
    @State private var agenda: AgendaSnapshot?

    private enum Page: Equatable {
        case month
        case months(Int)
        case holidays
    }

    private struct AnnotationInput: Equatable, Sendable {
        let month: YearMonth
        let today: Date
        let calendar: Calendar
        let weekStart: WeekStart
        let holidays: Holidays.Snapshot

        func cells(showLunar: Bool) -> [DayCellData] {
            let grid = CalendarModel.monthGrid(month, weekStart: weekStart, relativeTo: today, calendar: calendar)
            return DayCellData.month(grid, showLunar: showLunar, calendar: calendar, holidays: holidays)
        }
    }

    private struct AgendaInput: Equatable {
        let interval: DateInterval
        let calendar: Calendar
        let revision: Int
    }

    private struct AgendaSnapshot {
        let input: AgendaInput
        let days: [Date: [CalendarEvent]]

        func events(on date: Date) -> [CalendarEvent]? {
            guard input.interval.start <= date, date < input.interval.end else { return nil }
            return days[date] ?? []
        }
    }

    private var displayed: YearMonth {
        YearMonth.containing(selection.date, calendar: calendar)
    }

    private var weekStart: WeekStart {
        WeekStart(rawValue: weekStartRaw) ?? .monday
    }

    var body: some View {
        let palette = CalendarPalette(theme: theme)
        let holidays = holidaySync.snapshot
        let monthIsOpen = eventStore.isPopoverOpen && page == .month
        let annotationInput = AnnotationInput(
            month: displayed, today: today, calendar: calendar, weekStart: weekStart, holidays: holidays,
        )
        let lunarInput = monthIsOpen && showLunar ? annotationInput : nil
        let agendaInput = monthIsOpen && eventStore.status == .fullAccess
            ? CalendarModel.monthGridInterval(displayed, weekStart: weekStart, calendar: calendar).map {
                AgendaInput(interval: $0, calendar: calendar, revision: eventStore.revision)
            }
            : nil
        // On a month change, keep overlapping days available during the next query.
        let currentAgenda: AgendaSnapshot? = if let agendaInput, let agenda,
                                                agenda.input.calendar == agendaInput.calendar,
                                                agenda.input.revision == agendaInput.revision
        {
            agenda
        } else {
            nil
        }

        ScrollViewReader { scroll in
            let revealTop = { scroll.scrollTo(PanelScrollTarget.content, anchor: .top) }
            let goToToday = {
                resetToToday()
                revealTop()
            }
            PopoverPanel(overflow: .native, flatBackdrop: true) {
                header(palette: palette, onToday: goToToday)
            } content: {
                switch page {
                case .month:
                    monthPage(
                        cells: gridCells(for: annotationInput),
                        holiday: holidays.entry(for: selection.date, calendar: calendar),
                        agenda: currentAgenda,
                        palette: palette,
                        onToday: goToToday,
                    )
                case let .months(year):
                    CalendarMonthPicker(
                        year: year,
                        displayed: displayed,
                        current: YearMonth.containing(today, calendar: calendar),
                        palette: palette,
                    ) { target in
                        selection.show(target, calendar: calendar)
                        page = .month
                    }
                case .holidays:
                    CalendarHolidayPage(
                        today: today,
                        calendar: calendar,
                        displayedYear: displayed.year,
                        holidays: holidays,
                        holidaySync: holidaySync,
                        palette: palette,
                        onSelect: select,
                    )
                }
            } footer: {
                footer(holidays: holidays, palette: palette)
            }
            .onChange(of: page) { _, page in
                if page == .month {
                    gridFocused = eventStore.isPopoverOpen
                    scroll.scrollTo(selection.date)
                } else {
                    showsAllEvents = false
                    gridFocused = false
                    revealTop()
                }
            }
            .onChange(of: selection.date) { _, date in
                showsAllEvents = false
                if page == .month {
                    // Keep the cell visible without scrolling when it already fits.
                    scroll.scrollTo(date)
                }
            }
            .onChange(of: eventStore.isPopoverOpen, initial: true) { _, open in
                if open {
                    goToToday()
                    Task { await holidaySync.refreshIfStale() }
                } else {
                    showsAllEvents = false
                    gridFocused = false
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange).receive(on: RunLoop.main)) { _ in
                refreshToday(at: .now, revealTop: revealTop)
            }
            .onReceive(clock.dayChanged) { now in
                refreshToday(at: now, revealTop: revealTop)
            }
        }
        .foregroundStyle(palette.primary)
        .task(id: lunarInput) {
            guard let lunarInput, annotations?.input != lunarInput, !Task.isCancelled else { return }
            let cells = await Task.detached(priority: .userInitiated) {
                lunarInput.cells(showLunar: true)
            }.value
            guard !Task.isCancelled else { return }
            annotations = (lunarInput, cells)
        }
        .task(id: agendaInput) {
            guard let agendaInput, agenda?.input != agendaInput else { return }
            let days = await eventStore.agenda(in: agendaInput.interval, calendar: agendaInput.calendar)
            guard !Task.isCancelled else { return }
            agenda = AgendaSnapshot(input: agendaInput, days: days)
        }
        .onChange(of: eventStore.status) { _, status in
            if status != .fullAccess {
                agenda = nil
                showsAllEvents = false
            }
        }
    }

    private func gridCells(for input: AnnotationInput) -> [DayCellData] {
        if showLunar, let annotations, annotations.input == input {
            return annotations.cells
        }
        // Keep holiday badges and festival labels visible while lunar text loads.
        return input.cells(showLunar: false)
    }

    private func refreshToday(at now: Date, revealTop: () -> Void) {
        if calendar.timeZone != .current {
            resetToToday(at: now)
            revealTop()
        } else {
            let newToday = calendar.startOfDay(for: now)
            guard newToday != today else { return }
            let followsToday = page == .month && selection.date == today
            today = newToday
            if followsToday {
                select(newToday)
            }
        }
        if eventStore.isPopoverOpen {
            Task { await holidaySync.refreshIfStale() }
        }
    }

    private func resetToToday(at now: Date = .now) {
        let current = CalendarModel.calendar(in: .current)
        calendar = current
        today = current.startOfDay(for: now)
        selection.select(now, calendar: current)
        page = .month
        showsAllEvents = false
        gridFocused = eventStore.isPopoverOpen
    }

    private func select(_ date: Date) {
        selection.select(date, calendar: calendar)
        page = .month
    }

    // MARK: - Month and year navigation

    @ViewBuilder
    private func header(palette: CalendarPalette, onToday: @escaping () -> Void) -> some View {
        switch page {
        case .month:
            monthHeader(palette: palette, onToday: onToday)
        case let .months(year):
            yearHeader(year: year, palette: palette, onToday: onToday)
        case .holidays:
            holidayHeader(palette)
        }
    }

    private func monthHeader(palette: CalendarPalette, onToday: @escaping () -> Void) -> some View {
        HStack(spacing: CalendarMetrics.gap) {
            Button {
                page = .months(displayed.year)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: "\(displayed.month)月")
                        .font(CalendarTypography.heading)
                    Text(verbatim: "\(displayed.year)年")
                        .font(CalendarTypography.metadata)
                        .foregroundStyle(palette.secondary)
                    chevron("chevron.down", palette: palette)
                }
                .fixedSize()
                .padding(.horizontal, 4)
                .frame(minHeight: CalendarMetrics.controlHeight)
            }
            .buttonStyle(CalendarControlStyle(palette: palette))
            .help("选择年月")
            .accessibilityLabel("选择年月")
            .accessibilityValue(displayed.title)
            .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 0)

            todayButton(palette: palette, action: onToday)
            navigationGroup(previous: "上个月", next: "下个月", palette: palette) { moveMonth(by: -1) } forward: { moveMonth(by: 1) }
        }
    }

    private func todayButton(palette: CalendarPalette, action: @escaping () -> Void) -> some View {
        let showsToday = page == .month && selection.date == today
        return Button(action: action) {
            Text("今天")
                .font(CalendarTypography.action)
                .foregroundStyle(showsToday ? palette.secondary : palette.accent)
                .padding(.horizontal, CalendarMetrics.gap)
                .frame(minHeight: CalendarMetrics.controlHeight)
        }
        .buttonStyle(CalendarControlStyle(palette: palette))
        .help("回到今天")
        .accessibilityLabel("回到今天")
    }

    private func yearHeader(year: Int, palette: CalendarPalette, onToday: @escaping () -> Void) -> some View {
        HStack(spacing: CalendarMetrics.gap) {
            navigationButton("chevron.left", label: "返回月历", palette: palette) { page = .month }
            Text(verbatim: "\(year)年")
                .font(CalendarTypography.heading)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            todayButton(palette: palette, action: onToday)
            navigationGroup(previous: "上一年", next: "下一年", palette: palette) { page = .months(year - 1) } forward: { page = .months(year + 1) }
        }
    }

    private func navigationGroup(
        previous: String,
        next: String,
        palette: CalendarPalette,
        back: @escaping () -> Void,
        forward: @escaping () -> Void,
    ) -> some View {
        HStack(spacing: 0) {
            navigationButton("chevron.left", label: previous, palette: palette, action: back)
            navigationButton("chevron.right", label: next, palette: palette, action: forward)
        }
    }

    private func navigationButton(_ symbol: String, label: String, palette: CalendarPalette, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            chevron(symbol, palette: palette)
                .frame(width: CalendarMetrics.controlHeight, height: CalendarMetrics.controlHeight)
        }
        .buttonStyle(CalendarControlStyle(palette: palette))
        .help(label)
        .accessibilityLabel(label)
    }

    private func moveMonth(by delta: Int) {
        selection.show(displayed.shifted(by: delta), calendar: calendar)
    }

    private func monthPage(
        cells: [DayCellData],
        holiday: Holidays.Entry?,
        agenda: AgendaSnapshot?,
        palette: CalendarPalette,
        onToday: @escaping () -> Void,
    ) -> some View {
        VStack(alignment: .leading, spacing: CalendarMetrics.sectionGap) {
            // The focusable shell outlives month changes so keyboard control
            // survives the grid being rebuilt for the new month.
            ZStack {
                CalendarMonthGrid(
                    cells: cells,
                    weekStart: weekStart,
                    selection: selection.date,
                    calendar: calendar,
                    events: agenda?.days ?? [:],
                    palette: palette,
                ) { date in
                    select(date)
                    gridFocused = true
                }
                .id(displayed)
                .transition(.opacity)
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
            .onKeyPress(keys: [.pageUp, .pageDown, .home]) { press in
                guard gridFocused else { return .ignored }
                switch press.key {
                case .pageUp: moveMonth(by: -1)
                case .pageDown: moveMonth(by: 1)
                case .home: onToday()
                default: return .ignored
                }
                return .handled
            }
            .simultaneousGesture(monthSwipe)

            CalendarDayCard(
                date: selection.date,
                today: today,
                calendar: calendar,
                showLunar: showLunar,
                holiday: holiday,
                events: agenda?.events(on: selection.date),
                status: eventStore.status,
                isRequestingAccess: eventStore.isRequestingAccess,
                isPopoverOpen: eventStore.isPopoverOpen,
                palette: palette,
                showsAllEvents: $showsAllEvents,
                onRequestAccess: eventStore.requestAccess,
                onOpenSettings: openCalendarPrivacySettings,
            )

            if !holidaySync.hasData(for: displayed.year) {
                missingMonthData(palette)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: displayed)
    }

    /// A horizontal drag pages the month; vertical drags stay with the scroller.
    private var monthSwipe: some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { value in
                let horizontal = abs(value.translation.width)
                guard horizontal > 60, horizontal > abs(value.translation.height) * 1.5 else { return }
                moveMonth(by: value.translation.width < 0 ? 1 : -1)
            }
    }

    // MARK: - Holidays and shifted workdays

    private func holidayHeader(_ palette: CalendarPalette) -> some View {
        HStack(spacing: CalendarMetrics.gap) {
            navigationButton("chevron.left", label: "返回月历", palette: palette) { page = .month }
            Text("假期与调休")
                .font(CalendarTypography.heading)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Text("中国大陆")
                .font(CalendarTypography.metadata)
                .foregroundStyle(palette.secondary)
        }
    }

    private func missingMonthData(_ palette: CalendarPalette) -> some View {
        let year = displayed.year
        let isSyncing = holidaySync.status == .syncing && HolidaySync.requestedYears(containing: today, calendar: calendar).contains(year)
        let text = isSyncing ? "正在同步 \(year) 年假期数据…" : "\(year) 年假期数据暂缺"
        return Button {
            page = .holidays
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "info.circle").accessibilityHidden(true)
                Text(text)
                Spacer(minLength: 0)
                chevron(palette: palette)
            }
            .font(CalendarTypography.metadata)
            .foregroundStyle(palette.secondary)
            .padding(.horizontal, CalendarMetrics.plateInset)
            .frame(minHeight: CalendarMetrics.controlHeight)
        }
        .buttonStyle(CalendarControlStyle(palette: palette))
        .accessibilityHint("查看节假日数据状态")
    }

    // MARK: - Shared actions

    private func footer(holidays: Holidays.Snapshot, palette: CalendarPalette) -> some View {
        PanelFooter {
            if page == .holidays {
                PanelFooterLink(title: "数据来源") { openExternally(HolidaySync.sourceURL) }
                    .help("NateScarlet/holiday-cn")
            } else {
                holidayLink(holidays: holidays, palette: palette)
            }
        } actions: {
            PanelFooterLink(title: "系统日历", action: openCalendarApp)
                .fixedSize()
                .accessibilityLabel("打开系统日历")
        }
    }

    private func holidayLink(holidays: Holidays.Snapshot, palette: CalendarPalette) -> some View {
        let next = holidays.upcomingBlocks(from: today, limit: 1, calendar: calendar).first
        let timing = next.map { holiday in
            let delta = holiday.daysUntil(from: today, calendar: calendar)
            return delta > 0 ? "\(delta) 天后" : "假期中"
        }
        return Button {
            page = .holidays
        } label: {
            HStack(spacing: 5) {
                Text(next?.name ?? "假期与调休")
                    .font(CalendarTypography.action)
                    .lineLimit(1)
                if let timing {
                    Text(timing)
                        .font(CalendarTypography.metadata)
                        .foregroundStyle(palette.secondary)
                        .fixedSize()
                }
                chevron(palette: palette)
            }
            .padding(.horizontal, 4)
            .frame(minHeight: CalendarMetrics.controlHeight)
        }
        .buttonStyle(CalendarControlStyle(palette: palette))
        .help("假期与调休")
        .accessibilityLabel("假期与调休")
        .accessibilityValue([next?.name, timing].compactMap(\.self).joined(separator: "，"))
    }

    private func chevron(_ symbol: String = "chevron.right", palette: CalendarPalette) -> some View {
        Image(systemName: symbol)
            .font(CalendarTypography.chevron)
            .foregroundStyle(palette.secondary)
            .accessibilityHidden(true)
    }

    private func openCalendarApp() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal") {
            openExternally(url)
        }
    }

    private func openCalendarPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
            openExternally(url)
        }
    }

    private func openExternally(_ url: URL) {
        guard NSWorkspace.shared.open(url) else { return }
        NotificationCenter.default.post(name: .statusItemPopoverCloseRequest, object: nil)
    }
}
