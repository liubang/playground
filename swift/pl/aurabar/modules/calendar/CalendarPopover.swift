import AppKit
import SwiftUI

/// The month grid and its selected day's agenda share the main page.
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
        let agendaInput = eventStore.isPopoverOpen && page != .holidays && eventStore.status == .fullAccess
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
            PopoverPanel(overflow: page == .holidays ? .native : .scrollOnly, backdrop: CalendarPalette.backdrop) {
                header(palette: palette, onToday: goToToday)
            } content: {
                switch page {
                case .month, .months:
                    monthPage(input: annotationInput, agenda: currentAgenda, palette: palette, onToday: goToToday)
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
                    if page == .holidays {
                        showsAllEvents = false
                    }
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
        .foregroundStyle(palette.panel.primary)
        .tint(palette.panel.accent)
        .environment(\.theme, palette.panelTheme)
        .environment(\.panelWidth, CalendarMetrics.width)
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
            CalendarMonthHeader(
                month: displayed,
                selectsToday: selection.date == today,
                palette: palette,
                onChooseMonth: { page = .months(displayed.year) },
                onToday: onToday,
                onMove: moveMonth,
            )
        case let .months(year):
            yearHeader(year: year, palette: palette, onToday: onToday)
        case .holidays:
            holidayHeader(palette)
        }
    }

    private func yearHeader(year: Int, palette: CalendarPalette, onToday: @escaping () -> Void) -> some View {
        CalendarPagingHeader(
            title: "\(year)年", isYearPicker: true, selectsToday: false, palette: palette,
            onTitle: { page = .month }, onToday: onToday, onMove: { page = .months(year + $0) },
        )
    }

    private func moveMonth(by delta: Int) {
        selection.show(displayed.shifted(by: delta), calendar: calendar)
    }

    private func monthPage(
        input: AnnotationInput,
        agenda: AgendaSnapshot?,
        palette: CalendarPalette,
        onToday: @escaping () -> Void,
    ) -> some View {
        CalendarMonthContent {
            Group {
                if case let .months(year) = page {
                    CalendarMonthPicker(
                        year: year,
                        displayed: displayed,
                        current: YearMonth.containing(today, calendar: calendar),
                        palette: palette,
                    ) { target in
                        selection.show(target, calendar: calendar)
                        page = .month
                    }
                } else {
                    monthGrid(cells: gridCells(for: input), events: agenda?.days ?? [:], palette: palette, onToday: onToday)
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            CalendarDayCard(
                date: selection.date,
                today: today,
                calendar: calendar,
                showLunar: showLunar,
                holiday: input.holidays.entry(for: selection.date, calendar: calendar),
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
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func monthGrid(
        cells: [DayCellData],
        events: [Date: [CalendarEvent]],
        palette: CalendarPalette,
        onToday: @escaping () -> Void,
    ) -> some View {
        // Keep keyboard focus on the shell when the grid changes months.
        ZStack {
            CalendarMonthGrid(cells: cells, weekStart: weekStart, selection: selection.date,
                              calendar: calendar, events: events, palette: palette)
            { date in
                select(date)
                gridFocused = true
            }
            .id(displayed)
            .transition(.opacity)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: displayed)
        .focusable()
        .focused($gridFocused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]) { press in
            guard gridFocused else { return .ignored }
            let days = switch press.key {
            case .leftArrow: -1
            case .rightArrow: 1
            case .upArrow: -CalendarModel.daysPerWeek
            case .downArrow: CalendarModel.daysPerWeek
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
            CalendarNavigationButton(symbol: "arrow.left", title: "返回月历", palette: palette) { page = .month }
            Text("假期与调休")
                .font(CalendarTypography.heading)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Text("中国大陆")
                .font(CalendarTypography.metadata)
                .foregroundStyle(palette.panel.secondary)
        }
        .frame(minHeight: CalendarMetrics.controlHeight)
    }

    private func missingMonthData(_ palette: CalendarPalette) -> some View {
        let year = displayed.year
        let isSyncing = holidaySync.status == .syncing && HolidaySync.requestedYears(containing: today, calendar: calendar).contains(year)
        let text = isSyncing ? "正在同步 \(year) 年假期数据…" : "\(year) 年假期数据暂缺"
        return Button {
            page = .holidays
        } label: {
            HStack(spacing: CalendarMetrics.gap) {
                Image(systemName: "info.circle").accessibilityHidden(true)
                Text(text)
                Spacer(minLength: 0)
                CalendarChevron(palette: palette)
            }
            .font(CalendarTypography.metadata)
            .foregroundStyle(palette.panel.secondary)
            .padding(.horizontal, CalendarMetrics.cardInset)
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
                CalendarHolidayLink(
                    next: holidays.upcomingBlocks(from: today, limit: 1, calendar: calendar).first,
                    today: today,
                    calendar: calendar,
                    palette: palette,
                ) { page = .holidays }
            }
        } actions: {
            PanelFooterLink(title: "系统日历", action: openCalendarApp)
                .fixedSize()
                .accessibilityLabel("打开系统日历")
        }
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

/// Give the agenda the space left by the fixed calendar grid and any notice.
struct CalendarMonthContent<Content: View>: View {
    @Environment(\.panelContentHeightBudget) private var heightBudget
    @ViewBuilder let content: Content

    var body: some View {
        CalendarMonthViewport(heightBudget: heightBudget) {
            VStack(alignment: .leading, spacing: CalendarMetrics.sectionGap) { content }
        }
    }
}

private struct CalendarMonthViewport: Layout {
    let heightBudget: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        guard let page = subviews.first else { return .zero }
        return fit(page, width: proposal.width).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        guard let page = subviews.first else { return }
        page.place(at: bounds.origin, anchor: .topLeading, proposal: fit(page, width: proposal.width).proposal)
    }

    private func fit(_ page: LayoutSubview, width: CGFloat?) -> (proposal: ProposedViewSize, size: CGSize) {
        let bounded = ProposedViewSize(width: width, height: heightBudget)
        let size = page.sizeThatFits(bounded)
        // If even the fixed content and one event row cannot fit, let the
        // panel scroll the whole page instead of nesting two active scrollers.
        guard let heightBudget, size.height > heightBudget + 0.5 else { return (bounded, size) }
        let unbounded = ProposedViewSize(width: width, height: nil)
        return (unbounded, page.sizeThatFits(unbounded))
    }
}

struct CalendarMonthHeader: View {
    let month: YearMonth
    let selectsToday: Bool
    let palette: CalendarPalette
    let onChooseMonth: () -> Void
    let onToday: () -> Void
    let onMove: (Int) -> Void

    var body: some View {
        CalendarPagingHeader(title: month.title, isYearPicker: false, selectsToday: selectsToday, palette: palette,
                             onTitle: onChooseMonth, onToday: onToday, onMove: onMove)
    }
}

/// The title toggles the year picker and stays centered as the today action appears.
private struct CalendarPagingHeader: View {
    let title: String
    let isYearPicker: Bool
    let selectsToday: Bool
    let palette: CalendarPalette
    let onTitle: () -> Void
    let onToday: () -> Void
    let onMove: (Int) -> Void

    var body: some View {
        let titleAction = isYearPicker ? "返回月历" : "选择年月"
        ZStack {
            HStack(spacing: 2) {
                CalendarNavigationButton(symbol: "chevron.left", title: isYearPicker ? "上一年" : "上个月", palette: palette) { onMove(-1) }
                Spacer(minLength: 0)
                CalendarTodayButton(palette: palette, isCurrent: selectsToday, action: onToday)
                CalendarNavigationButton(symbol: "chevron.right", title: isYearPicker ? "下一年" : "下个月", palette: palette) { onMove(1) }
            }
            Button(action: onTitle) {
                HStack(spacing: 5) {
                    Text(verbatim: title)
                        .font(CalendarTypography.heading)
                        .foregroundStyle(isYearPicker ? palette.panel.accent : palette.panel.primary)
                    CalendarChevron(symbol: isYearPicker ? "chevron.up" : "chevron.down", palette: palette)
                }
                .padding(.horizontal, CalendarMetrics.gap)
                .frame(height: CalendarMetrics.controlHeight)
            }
            .buttonStyle(CalendarControlStyle(palette: palette))
            .help(titleAction)
            .accessibilityLabel(titleAction)
            .accessibilityValue(title)
            .accessibilityAddTraits(.isHeader)
        }
    }
}

private struct CalendarNavigationButton: View {
    let symbol: String
    let title: String
    let palette: CalendarPalette
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(CalendarTypography.chevron)
                .foregroundStyle(palette.panel.secondary)
                .frame(width: CalendarMetrics.controlHeight, height: CalendarMetrics.controlHeight)
        }
        .buttonStyle(CalendarControlStyle(palette: palette))
        .help(title)
        .accessibilityLabel(title)
    }
}

private struct CalendarTodayButton: View {
    let palette: CalendarPalette
    var isCurrent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.uturn.backward")
                .font(CalendarTypography.chevron)
                .foregroundStyle(palette.panel.accent)
                .frame(width: CalendarMetrics.controlHeight, height: CalendarMetrics.controlHeight)
        }
        .buttonStyle(CalendarControlStyle(palette: palette))
        .help("回到今天")
        .accessibilityLabel("回到今天")
        .accessibilityHidden(isCurrent)
        .disabled(isCurrent)
        .opacity(isCurrent ? 0 : 1)
    }
}

