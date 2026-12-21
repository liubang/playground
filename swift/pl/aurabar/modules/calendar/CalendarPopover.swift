import AppKit
import SwiftUI

/// The month grid, selected day's agenda card, and upcoming holiday countdown card share
/// the main page. The header opens the year index; the holiday card opens the holiday page.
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
                    monthPage(
                        input: annotationInput,
                        holidays: holidays,
                        agenda: currentAgenda,
                        palette: palette,
                        onToday: goToToday,
                    )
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
                referenceDate: selection.date,
                showLunar: showLunar,
                calendar: calendar,
                selectsToday: selection.date == today,
                palette: palette,
                onChooseMonth: { page = .months(displayed.year) },
                onToday: onToday,
                onMove: moveMonth,
            )
        case let .months(year):
            CalendarYearPickerHeader(
                year: year,
                selectsToday: false,
                palette: palette,
                onClose: { page = .month },
                onToday: onToday,
                onMove: { page = .months(year + $0) },
            )
        case .holidays:
            holidayHeader(palette)
        }
    }

    private func moveMonth(by delta: Int) {
        selection.show(displayed.shifted(by: delta), calendar: calendar)
    }

    private func monthPage(
        input: AnnotationInput,
        holidays: Holidays.Snapshot,
        agenda: AgendaSnapshot?,
        palette: CalendarPalette,
        onToday: @escaping () -> Void,
    ) -> some View {
        let nextHoliday = holidays.upcomingBlocks(from: today, limit: 1, calendar: calendar).first
        let hasShift = nextHoliday.map { block in
            holidays.upcomingWorkdays(from: today, for: block, calendar: calendar)
                .contains { $0.belongs(to: block) }
        } ?? false

        return CalendarMonthContent {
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

            if let nextHoliday {
                CalendarHolidayCard(
                    holiday: nextHoliday,
                    hasMakeupWorkday: hasShift,
                    today: today,
                    calendar: calendar,
                    palette: palette,
                ) {
                    page = .holidays
                }
                .fixedSize(horizontal: false, vertical: true)
            } else if !holidaySync.hasData(for: displayed.year) {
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
            Button {
                page = .month
            } label: {
                Image(systemName: "arrow.left")
                    .font(CalendarTypography.chevron)
                    .foregroundStyle(palette.panel.secondary)
                    .frame(width: CalendarMetrics.controlHeight, height: CalendarMetrics.controlHeight)
            }
            .buttonStyle(CalendarControlStyle(palette: palette))
            .help("返回月历")
            .accessibilityLabel("返回月历")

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
            .foregroundStyle(palette.summary.secondary)
            .padding(.horizontal, CalendarMetrics.cardInset)
            .frame(minHeight: 34)
        }
        .buttonStyle(CalendarControlStyle(palette: palette, appearance: .summary, radius: CalendarMetrics.cardRadius))
        .accessibilityHint("查看节假日数据状态")
    }

    // MARK: - Footer

    private func footer(holidays: Holidays.Snapshot, palette: CalendarPalette) -> some View {
        let hasUpcomingCard = page != .holidays && !holidays.upcomingBlocks(from: today, limit: 1, calendar: calendar).isEmpty
        return PanelFooter {
            if page == .holidays {
                PanelFooterLink(title: "数据来源") { openExternally(HolidaySync.sourceURL) }
                    .help("NateScarlet/holiday-cn")
            } else {
                Button(action: openCalendarApp) {
                    HStack(spacing: 5) {
                        Image(systemName: "calendar")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.panel.aqua)
                            .accessibilityHidden(true)
                        Text("系统日历")
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .opacity(0.65)
                            .accessibilityHidden(true)
                    }
                    .font(PanelTypography.caption.weight(.medium))
                    .foregroundStyle(palette.panel.secondary)
                    .frame(minHeight: 22)
                }
                .buttonStyle(.hoverablePlain)
                .accessibilityLabel("打开系统日历")
            }
        } actions: {
            if page != .holidays, !hasUpcomingCard {
                PanelFooterLink(title: "假期与调休", symbol: "chevron.right") {
                    page = .holidays
                }
                .fixedSize()
            }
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

/// Give the agenda the space left by the fixed calendar grid and holiday card.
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
        guard let heightBudget, size.height > heightBudget + 0.5 else { return (bounded, size) }
        let unbounded = ProposedViewSize(width: width, height: nil)
        return (unbounded, page.sizeThatFits(unbounded))
    }
}

// MARK: - Editorial Header & Unified Segmented Capsule

struct CalendarMonthHeader: View {
    let month: YearMonth
    var referenceDate: Date?
    var showLunar = true
    var calendar: Calendar = CalendarModel.calendar
    let selectsToday: Bool
    let palette: CalendarPalette
    let onChooseMonth: () -> Void
    let onToday: () -> Void
    let onMove: (Int) -> Void

    var body: some View {
        let sampleDate = referenceDate ?? month.firstDay(in: calendar) ?? .now
        let subtitle = Lunar.headerSubtitle(for: sampleDate, showLunar: showLunar, calendar: calendar)

        HStack(alignment: .center, spacing: 8) {
            Button(action: onChooseMonth) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(verbatim: String(month.year))
                            .font(CalendarTypography.yearHeading)
                            .foregroundStyle(palette.panel.secondary)
                        Text(verbatim: "\(month.month)月")
                            .font(CalendarTypography.monthHeading)
                            .foregroundStyle(palette.panel.primary)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.panel.secondary)
                            .padding(.leading, 1)
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: subtitle)
                        .font(CalendarTypography.headerCaption)
                        .foregroundStyle(palette.panel.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
            }
            .buttonStyle(CalendarControlStyle(palette: palette, radius: 9))
            .help("选择年月")
            .accessibilityLabel("选择年月")
            .accessibilityValue("\(month.title)，\(subtitle)")
            .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 4)

            CalendarNavigationCapsule(
                previousTitle: "上个月",
                nextTitle: "下个月",
                selectsToday: selectsToday,
                palette: palette,
                onToday: onToday,
                onMove: onMove,
            )
        }
    }
}

private struct CalendarYearPickerHeader: View {
    let year: Int
    let selectsToday: Bool
    let palette: CalendarPalette
    let onClose: () -> Void
    let onToday: () -> Void
    let onMove: (Int) -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Button(action: onClose) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(verbatim: "\(year)年")
                        .font(CalendarTypography.monthHeading)
                        .foregroundStyle(palette.panel.accent)
                    Image(systemName: "chevron.up")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.panel.secondary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            .buttonStyle(CalendarControlStyle(palette: palette, radius: 9))
            .help("返回月历")
            .accessibilityLabel("返回月历")
            .accessibilityValue("\(year)年")
            .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 4)

            CalendarNavigationCapsule(
                previousTitle: "上一年",
                nextTitle: "下一年",
                selectsToday: selectsToday,
                palette: palette,
                onToday: onToday,
                onMove: onMove,
            )
        }
    }
}