struct CalendarHolidayLink: View {
    let next: Holidays.HolidayBlock?
    let today: Date
    let calendar: Calendar
    let palette: CalendarPalette
    let action: () -> Void

    var body: some View {
        let timing = next.map { holiday in
            let delta = holiday.daysUntil(from: today, calendar: calendar)
            return delta > 0 ? "\(delta) 天后" : "假期中"
        }
        return Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "calendar.badge.clock")
                    .font(CalendarTypography.chevron)
                    .foregroundStyle(palette.panel.secondary)
                    .accessibilityHidden(true)
                Text(next?.name ?? "假期与调休")
                    .font(CalendarTypography.action)
                    .foregroundStyle(next == nil ? palette.panel.primary : palette.panel.rest)
                    .lineLimit(1)
                if let timing {
                    Text(timing)
                        .font(CalendarTypography.metadata)
                        .foregroundStyle(palette.panel.secondary)
                        .fixedSize()
                }
                CalendarChevron(palette: palette)
            }
            .padding(.horizontal, 4)
            .frame(minHeight: CalendarMetrics.controlHeight)
        }
        .buttonStyle(CalendarControlStyle(palette: palette))
        .help("假期与调休")
        .accessibilityLabel("假期与调休")
        .accessibilityValue([next?.name, timing].compactMap(\.self).joined(separator: "，"))
    }
}