private struct CalendarNavigationCapsule: View {
    let previousTitle: String
    let nextTitle: String
    let selectsToday: Bool
    let palette: CalendarPalette
    let onToday: () -> Void
    let onMove: (Int) -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9)
        HStack(spacing: 1) {
            Button { onMove(-1) } label: {
                Image(systemName: "chevron.left")
                    .font(CalendarTypography.chevron)
                    .foregroundStyle(palette.panel.secondary)
                    .frame(width: 26, height: 24)
            }
            .buttonStyle(CalendarControlStyle(palette: palette, radius: 7))
            .help(previousTitle)
            .accessibilityLabel(previousTitle)

            Rectangle()
                .fill(palette.rule.opacity(0.75))
                .frame(width: 1, height: 13)
                .accessibilityHidden(true)

            Button(action: onToday) {
                Text("今天")
                    .font(CalendarTypography.action)
                    .foregroundStyle(selectsToday ? palette.panel.secondary.opacity(0.52) : palette.panel.accent)
                    .padding(.horizontal, 9)
                    .frame(height: 24)
                    .background(
                        selectsToday ? Color.clear : palette.liveRowFill,
                        in: RoundedRectangle(cornerRadius: 7),
                    )
            }
            .buttonStyle(.plain)
            .disabled(selectsToday)
            .help("回到今天")
            .accessibilityLabel("回到今天")

            Rectangle()
                .fill(palette.rule.opacity(0.75))
                .frame(width: 1, height: 13)
                .accessibilityHidden(true)

            Button { onMove(1) } label: {
                Image(systemName: "chevron.right")
                    .font(CalendarTypography.chevron)
                    .foregroundStyle(palette.panel.secondary)
                    .frame(width: 26, height: 24)
            }
            .buttonStyle(CalendarControlStyle(palette: palette, radius: 7))
            .help(nextTitle)
            .accessibilityLabel(nextTitle)
        }
        .padding(2)
        .background(palette.capsuleFill, in: shape)
        .overlay {
            shape.strokeBorder(palette.rule, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Dedicated Holiday Countdown Card & Footer Fallback Link

struct CalendarHolidayCard: View {
    let holiday: Holidays.HolidayBlock
    var hasMakeupWorkday = false
    let today: Date
    let calendar: Calendar
    let palette: CalendarPalette
    let action: () -> Void

    var body: some View {
        let delta = holiday.daysUntil(from: today, calendar: calendar)
        let upcoming = delta > 0
        let duration = holiday.days(in: calendar)
        let dates = holiday.dateRangeLabel(relativeTo: today, calendar: calendar)
        let progress = upcoming ? max(0.14, min(0.92, 1.0 - Double(min(delta, 45)) / 48.0)) : 1.0
        let tagTitle = hasMakeupWorkday ? "需调休" : "免调休"
        let tagFill = hasMakeupWorkday ? palette.allDayFill : palette.liveRowFill
        let tagBorder = hasMakeupWorkday ? palette.allDayBorder : palette.liveRowBorder
        let tagInk = hasMakeupWorkday ? palette.summary.lunarMonth : palette.summary.accent

        return Button(action: action) {
            HStack(spacing: 10) {
                // Radial Countdown Ring + Sparkle Glyph
                ZStack {
                    Circle()
                        .stroke(palette.rowBorder, lineWidth: 2.3)
                    Circle()
                        .trim(from: 0, to: progress)
                        .stroke(palette.summary.accent, style: StrokeStyle(lineWidth: 2.3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Image(systemName: "sparkles")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.summary.lunarMonth)
                }
                .frame(width: 30, height: 30)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(holiday.name)
                            .font(CalendarTypography.dateTitle)
                            .foregroundStyle(palette.summary.primary)
                            .lineLimit(1)
                        Text(tagTitle)
                            .font(CalendarTypography.pill)
                            .foregroundStyle(tagInk)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1)
                            .background(tagFill, in: RoundedRectangle(cornerRadius: 4.5))
                            .overlay {
                                RoundedRectangle(cornerRadius: 4.5)
                                    .strokeBorder(tagBorder, lineWidth: 0.6)
                                    .allowsHitTesting(false)
                            }
                            .fixedSize()
                    }
                    Text("\(dates) · 连休 \(duration) 天")
                        .font(CalendarTypography.metadata)
                        .foregroundStyle(palette.summary.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Rectangle()
                    .fill(palette.rule.opacity(0.75))
                    .frame(width: 1, height: 26)
                    .accessibilityHidden(true)

                VStack(alignment: .trailing, spacing: 1) {
                    if upcoming {
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text(verbatim: String(delta))
                                .font(CalendarTypography.countdownNumber)
                                .foregroundStyle(palette.summary.accent)
                            Text("天")
                                .font(CalendarTypography.metadata)
                                .foregroundStyle(palette.summary.secondary)
                        }
                        Text("倒计时")
                            .font(.system(size: 9.5))
                            .foregroundStyle(palette.summary.secondary)
                    } else {
                        Text("第 \(1 - delta) 天")
                            .font(CalendarTypography.action)
                            .foregroundStyle(palette.summary.accent)
                        Text("假期中")
                            .font(.system(size: 9.5))
                            .foregroundStyle(palette.summary.secondary)
                    }
                }
                .fixedSize()
            }
            .padding(.horizontal, CalendarMetrics.cardInset)
            .padding(.vertical, 6.5)
        }
        .buttonStyle(CalendarControlStyle(palette: palette, appearance: .summary, radius: CalendarMetrics.cardRadius))
        .help("查看假期与调休安排")
        .accessibilityLabel("\(holiday.name)，\(tagTitle)，\(upcoming ? "还有 \(delta) 天" : "假期第 \(1 - delta) 天")，\(dates)，连休 \(duration) 天")
        .accessibilityHint("打开假期与调休详情")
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
                Image(systemName: "sparkles")
                    .font(CalendarTypography.chevron)
                    .foregroundStyle(palette.panel.lunarMonth)
                    .accessibilityHidden(true)
                Text(next?.name ?? "假期与调休")
                    .font(CalendarTypography.action)
                    .foregroundStyle(next == nil ? palette.panel.primary : palette.panel.accent)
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
