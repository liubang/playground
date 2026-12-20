import AppKit
@testable import AuraBar
import os
import SwiftUI
import XCTest

/// Pure calendar-logic tests: month grid math, day keys, solar terms,
/// lunar text, the embedded holiday table, agenda grouping, and palette
/// contrast. No EventKit daemon access.
final class CalendarLogicTests: XCTestCase {
    private let cal = CalendarModel.calendar

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        guard let date = cal.date(from: DateComponents(year: y, month: m, day: d)) else {
            XCTFail("invalid date \(y)-\(m)-\(d)")
            return Date()
        }
        return date
    }

    private func nextHoliday(from date: Date) -> Holidays.HolidayBlock? {
        Holidays.embedded.upcomingBlocks(from: date, limit: 1, calendar: cal).first
    }

    // MARK: - YearMonth

    func testYearMonthShiftedAcrossYears() {
        XCTAssertEqual(YearMonth(year: 2026, month: 1).shifted(by: -1), YearMonth(year: 2025, month: 12))
        XCTAssertEqual(YearMonth(year: 2025, month: 12).shifted(by: 1), YearMonth(year: 2026, month: 1))
        XCTAssertEqual(YearMonth(year: 2026, month: 6).shifted(by: -6), YearMonth(year: 2025, month: 12))
        XCTAssertEqual(YearMonth(year: 2026, month: 6).shifted(by: 7), YearMonth(year: 2027, month: 1))
    }

    func testMonthNavigationKeepsPreferredDayAfterClamping() {
        var selection = CalendarSelection(date: date(2024, 1, 31))
        selection.show(.init(year: 2024, month: 2))
        XCTAssertEqual(selection.date, date(2024, 2, 29))
        selection.show(.init(year: 2024, month: 3))
        XCTAssertEqual(selection.date, date(2024, 3, 31))
        selection.select(date(2024, 3, 8))
        selection.show(.init(year: 2025, month: 2))
        XCTAssertEqual(selection.date, date(2025, 2, 8))
    }

    func testMonthNavigationKeepsTheIntendedDayAcrossMidnightDST() throws {
        var calendar = cal
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Sao_Paulo"))
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2018, month: 10, day: 4, hour: 14)))
        var selection = CalendarSelection(date: start, calendar: calendar)
        selection.show(.init(year: 2018, month: 11), calendar: calendar)
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2018, month: 11, day: 4, hour: 12)))
        XCTAssertEqual(selection.date, calendar.startOfDay(for: noon))
    }

    // MARK: - monthGrid

    func testMonthGridShowsOnlyTheWeeksNeededToCoverTheMonth() throws {
        let cases: [(YearMonth, WeekStart, Int)] = [
            (.init(year: 2026, month: 2), .sunday, 28),
            (.init(year: 2021, month: 2), .monday, 28),
            (.init(year: 2026, month: 2), .monday, 35),
            (.init(year: 2026, month: 5), .sunday, 42),
            (.init(year: 2026, month: 11), .monday, 42),
        ]
        for (month, weekStart, count) in cases {
            let grid = CalendarModel.monthGrid(month, weekStart: weekStart)
            XCTAssertEqual(grid.count, count, month.title)
            let first = try XCTUnwrap(grid.first).date
            XCTAssertEqual(cal.component(.weekday, from: first), weekStart.rawValue)
            XCTAssertTrue(grid.prefix(7).contains(where: \.isInDisplayedMonth))
            XCTAssertTrue(grid.suffix(7).contains(where: \.isInDisplayedMonth))
            for (a, b) in zip(grid, grid.dropFirst()) {
                XCTAssertEqual(b.date, cal.dateInterval(of: .day, for: a.date)?.end)
            }
        }
    }

    func testVisibleGridIntervalIncludesAdjacentDatesForBothWeekStarts() throws {
        let month = YearMonth(year: 2026, month: 12)
        let cases: [(WeekStart, Date, Date)] = [
            (.monday, date(2026, 11, 30), date(2027, 1, 4)),
            (.sunday, date(2026, 11, 29), date(2027, 1, 3)),
        ]
        for (weekStart, start, end) in cases {
            let interval = try XCTUnwrap(CalendarModel.monthGridInterval(month, weekStart: weekStart))
            XCTAssertEqual(interval.start, start)
            XCTAssertEqual(interval.end, end)
            let cells = CalendarModel.monthGrid(month, weekStart: weekStart)
            XCTAssertEqual(cells.count, 35)
            XCTAssertEqual(cells.first?.date, start)
            XCTAssertEqual(cells.last?.date, cal.date(byAdding: .day, value: -1, to: end))
        }
    }

    func testVisibleGridIntervalUsesCalendarDaysAroundDaylightSaving() throws {
        var calendar = cal
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let month = YearMonth(year: 2026, month: 3)
        let interval = try XCTUnwrap(CalendarModel.monthGridInterval(month, weekStart: .sunday, calendar: calendar))
        let cells = CalendarModel.monthGrid(month, weekStart: .sunday, calendar: calendar)
        XCTAssertEqual(interval.duration, 35 * 24 * 3600 - 3600)
        XCTAssertEqual(cells.count, 35)
        XCTAssertEqual(cells.first?.date, interval.start)
        let last = try XCTUnwrap(cells.last?.date)
        XCTAssertEqual(calendar.dateInterval(of: .day, for: last)?.end, interval.end)
    }

    func testGridAndAgendaShareDayBoundariesWhenLocalMidnightIsSkipped() throws {
        var calendar = cal
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Sao_Paulo"))
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2018, month: 11, day: 4, hour: 12)))
        let day = calendar.startOfDay(for: noon)
        XCTAssertEqual(calendar.component(.hour, from: day), 1)

        let month = YearMonth(year: 2018, month: 11)
        let interval = try XCTUnwrap(CalendarModel.monthGridInterval(month, weekStart: .sunday, calendar: calendar))
        let grid = CalendarModel.monthGrid(month, weekStart: .sunday, relativeTo: noon, calendar: calendar)
        XCTAssertEqual(grid.count, 35)
        XCTAssertEqual(grid.filter(\.isToday).map(\.date), [day])
        for (current, next) in zip(grid, grid.dropFirst()) {
            XCTAssertEqual(next.date, calendar.dateInterval(of: .day, for: current.date)?.end)
        }
        let agenda = EventStore.grouped([event("morning", start: day, end: noon)], in: interval, calendar: calendar)
        XCTAssertEqual(agenda[day]?.map(\.identifier), ["morning"])
    }

    func testMonthGridCoversTheWholeDisplayedMonthIncludingLeapDay() {
        for (year, days) in [(2026, 28), (2024, 29)] {
            let grid = CalendarModel.monthGrid(YearMonth(year: year, month: 2), weekStart: .monday)
            let inMonth = grid.filter(\.isInDisplayedMonth)
            XCTAssertEqual(inMonth.map(\.day), Array(1 ... days))
            XCTAssertEqual(inMonth.first?.date, date(year, 2, 1))
            XCTAssertEqual(inMonth.last?.date, date(year, 2, days))
        }
    }

    func testGridOnlyLabelsTheStartOfAHolidayRun() {
        let month = YearMonth(year: 2026, month: 10)
        let grid = CalendarModel.monthGrid(month, weekStart: .monday, relativeTo: date(2026, 10, 3))
        let cells = DayCellData.month(grid, showLunar: false, calendar: cal, holidays: Holidays.embedded)
        XCTAssertEqual(cells.filter(\.day.isToday).map(\.id), [date(2026, 10, 3)])
        XCTAssertEqual(cells.filter { $0.annotation == .festival("国庆节") }.map(\.id), [date(2026, 10, 1)])
        XCTAssertEqual(cells.filter { $0.holiday?.kind == .rest }.count, 7)
        XCTAssertNil(cells.first { $0.id == date(2026, 10, 3) }?.annotation)
        XCTAssertEqual(cells.first { $0.id == date(2026, 10, 10) }?.holiday?.kind, .work)
    }

    func testAdjacentMonthCellsKeepHolidayBadgesWithoutAnnotations() {
        let cases: [(YearMonth, WeekStart, Date, Date)] = [
            (.init(year: 2025, month: 2), .sunday, date(2025, 1, 28), date(2025, 1, 26)),
            (.init(year: 2025, month: 12), .monday, date(2026, 1, 1), date(2026, 1, 4)),
        ]
        for (month, weekStart, rest, work) in cases {
            let grid = CalendarModel.monthGrid(month, weekStart: weekStart)
            let adjacent = DayCellData.month(grid, showLunar: true, calendar: cal, holidays: Holidays.embedded).filter { !$0.day.isInDisplayedMonth }
            XCTAssertTrue(adjacent.allSatisfy { $0.annotation == nil })
            XCTAssertEqual(adjacent.first { $0.id == rest }?.holiday?.kind, .rest)
            XCTAssertEqual(adjacent.first { $0.id == work }?.holiday?.kind, .work)
        }
    }

    func testLunarToggleKeepsHolidayBadgesAndControlsSolarTerms() {
        let grid = CalendarModel.monthGrid(.init(year: 2026, month: 2), weekStart: .sunday)
        let visible = DayCellData.month(grid, showLunar: true, calendar: cal, holidays: Holidays.embedded)
        let hidden = DayCellData.month(grid, showLunar: false, calendar: cal, holidays: Holidays.embedded)
        let termDay = date(2026, 2, 4)
        XCTAssertEqual(visible.first { $0.id == termDay }?.annotation, .solarTerm("立春"))
        XCTAssertNil(hidden.first { $0.id == termDay }?.annotation)
        XCTAssertEqual(visible.map(\.holiday), hidden.map(\.holiday))
    }

    func testEventDotsStayOnTheTileCenterlineWithATodayRingAndHolidayAnnotation() async throws {
        let newYear = date(2026, 1, 1)
        let grid = CalendarModel.monthGrid(.init(year: 2026, month: 1), weekStart: .monday, relativeTo: newYear)
        let cell = try XCTUnwrap(DayCellData.month(grid, showLunar: true, calendar: cal, holidays: Holidays.embedded).first { $0.id == newYear })
        XCTAssertEqual(cell.annotation, .festival("元旦"))
        XCTAssertEqual(cell.holiday?.kind, .rest)

        try await MainActor.run {
            let theme = Theme.auraLight
            let palette = CalendarPalette(theme: theme)
            for width in [42.0, 46.0] {
                for selected in [false, true] {
                    @MainActor func bitmap(eventCount: Int) throws -> NSBitmapImageRep {
                        let view = DayCell(data: cell, isSelected: selected, eventCount: eventCount, calendar: cal, palette: palette) {}
                            .frame(width: width)
                            .background(theme.background)
                        let renderer = ImageRenderer(content: view)
                        renderer.scale = 2
                        return try NSBitmapImageRep(cgImage: XCTUnwrap(renderer.cgImage))
                    }

                    let withoutDots = try bitmap(eventCount: 0)
                    let centerX = CGFloat(withoutDots.pixelsWide) / 2
                    for count in [1, 3] {
                        let withDots = try bitmap(eventCount: count)
                        var changed: [CGFloat] = []
                        for y in 0 ..< withDots.pixelsHigh {
                            for x in 0 ..< withDots.pixelsWide where withDots.colorAt(x: x, y: y) != withoutDots.colorAt(x: x, y: y) {
                                changed.append(CGFloat(x) + 0.5)
                            }
                        }
                        XCTAssertFalse(changed.isEmpty, "The event marker must remain visible under the date number")
                        let centroid = changed.reduce(0, +) / CGFloat(changed.count)
                        XCTAssertLessThan(abs(centroid - centerX), 1.5)
                        let spread = try XCTUnwrap(changed.max()) - XCTUnwrap(changed.min())
                        // One dot stays narrow; three dots widen the marker without leaving the centerline.
                        XCTAssertTrue(count == 1 ? spread < 12 : spread > 20, "unexpected marker width \(spread) for \(count) dots")
                    }
                }
            }
        }
    }

    func testSixWeekMonthAndBusyAgendaFitThePopoverInBothAppearances() async throws {
        let calendar = CalendarModel.calendar(in: .gmt)
        let today = try XCTUnwrap(CalendarModel.date(forDayKey: 20_240_913, calendar: calendar))
        let selected = try XCTUnwrap(CalendarModel.date(forDayKey: 20_240_914, calendar: calendar))
        let month = YearMonth.containing(selected, calendar: calendar)
        let holidays = Holidays.embedded
        let grid = CalendarModel.monthGrid(month, weekStart: .monday, relativeTo: today, calendar: calendar)
        XCTAssertEqual(grid.count, 42)
        let cells = DayCellData.month(grid, showLunar: true, calendar: calendar, holidays: holidays)
        let events = [
            CalendarEvent(identifier: "roster", title: "中秋假期值班表", calendarTitle: "团队", color: nil,
                          start: selected, end: selected.addingTimeInterval(24 * 3600), isAllDay: true),
            CalendarEvent(identifier: "review", title: "日历交互评审", calendarTitle: "工作", color: nil,
                          start: selected.addingTimeInterval(10 * 3600), end: selected.addingTimeInterval(11 * 3600), isAllDay: false),
            CalendarEvent(identifier: "pickup", title: "取月饼", calendarTitle: "个人", color: nil,
                          start: selected.addingTimeInterval(16 * 3600), end: selected.addingTimeInterval(16.5 * 3600), isAllDay: false),
        ]
        try await MainActor.run {
            for (appearance, theme) in [("light", Theme.light), ("dark", Theme.dark)] {
                let palette = CalendarPalette(theme: theme)
                let panel = PopoverPanel(flatBackdrop: true) {
                    Text(verbatim: month.title).font(CalendarTypography.heading)
                } content: {
                    CalendarMonthGrid(cells: cells, weekStart: .monday, selection: selected, calendar: calendar,
                                      events: [selected: events], palette: palette) { _ in }
                    CalendarDayCard(date: selected, today: today, calendar: calendar, showLunar: true,
                                    holiday: holidays.entry(for: selected, calendar: calendar), events: events, status: .fullAccess,
                                    isRequestingAccess: false, isPopoverOpen: false, palette: palette, showsAllEvents: .constant(false),
                                    onRequestAccess: {}, onOpenSettings: {})
                } footer: {
                    Text("中秋节 · 2 天后").font(CalendarTypography.metadata).frame(maxWidth: .infinity, alignment: .leading)
                }
                .foregroundStyle(palette.primary)
                .environment(\.theme, theme)
                .environment(\.colorScheme, theme.isDark ? .dark : .light)
                .environment(\.panelSurface, .solid)
                .environment(\.panelHeightBudget, nil)
                let renderer = ImageRenderer(content: panel)
                renderer.scale = 2
                let image = try XCTUnwrap(renderer.cgImage)
                XCTAssertEqual(image.width, Int(PanelMetrics.width * renderer.scale))
                XCTAssertLessThan(image.height, Int(PanelMetrics.maximumHeight * renderer.scale))
                XCTAssertGreaterThan(image.height, Int((6 * CalendarMetrics.dayHeight + 3 * CalendarMetrics.controlHeight) * renderer.scale))

                // Keep the rendered view available for visual review without starting AuraBar.
                if let output = ProcessInfo.processInfo.environment["TEST_UNDECLARED_OUTPUTS_DIR"] {
                    let file = URL(fileURLWithPath: output).appending(path: "calendar-\(appearance).png")
                    let data = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                    try data.write(to: file)
                }
            }
        }
    }

    // MARK: - Day keys

    func testDayKeyRoundTrip() {
        for (y, m, d) in [(2026, 9, 6), (2025, 12, 31), (2026, 1, 1), (2024, 2, 29)] {
            let key = CalendarModel.dayKey(for: date(y, m, d))
            XCTAssertEqual(key, y * 10000 + m * 100 + d)
            XCTAssertEqual(CalendarModel.date(forDayKey: key), date(y, m, d))
        }
    }

    func testDayKeyShiftedAcrossMonthAndYear() {
        XCTAssertEqual(CalendarModel.dayKeyShifted(from: 20_260_101, by: -1), 20_251_231)
        XCTAssertEqual(CalendarModel.dayKeyShifted(from: 20_251_231, by: 1), 20_260_101)
        XCTAssertEqual(CalendarModel.dayKeyShifted(from: 20_260_228, by: 1), 20_260_301)
        // 2024 is a leap year.
        XCTAssertEqual(CalendarModel.dayKeyShifted(from: 20_240_228, by: 1), 20_240_229)
    }

    func testDayKeysRejectDatesThatCannotBeRepresented() throws {
        let apia = try CalendarModel.calendar(in: XCTUnwrap(TimeZone(identifier: "Pacific/Apia")))
        XCTAssertFalse(CalendarModel.isValidDayKey(20_260_229))
        XCTAssertTrue(CalendarModel.isValidDayKey(20_240_229))
        XCTAssertNil(CalendarModel.date(forDayKey: 20_111_230, calendar: apia))
        XCTAssertEqual(CalendarModel.dayKeyShifted(from: 20_111_229, by: 1), 20_111_230)
        XCTAssertEqual(CalendarModel.dayKeyShifted(from: 20_111_230, by: 1), 20_111_231)
    }

    func testCivilDayDifferenceIgnoresDaylightSavingAndTimeOfDay() throws {
        let calendar = try CalendarModel.calendar(in: XCTUnwrap(TimeZone(identifier: "America/Sao_Paulo")))
        let start = try XCTUnwrap(CalendarModel.date(forDayKey: 20_181_104, calendar: calendar))
        let end = try XCTUnwrap(CalendarModel.date(forDayKey: 20_181_105, calendar: calendar))
        XCTAssertEqual(end.timeIntervalSince(start), 23 * 3600)
        XCTAssertEqual(CalendarModel.days(from: start, to: end, calendar: calendar), 1)
        XCTAssertEqual(CalendarModel.days(from: end, to: start, calendar: calendar), -1)
        XCTAssertEqual(CalendarModel.days(from: start, to: start.addingTimeInterval(3600), calendar: calendar), 0)
    }

    // MARK: - SolarTerms

    func testSolarTermLookup() {
        XCTAssertEqual(SolarTerms.term(for: date(2026, 2, 4)), "立春")
        XCTAssertNil(SolarTerms.term(for: date(2026, 2, 5)))
    }

    // MARK: - Lunar

    func testLunarDayTextAroundSpringFestival() {
        // 2025-01-29 is Chinese New Year — lunar 正月初一 shows the
        // month name; the day after is 初二.
        XCTAssertEqual(Lunar.dayText(for: date(2025, 1, 29), timeZone: cal.timeZone), "正月")
        XCTAssertEqual(Lunar.dayText(for: date(2025, 1, 30), timeZone: cal.timeZone), "初二")
    }

    func testLongLunarTextIncludesTheSolarTerm() {
        let from = date(2026, 2, 4)
        XCTAssertTrue(Lunar.longText(for: from, calendar: cal).hasSuffix(" · 立春"))
        XCTAssertNotEqual(Lunar.dayText(for: from, timeZone: cal.timeZone), "立春")
    }

    // MARK: - Holidays

    func testShiftedWeekendWorkdayUsesTheRegularDayClassification() throws {
        let grid = CalendarModel.monthGrid(.init(year: 2026, month: 10), weekStart: .monday, calendar: cal)
        let cells = DayCellData.month(grid, showLunar: false, calendar: cal, holidays: Holidays.embedded)
        let workday = try XCTUnwrap(cells.first { $0.id == date(2026, 10, 10) })
        XCTAssertTrue(workday.day.isWeekend)
        XCTAssertEqual(workday.holiday?.kind, .work)
        XCTAssertFalse(workday.isDayOff)
        XCTAssertEqual(cells.first { $0.id == date(2026, 10, 11) }?.isDayOff, true)
        XCTAssertEqual(cells.first { $0.id == date(2026, 10, 8) }?.isDayOff, false)
        XCTAssertEqual(cells.first { $0.id == date(2026, 10, 1) }?.isDayOff, true)
    }

    func testGridAndHolidayQueriesKeepTheirCapturedSnapshotAfterSync() throws {
        let embedded = Holidays.embedded
        let synced = Holidays.Snapshot(overrides: [20_261_010: .init(name: "补充假期", kind: .rest)])
        let day = date(2026, 10, 10)
        let grid = CalendarModel.monthGrid(.init(year: 2026, month: 10), weekStart: .monday, calendar: cal)
        for (snapshot, kind) in [(embedded, Holidays.Kind.work), (synced, .rest)] {
            for showLunar in [false, true] {
                let cells = DayCellData.month(grid, showLunar: showLunar, calendar: cal, holidays: snapshot)
                let cell = try XCTUnwrap(cells.first { $0.id == day })
                XCTAssertEqual(cell.holiday, snapshot.entry(for: day, calendar: cal))
                XCTAssertEqual(cell.holiday?.kind, kind)
                XCTAssertEqual(cell.isDayOff, kind == .rest)
            }
        }
        let before = date(2026, 10, 8)
        XCTAssertTrue(embedded.upcomingBlocks(from: before, limit: 1, calendar: cal).isEmpty)
        XCTAssertEqual(synced.upcomingBlocks(from: before, limit: 1, calendar: cal).map(\.start), [day])
        XCTAssertEqual(embedded.upcomingWorkdays(from: before, for: nil, calendar: cal).map(\.date), [day])
        XCTAssertTrue(synced.upcomingWorkdays(from: before, for: nil, calendar: cal).isEmpty)
    }

    func testHolidayEntry() {
        XCTAssertEqual(
            Holidays.embedded.entry(for: date(2026, 9, 25), calendar: cal),
            Holidays.Entry(name: "中秋节", kind: .rest),
        )
        XCTAssertEqual(
            Holidays.embedded.entry(for: date(2026, 9, 20), calendar: cal),
            Holidays.Entry(name: "国庆调休", kind: .work),
        )
        XCTAssertNil(Holidays.embedded.entry(for: date(2026, 9, 24), calendar: cal))
    }

    func testHolidayCrossYearBlock() {
        // 2026 元旦: 1.1–1.3 rest, 1.4 shifted workday; from late
        // December the countdown already points at 元旦.
        XCTAssertEqual(Holidays.embedded.entry(for: date(2026, 1, 3), calendar: cal)?.kind, .rest)
        XCTAssertEqual(Holidays.embedded.entry(for: date(2026, 1, 4), calendar: cal)?.kind, .work)
        XCTAssertEqual(
            nextHoliday(from: date(2025, 12, 30))?.name,
            "元旦",
        )
    }

    func testOngoingHolidayKeepsTheFullCrossYearBlock() throws {
        let day = date(2024, 1, 1)
        let block = try XCTUnwrap(nextHoliday(from: day))
        XCTAssertEqual(block.start, date(2023, 12, 30))
        XCTAssertEqual(block.end, day)
        XCTAssertEqual(block.days(in: cal), 3)
        XCTAssertEqual(block.daysUntil(from: day, calendar: cal), -2)
    }

    func testNextHolidayBeforeBlock() throws {
        // 2026-09-06 → next holiday is 中秋节, 9.25–9.27, 3 days.
        let block = try XCTUnwrap(nextHoliday(from: date(2026, 9, 6)))
        XCTAssertEqual(block.name, "中秋节")
        XCTAssertEqual(block.start, date(2026, 9, 25))
        XCTAssertEqual(block.end, date(2026, 9, 27))
        XCTAssertEqual(block.days(in: cal), 3)
    }

    func testNextHolidayInsideBlockReportsWholeBlock() throws {
        let block = try XCTUnwrap(nextHoliday(from: date(2026, 9, 26)))
        XCTAssertEqual(block.name, "中秋节")
        XCTAssertEqual(block.start, date(2026, 9, 25))
        XCTAssertEqual(block.end, date(2026, 9, 27))
        XCTAssertEqual(block.days(in: cal), 3)
    }

    func testUpcomingBlocksListHolidaysInChronologicalOrder() {
        let blocks = Holidays.embedded.upcomingBlocks(from: date(2026, 9, 6), limit: 3, calendar: cal)
        XCTAssertEqual(blocks.map(\.name), ["中秋节", "国庆节"])
        XCTAssertEqual(blocks.map(\.start), [date(2026, 9, 25), date(2026, 10, 1)])
        XCTAssertEqual(blocks.map { $0.days(in: cal) }, [3, 7])
        XCTAssertEqual(Holidays.embedded.upcomingBlocks(from: date(2026, 9, 6), limit: 1, calendar: cal).map(\.name), ["中秋节"])
        XCTAssertTrue(Holidays.embedded.upcomingBlocks(from: date(2026, 9, 6), limit: 0, calendar: cal).isEmpty)
    }

    func testUpcomingBlocksStartWithTheBlockTodayFallsInside() {
        let blocks = Holidays.embedded.upcomingBlocks(from: date(2026, 10, 3), limit: 1, calendar: cal)
        XCTAssertEqual(blocks.map(\.name), ["国庆节"])
        XCTAssertEqual(blocks.first?.start, date(2026, 10, 1))
        XCTAssertEqual(blocks.first?.end, date(2026, 10, 7))
    }

    func testUpcomingBlocksKeepSeparateRunsOfTheSameHolidayApart() {
        let holidays = Holidays.Snapshot(overrides: [
            20_270_101: Holidays.Entry(name: "元旦", kind: .rest),
            20_270_102: Holidays.Entry(name: "元旦", kind: .rest),
            20_270_104: Holidays.Entry(name: "元旦", kind: .rest),
        ])
        let blocks = holidays.upcomingBlocks(from: date(2026, 12, 20), limit: 2, calendar: cal)
        XCTAssertEqual(blocks.map(\.start), [date(2027, 1, 1), date(2027, 1, 4)])
        XCTAssertEqual(blocks.map { $0.days(in: cal) }, [2, 1])
    }

    func testHolidayDateRangeIncludesYearWhenLookingAheadOrCrossingNewYear() {
        let newYear = Holidays.HolidayBlock(name: "元旦", start: date(2027, 1, 1), end: date(2027, 1, 3))
        XCTAssertEqual(newYear.dateRangeLabel(relativeTo: date(2026, 12, 20), calendar: cal), "2027年1月1日–3日")
        XCTAssertEqual(newYear.dateRangeLabel(relativeTo: date(2027, 1, 2), calendar: cal), "1月1日–3日")

        let crossesYear = Holidays.HolidayBlock(name: "元旦", start: date(2026, 12, 31), end: date(2027, 1, 2))
        XCTAssertEqual(crossesYear.dateRangeLabel(relativeTo: date(2026, 12, 20), calendar: cal), "2026年12月31日–2027年1月2日")

        let crossesMonth = Holidays.HolidayBlock(name: "国庆节", start: date(2026, 9, 30), end: date(2026, 10, 6))
        XCTAssertEqual(crossesMonth.dateRangeLabel(relativeTo: date(2026, 9, 1), calendar: cal), "9月30日–10月6日")

        let singleDay = Holidays.HolidayBlock(name: "元旦", start: date(2027, 1, 1), end: date(2027, 1, 1))
        XCTAssertEqual(singleDay.dateRangeLabel(relativeTo: date(2026, 12, 20), calendar: cal), "2027年1月1日")
    }

    func testUpcomingWorkdaysIncludeHolidayShiftsBeforeAndAfterTheBreak() throws {
        let early = date(2026, 1, 30)
        XCTAssertTrue(Holidays.embedded.upcomingWorkdays(from: early, for: nextHoliday(from: early), calendar: cal).isEmpty)

        let lastDayBeforeTheHolidayWindow = date(2026, 1, 31)
        let before = date(2026, 2, 1)
        let holiday = try XCTUnwrap(nextHoliday(from: before))
        XCTAssertEqual(
            Holidays.embedded.upcomingWorkdays(from: lastDayBeforeTheHolidayWindow, for: holiday, calendar: cal).map(\.date),
            [date(2026, 2, 14)],
        )
        let workdays = Holidays.embedded.upcomingWorkdays(from: before, for: holiday, calendar: cal)
        XCTAssertEqual(workdays.map(\.date), [date(2026, 2, 14), date(2026, 2, 28)])
        XCTAssertTrue(workdays.allSatisfy { $0.belongs(to: holiday) })

        let firstShift = date(2026, 2, 14)
        XCTAssertEqual(Holidays.embedded.upcomingWorkdays(from: firstShift, for: holiday, calendar: cal).first?.date, firstShift)
        XCTAssertEqual(Holidays.embedded.upcomingWorkdays(from: date(2026, 2, 15), for: holiday, calendar: cal).map(\.date), [date(2026, 2, 28)])
    }

    func testNearbyShiftKeepsItsOwnHolidayInsteadOfTheNearestBreak() throws {
        let before = date(2026, 9, 15)
        let midAutumn = try XCTUnwrap(nextHoliday(from: before))
        let workdays = Holidays.embedded.upcomingWorkdays(from: before, for: midAutumn, calendar: cal)
        XCTAssertEqual(workdays, [.init(date: date(2026, 9, 20), holidayName: "国庆")])
        XCTAssertFalse(try XCTUnwrap(workdays.first).belongs(to: midAutumn))

        let afterNationalDay = date(2026, 10, 8)
        XCTAssertEqual(Holidays.embedded.upcomingWorkdays(from: afterNationalDay, for: nil, calendar: cal).map(\.date), [date(2026, 10, 10)])
    }

    func testIsStatutoryFestival() {
        XCTAssertTrue(Holidays.Entry(name: "中秋节", kind: .rest).isStatutoryFestival)
        XCTAssertTrue(Holidays.Entry(name: "元旦", kind: .rest).isStatutoryFestival)
        XCTAssertFalse(Holidays.Entry(name: "中秋调休", kind: .work).isStatutoryFestival)
        XCTAssertFalse(Holidays.Entry(name: "周末", kind: .rest).isStatutoryFestival)
    }

    // MARK: - EventStore.daysSpanned

    func testDaysSpannedSingleAllDayEvent() {
        // An all-day event "on Friday" ends Saturday 00:00 (exclusive).
        XCTAssertEqual(
            EventStore.daysSpanned(from: date(2026, 9, 4), to: date(2026, 9, 5)),
            [date(2026, 9, 4)],
        )
    }

    func testDaysSpannedMultiDayEvent() {
        XCTAssertEqual(
            EventStore.daysSpanned(from: date(2026, 9, 25), to: date(2026, 9, 28)),
            [date(2026, 9, 25), date(2026, 9, 26), date(2026, 9, 27)],
        )
    }

    func testDaysSpannedTimedEvent() throws {
        let start = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: 10)))
        let end = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: 11)))
        XCTAssertEqual(EventStore.daysSpanned(from: start, to: end), [date(2026, 9, 6)])
    }

    func testDaysSpannedOvernightTimedEvent() throws {
        let start = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: 23)))
        let end = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 9, day: 7, hour: 1)))
        XCTAssertEqual(EventStore.daysSpanned(from: start, to: end), [date(2026, 9, 6), date(2026, 9, 7)])
    }

    func testAgendaClipsLongEventsAndSharesTheSameDaysWithGridMarkers() throws {
        let first = date(2026, 10, 1)
        let second = date(2026, 10, 2)
        let month = try XCTUnwrap(cal.dateInterval(of: .month, for: first))
        let appointment = first.addingTimeInterval(2 * 3600)
        let agenda = EventStore.grouped([
            event("standup", start: appointment, end: appointment),
            event("previous", start: date(2026, 9, 30), end: first),
            event("vacation", start: date(2026, 9, 1), end: second, allDay: true),
            event("next", start: month.end, end: month.end),
        ], in: month)
        XCTAssertEqual(Set(agenda.keys), [first])
        XCTAssertEqual(agenda[first]?.map(\.identifier), ["vacation", "standup"])
    }

    func testAgendaGroupsBothAdjacentMonthsWithinTheVisibleGrid() throws {
        let interval = try XCTUnwrap(CalendarModel.monthGridInterval(.init(year: 2026, month: 12), weekStart: .monday))
        let newYear = date(2027, 1, 1)
        let agenda = EventStore.grouped([
            event("leading", start: interval.start, end: interval.start),
            event("midnight", start: date(2026, 12, 31), end: newYear),
            event("trailing", start: newYear, end: newYear),
            event("outside", start: interval.end, end: interval.end),
        ], in: interval)
        XCTAssertEqual(agenda[interval.start]?.map(\.identifier), ["leading"])
        XCTAssertEqual(agenda[newYear]?.map(\.identifier), ["trailing"])
        XCTAssertNil(agenda[interval.end])
    }

    func testTimingDescribesOnlyTheSelectedDay() {
        let first = date(2026, 9, 6)
        let middle = date(2026, 9, 7)
        let last = date(2026, 9, 8)
        let start = first.addingTimeInterval(23 * 3600)
        let end = last.addingTimeInterval(3600)
        let spanning = event("overnight", start: start, end: end)
        XCTAssertEqual(spanning.timing(on: first), .starts(start))
        XCTAssertEqual(spanning.timing(on: middle), .continues)
        XCTAssertEqual(spanning.timing(on: last), .ends(end))
        XCTAssertEqual(event("all-day", start: first, end: last, allDay: true).timing(on: middle), .allDay)
        XCTAssertEqual(event("instant", start: end, end: end).timing(on: last), .range(end, end))
    }

    func testEventEndingAtMidnightShowsItsEndOnThePreviousDayOnly() {
        let calendar = CalendarModel.calendar(in: .gmt)
        let midnight = Date(timeIntervalSince1970: 0)
        let start = midnight.addingTimeInterval(-3600)
        let day = calendar.startOfDay(for: start)
        let overnight = day.addingTimeInterval(-3600)
        XCTAssertEqual(event("meeting", start: start, end: midnight).timing(on: day, calendar: calendar), .range(start, midnight))
        XCTAssertEqual(event("overnight", start: overnight, end: midnight).timing(on: day, calendar: calendar), .ends(midnight))
        XCTAssertEqual(EventStore.daysSpanned(from: start, to: midnight, calendar: calendar), [day])
    }

    func testTodayAgendaKeepsNextInTheFirstTwoRowsEvenWithOverlaps() {
        let day = date(2026, 9, 6)
        func at(_ hour: Int) -> Date {
            day.addingTimeInterval(TimeInterval(hour * 3600))
        }
        let events = [
            event("all-day", start: day, end: date(2026, 9, 7), allDay: true),
            event("overnight", start: at(-1), end: at(13)),
            event("ended", start: at(8), end: at(12)),
            event("ongoing-1", start: at(9), end: at(14)),
            event("ongoing-2", start: at(10), end: at(14)),
            event("ongoing-3", start: at(11), end: at(14)),
            event("starts-now", start: at(12), end: at(13)),
            event("next", start: at(13), end: at(14)),
            event("later", start: at(15), end: at(16)),
        ]
        let rows = CalendarAgenda.rows(for: events, on: day, relativeTo: at(12))
        XCTAssertEqual(rows.map(\.event.identifier), [
            "overnight", "next", "ongoing-1", "ongoing-2", "ongoing-3", "starts-now", "later", "all-day", "ended",
        ])
        XCTAssertEqual(rows.map(\.state), [.inProgress, .next, .inProgress, .inProgress, .inProgress, .inProgress, .scheduled, .scheduled, .ended])
        XCTAssertEqual(CalendarAgenda.preview(rows).map(\.event.identifier), ["overnight", "next", "ongoing-1"])
    }

    func testTodayAgendaPreviewPrefersUpcomingAndKeepsEndedEventsBehindDisclosure() {
        let day = date(2026, 9, 6)
        func eventAt(_ name: String, _ startHour: Int) -> CalendarEvent {
            let start = day.addingTimeInterval(TimeInterval(startHour * 3600))
            return event(name, start: start, end: start.addingTimeInterval(3600))
        }
        let ended = [eventAt("breakfast", 9), eventAt("standup", 10)]
        let now = day.addingTimeInterval(12 * 3600)
        let rows = CalendarAgenda.rows(for: ended + [eventAt("review", 13), eventAt("planning", 15)], on: day, relativeTo: now)
        XCTAssertEqual(CalendarAgenda.preview(rows).map(\.event.identifier), ["review", "planning"])
        XCTAssertEqual(rows.filter(\.hasEnded).map(\.event.identifier), ["breakfast", "standup"])

        let endedRows = CalendarAgenda.rows(for: ended, on: day, relativeTo: now)
        XCTAssertTrue(CalendarAgenda.preview(endedRows).isEmpty)
        XCTAssertEqual(endedRows.count, 2)
    }

    func testTodayAgendaTransitionsAtEventBoundaries() {
        let day = date(2026, 9, 6)
        let instant = day.addingTimeInterval(3600)
        let start = instant.addingTimeInterval(3600)
        let end = start.addingTimeInterval(3600)
        let events = [event("instant", start: instant, end: instant), event("meeting", start: start, end: end)]
        XCTAssertEqual(CalendarAgenda.rows(for: events, on: day, relativeTo: day).map(\.state), [.next, .scheduled])
        XCTAssertEqual(CalendarAgenda.rows(for: events, on: day, relativeTo: instant).map(\.event.identifier), ["meeting", "instant"])
        XCTAssertEqual(CalendarAgenda.rows(for: events, on: day, relativeTo: start).map(\.state), [.inProgress, .ended])
        XCTAssertEqual(CalendarAgenda.rows(for: events, on: day, relativeTo: end).map(\.state), [.ended, .ended])
    }

    func testAgendaOnAnotherDayKeepsItsOriginalOrder() {
        let day = date(2026, 9, 6)
        let start = day.addingTimeInterval(3600)
        let following = date(2026, 9, 7)
        let events = [
            event("all-day", start: day, end: following, allDay: true),
            event("meeting", start: start, end: start.addingTimeInterval(3600)),
        ]
        for now in [date(2026, 9, 5), following] {
            let rows = CalendarAgenda.rows(for: events, on: day, relativeTo: now)
            XCTAssertEqual(rows.map(\.event.identifier), ["all-day", "meeting"])
            XCTAssertEqual(rows.map(\.state), [.scheduled, .scheduled])
            XCTAssertEqual(CalendarAgenda.preview(rows).map(\.event.identifier), ["all-day", "meeting"])
        }
    }

    func testCalendarInkStaysLegibleAcrossPalettesAndCustomAccents() {
        let environment = EnvironmentValues()
        for kind in ThemeKind.allCases {
            for scheme in [ColorScheme.light, .dark] {
                let base = ThemePreference.system.theme(for: scheme, kind: kind, accentOverride: nil)
                for accent in [nil, base.background, .white, .black, Color(hex: 0x808080), Color(hex: 0xB200FF)] as [Color?] {
                    let theme = ThemePreference.system.theme(for: scheme, kind: kind, accentOverride: accent)
                    let palette = CalendarPalette(theme: theme)
                    let variant = "\(kind.label), \(scheme), \(String(describing: accent))"
                    let panel = PaletteContrast(against: theme.inkSurfaces + [palette.hoverSurface])
                    for ink in [palette.primary, palette.secondary, palette.adjacent, palette.accent, palette.weekend, palette.rest, palette.work] {
                        XCTAssertGreaterThanOrEqual(panel.contrast(ink.resolve(in: environment)), 4.5, variant)
                    }
                    XCTAssertGreaterThanOrEqual(panel.contrast(palette.accentMark.resolve(in: environment)), 3, variant)

                    let selectionSurfaces = [palette.selectionFill, palette.selectionHover]
                    let selection = PaletteContrast(against: selectionSurfaces)
                    for ink in [palette.selectionInk, palette.selectionSecondary, palette.ink(for: .rest, selected: true), palette.ink(for: .work, selected: true)] {
                        XCTAssertGreaterThanOrEqual(selection.contrast(ink.resolve(in: environment)), 4.5, variant)
                    }
                    let selectionEdge = PaletteContrast(against: [palette.plate] + selectionSurfaces)
                    XCTAssertGreaterThanOrEqual(selectionEdge.contrast(palette.selectionMark.resolve(in: environment)), 3, variant)

                    let summarySurfaces = [palette.summaryFill, palette.summaryHover]
                    let summary = PaletteContrast(against: summarySurfaces)
                    for ink in [palette.summaryInk, palette.summarySecondary, palette.summaryAccent] {
                        XCTAssertGreaterThanOrEqual(summary.contrast(ink.resolve(in: environment)), 4.5, variant)
                    }
                    for fill in selectionSurfaces + summarySurfaces {
                        XCTAssertEqual(luminance(fill.resolve(in: environment)) < 0.3, theme.isDark, variant)
                    }
                }
            }
        }
    }

    func testCalendarSurfacesAndHighlightsFollowTheActiveTheme() {
        for kind in ThemeKind.allCases {
            for scheme in [ColorScheme.light, .dark] {
                let theme = ThemePreference.system.theme(for: scheme, kind: kind, accentOverride: nil)
                let customTheme = ThemePreference.system.theme(for: scheme, kind: kind, accentOverride: theme.rest)
                let palette = CalendarPalette(theme: theme)
                let custom = CalendarPalette(theme: customTheme)
                let variant = "\(kind.label), \(scheme)"
                XCTAssertEqual(palette.plate, theme.insetSurface, variant)
                XCTAssertEqual(custom.plate, palette.plate, variant)
                XCTAssertNotEqual(custom.selectionFill, palette.selectionFill, variant)
                XCTAssertNotEqual(custom.selectionMark, palette.selectionMark, variant)
                XCTAssertNotEqual(custom.summaryFill, palette.summaryFill, variant)
                XCTAssertNotEqual(custom.summaryAccent, palette.summaryAccent, variant)
            }
        }
    }

    func testPanelInkContrastOnSolidAndMaterialSurfaces() {
        let environment = EnvironmentValues()
        for kind in ThemeKind.allCases {
            for preference in [ThemePreference.light, .dark] {
                for custom in [nil as Color?, .white, .black, Color(hex: 0x808080)] {
                    let theme = preference.theme(for: .light, kind: kind, accentOverride: custom)
                    let semantic = [theme.accent, theme.rest, theme.warning, theme.orange, theme.ok, theme.aqua]
                    let text = [theme.textPrimary, theme.textSecondary] + semantic.map { theme.textInk($0) }
                    let marks = semantic.map { theme.markInk($0) }
                    let drawnSurfaces = panelSurfaces(theme, in: environment)
                    let message = "\(kind.label), \(preference.label), \(String(describing: custom))"
                    for surface in drawnSurfaces {
                        let background = luminance(surface)
                        for ink in text {
                            XCTAssertGreaterThanOrEqual(contrast(luminance(ink.resolve(in: environment)), background), 4.5, message)
                        }
                        for ink in marks {
                            XCTAssertGreaterThanOrEqual(contrast(luminance(ink.resolve(in: environment)), background), 3, message)
                        }
                    }
                }
            }
        }
    }

    func testThemeSelectionKeepsPaletteColorsAndTheCustomAccentIntact() {
        let custom = Color(hex: 0xB200FF)
        for kind in ThemeKind.allCases {
            let variants: [(ColorScheme, Theme)] = [(.light, kind.lightTheme ?? kind.darkTheme), (.dark, kind.darkTheme)]
            for (scheme, base) in variants {
                for accent in [nil, custom, .black, .white] as [Color?] {
                    let theme = ThemePreference.system.theme(for: scheme, kind: kind, accentOverride: accent)
                    XCTAssertEqual(theme.accent, accent ?? base.accent, kind.label)
                    XCTAssertEqual(
                        [theme.rest, theme.warning, theme.orange, theme.ok, theme.aqua],
                        [base.rest, base.warning, base.orange, base.ok, base.aqua],
                        kind.label,
                    )
                }
            }
        }
    }

    func testGraphicInkKeepsChromaticChannelsWhileRaisingContrast() {
        let environment = EnvironmentValues()
        let base = Color(hex: 0x008800)
        let backdrop = Color(hex: 0x444444)
        let contrast = PaletteContrast(against: [backdrop])
        let mark = contrast.mark(base).resolve(in: environment)
        XCTAssertGreaterThan(mark.linearGreen, base.resolve(in: environment).linearGreen)
        XCTAssertEqual(mark.linearRed, 0, accuracy: 0.0001)
        XCTAssertEqual(mark.linearBlue, 0, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(contrast.contrast(mark), 3)
        XCTAssertGreaterThanOrEqual(contrast.contrast(contrast.text(base).resolve(in: environment)), 4.5)
    }

    func testReduceTransparencyOverridesThePanelAndCardFinish() {
        XCTAssertEqual(PanelSurface.material.effective(reduceTransparency: false), .material)
        XCTAssertEqual(PanelSurface.material.effective(reduceTransparency: true), .solid)
        XCTAssertEqual(PanelSurface.solid.effective(reduceTransparency: false), .solid)
        let solid = PanelSurface.solid.effective(reduceTransparency: true)
        XCTAssertEqual(solid.tintOpacity(isDark: true), 1)
        XCTAssertEqual(solid.tintOpacity(isDark: false), 1)
        XCTAssertEqual(solid.cardOpacity, 1)
        XCTAssertLessThan(PanelSurface.material.tintOpacity(isDark: true), 0.5)
        XCTAssertLessThan(PanelSurface.material.tintOpacity(isDark: false), 0.5)
        XCTAssertLessThan(PanelSurface.material.cardOpacity, 0.7)
    }

    func testLivePanelTintLeavesTheNativeBackdropUncoveredInMaterialMode() async throws {
        try await MainActor.run {
            @MainActor func panelAlpha(theme: Theme, surface: PanelSurface, flat: Bool) throws -> CGFloat {
                let panel = PopoverPanel(flatBackdrop: flat) {
                    Color.clear.frame(height: 12)
                } content: {
                    Color.clear.frame(height: 40)
                } footer: {
                    Color.clear.frame(height: 12)
                }
                .environment(\.theme, theme)
                .environment(\.panelSurface, surface)
                .environment(\.panelHeightBudget, 160)
                let renderer = ImageRenderer(content: panel)
                renderer.proposedSize = ProposedViewSize(width: PanelMetrics.width, height: 160)
                let image = try XCTUnwrap(renderer.cgImage)
                let bitmap = NSBitmapImageRep(cgImage: image)
                // Sample the top inset, away from any content or card fill.
                return try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: 4)).alphaComponent
            }

            for theme in [Theme.dark, .light, .auraDark, .auraLight] {
                for flat in [false, true] {
                    let material = try panelAlpha(theme: theme, surface: .material, flat: flat)
                    XCTAssertGreaterThan(material, 0.15)
                    XCTAssertLessThan(material, 0.5)
                    XCTAssertEqual(try panelAlpha(theme: theme, surface: .solid, flat: flat), 1, accuracy: 0.01)
                }
            }
        }
    }

    func testPanelBadgesAndChartMarksRetainContrast() {
        let environment = EnvironmentValues()
        for kind in ThemeKind.allCases {
            for preference in [ThemePreference.light, .dark] {
                for custom in [nil as Color?, .white, .black, Color(hex: 0xB200FF)] {
                    let theme = preference.theme(for: .light, kind: kind, accentOverride: custom)
                    let description = "\(kind.label), \(preference.label), \(String(describing: custom))"
                    let track = luminance(theme.track.resolve(in: environment))
                    let well = theme.insetSurface.resolve(in: environment)
                    let chartFill = theme.chartFill(theme.accent).stops[0].color.resolve(in: environment)
                    let tintedWell = composite(chartFill, over: well, opacity: chartFill.opacity, linear: true)
                    let encodedWell = composite(chartFill, over: well, opacity: chartFill.opacity, linear: false)
                    for color in [theme.accent, theme.aqua, theme.warning, theme.orange, theme.ok, theme.rest, theme.textSecondary] {
                        let fill = theme.badgeFill(color)
                        let background = luminance(fill.resolve(in: environment))
                        let text = theme.textInk(color, on: fill).resolve(in: environment)
                        let icon = theme.markInk(color, on: fill).resolve(in: environment)
                        XCTAssertGreaterThanOrEqual(contrast(luminance(text), background), 4.5, description)
                        XCTAssertGreaterThanOrEqual(contrast(luminance(icon), background), 3, description)
                        XCTAssertGreaterThanOrEqual(contrast(luminance(theme.gaugeInk(color).resolve(in: environment)), track), 3, description)
                        let chartInk = theme.chartInk(color, over: theme.accent)
                        for ink in chartInk.line.stops.map(\.color) + [chartInk.mark] {
                            let foreground = luminance(ink.resolve(in: environment))
                            for surface in [well, tintedWell, encodedWell] {
                                XCTAssertGreaterThanOrEqual(contrast(foreground, luminance(surface)), 3, description)
                            }
                        }
                    }
                }
            }
        }
    }

    func testDefaultAppearanceUsesEverforestDarkHardInEitherSystemMode() {
        let kind = ThemeKind.defaultKind
        let preference = ThemePreference.defaultPreference
        XCTAssertEqual(kind, .everforest)
        XCTAssertEqual(preference.pinnedColorScheme(for: kind), .dark)
        for systemScheme in [ColorScheme.light, .dark] {
            let theme = preference.theme(for: systemScheme, kind: kind, accentOverride: nil)
            XCTAssertEqual(theme.background, Color(hex: 0x1E2326))
            XCTAssertEqual(theme.accent, Color(hex: 0x7FBBB3))
        }
    }

    func testThemeAppearanceUsesTheSystemOrExplicitSettingForEachCandidate() {
        let system = ThemePreference.system
        XCTAssertEqual(system.theme(for: .light, kind: .aura, accentOverride: nil).background, Theme.auraLight.background)
        XCTAssertEqual(system.theme(for: .dark, kind: .aura, accentOverride: nil).background, Theme.auraDark.background)
        XCTAssertEqual(system.pinnedColorScheme(for: .nord), .dark)
        XCTAssertNil(system.pinnedColorScheme(for: .everforest))
        XCTAssertEqual(system.theme(for: .light, kind: .nord, accentOverride: nil).background, ThemeKind.nord.darkTheme.background)
        XCTAssertEqual(system.theme(for: .light, kind: .everforest, accentOverride: nil).background, Theme.light.background)
        XCTAssertEqual(system.theme(for: .dark, kind: .everforest, accentOverride: nil).background, Theme.dark.background)
        XCTAssertEqual(ThemePreference.light.theme(for: .dark, kind: .everforest, accentOverride: nil).background, Theme.light.background)
        XCTAssertEqual(ThemePreference.dark.theme(for: .light, kind: .everforest, accentOverride: nil).background, Theme.dark.background)
    }

    /// Independently composite the stops over light/dark material samples.
    /// The system material tones wallpaper before the app's washes are drawn.
    private func panelSurfaces(_ theme: Theme, in environment: EnvironmentValues) -> [Color.Resolved] {
        let panelStops = [theme.background, theme.panelHighlight].map { $0.resolve(in: environment) }
        let cardStops = [theme.cardBackground, theme.cardHighlight].map { $0.resolve(in: environment) }
        let samples = theme.isDark ? [Color.black, Color(hex: 0x666666), Color(hex: 0x2B465E)]
            : [Color(hex: 0xA6A6A6), .white, Color(hex: 0xB6DFC5)]
        let backdrops = samples.map { $0.resolve(in: environment) }
        var surfaces = panelStops + cardStops + [theme.insetSurface.resolve(in: environment)]
        for profile in PanelSurface.allCases {
            let panelOpacity = Float(profile.tintOpacity(isDark: theme.isDark))
            let cardOpacity = Float(profile.cardOpacity)
            for backdrop in backdrops {
                for tint in panelStops {
                    for linear in [false, true] {
                        let panel = composite(tint, over: backdrop, opacity: panelOpacity, linear: linear)
                        surfaces.append(panel)
                        for stop in cardStops {
                            for cardLinear in [false, true] {
                                surfaces.append(composite(stop, over: panel, opacity: cardOpacity, linear: cardLinear))
                            }
                        }
                    }
                }
            }
        }
        return surfaces
    }

    private func composite(_ color: Color.Resolved, over background: Color.Resolved, opacity: Float, linear: Bool) -> Color.Resolved {
        var result = background
        let transmission = 1 - opacity
        if linear {
            result.linearRed = color.linearRed * opacity + background.linearRed * transmission
            result.linearGreen = color.linearGreen * opacity + background.linearGreen * transmission
            result.linearBlue = color.linearBlue * opacity + background.linearBlue * transmission
        } else {
            result.red = color.red * opacity + background.red * transmission
            result.green = color.green * opacity + background.green * transmission
            result.blue = color.blue * opacity + background.blue * transmission
        }
        return result
    }

    private func contrast(_ first: Float, _ second: Float) -> Float {
        (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    private func luminance(_ color: Color.Resolved) -> Float {
        0.2126 * color.linearRed + 0.7152 * color.linearGreen + 0.0722 * color.linearBlue
    }

    private func event(_ identifier: String, start: Date, end: Date, allDay: Bool = false) -> CalendarEvent {
        CalendarEvent(identifier: identifier, title: identifier, calendarTitle: nil, color: nil, start: start, end: end, isAllDay: allDay)
    }
}

final class PanelScrollTests: XCTestCase {
    func testContentThatFitsDoesNotOfferPaging() {
        for height in [80.0, 180, 180.25] {
            let extent = PanelScrollExtent(contentHeight: height, visibleTop: 0, visibleHeight: 180)
            XCTAssertNil(extent.pageAnchor(.up))
            XCTAssertNil(extent.pageAnchor(.down))
        }
        XCTAssertNil(PanelScrollExtent(contentHeight: 400, visibleTop: 0, visibleHeight: 0).pageAnchor(.down))
    }

    func testPagingKeepsOverlapAndClampsToTheContentEdges() throws {
        let top = PanelScrollExtent(contentHeight: 600, visibleTop: -20, visibleHeight: 200)
        XCTAssertNil(top.pageAnchor(.up))
        XCTAssertEqual(try XCTUnwrap(top.pageAnchor(.down)).y, 180.0 / 400, accuracy: 0.001)

        let middle = PanelScrollExtent(contentHeight: 600, visibleTop: 240, visibleHeight: 200)
        XCTAssertEqual(try XCTUnwrap(middle.pageAnchor(.up)).y, 60.0 / 400, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(middle.pageAnchor(.down)).y, 1)

        let bottom = PanelScrollExtent(contentHeight: 600, visibleTop: 420, visibleHeight: 200)
        XCTAssertNil(bottom.pageAnchor(.down))
        XCTAssertEqual(try XCTUnwrap(bottom.pageAnchor(.up)).y, 220.0 / 400, accuracy: 0.001)
    }

    func testSmallOverflowCanBePagedInBothDirections() throws {
        let top = PanelScrollExtent(contentHeight: 201, visibleTop: 0, visibleHeight: 200)
        let bottom = PanelScrollExtent(contentHeight: 201, visibleTop: 1, visibleHeight: 200)
        XCTAssertEqual(try XCTUnwrap(top.pageAnchor(.down)).y, 1)
        XCTAssertEqual(try XCTUnwrap(bottom.pageAnchor(.up)).y, 0)
    }
}

final class SettingsWindowLayoutTests: XCTestCase {
    private let minimum = CGSize(width: 600, height: 450)

    func testWindowKeepsItsSizeOnASecondaryDisplay() {
        let visible = CGRect(x: -1200, y: 40, width: 1160, height: 800)
        let size = CGSize(width: 720, height: 500)
        let frame = SettingsWindowController.fittedFrame(for: size, minimum: minimum, in: visible)
        XCTAssertEqual(frame, CGRect(x: -980, y: 190, width: 720, height: 500))
    }

    func testWindowClampsOnlyTheDimensionThatDoesNotFit() {
        let visible = CGRect(x: 48, y: 52, width: 710, height: 480)
        let wide = SettingsWindowController.fittedFrame(for: CGSize(width: 864, height: 460), minimum: minimum, in: visible)
        let tall = SettingsWindowController.fittedFrame(for: CGSize(width: 600, height: 650), minimum: minimum, in: visible)
        XCTAssertEqual(wide, CGRect(x: 48, y: 62, width: 710, height: 460))
        XCTAssertEqual(tall, CGRect(x: 103, y: 52, width: 600, height: 480))
    }

    func testWindowCanFitBelowThePreferredMinimumAndRecoverIt() {
        let smallDisplay = CGRect(x: 0, y: 20, width: 500, height: 360)
        let small = SettingsWindowController.fittedFrame(for: minimum, minimum: minimum, in: smallDisplay)
        XCTAssertEqual(small, smallDisplay)

        let largeDisplay = CGRect(x: 500, y: 20, width: 1000, height: 700)
        let restored = SettingsWindowController.fittedFrame(for: small.size, minimum: minimum, in: largeDisplay)
        XCTAssertEqual(restored, CGRect(x: 700, y: 145, width: 600, height: 450))
    }
}

private final class HolidayURLProtocol: URLProtocol {
    static let handler = OSAllocatedUnfairLock<(@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?>(initialState: nil)

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = Self.handler.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
final class HolidaySyncTests: XCTestCase {
    private let calendar = CalendarModel.calendar(in: .current)
    private var defaults: UserDefaults!
    private var suiteName: String!
    private let syncedAt = CalendarModel.calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 12))!

    override func setUp() {
        super.setUp()
        suiteName = "HolidaySyncTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        HolidayURLProtocol.handler.withLock { $0 = nil }
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func stub(_ handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)) {
        HolidayURLProtocol.handler.withLock { $0 = handler }
    }

    func testRefreshNowInstallsCurrentAndNextYear() async throws {
        stub { request in
            let year = request.url!.lastPathComponent == "2026.json" ? 2026 : 2027
            return Self.response(url: request.url!, year: year)
        }
        let sync = makeSync()

        await sync.refreshNow()

        XCTAssertEqual(sync.status, .success)
        XCTAssertEqual(sync.remoteYears, [2026, 2027])
        XCTAssertEqual(sync.lastSyncAt, syncedAt)
        let day = try date(20_270_101)
        XCTAssertEqual(sync.snapshot.entry(for: day, calendar: calendar), .init(name: "元旦", kind: .rest))
        XCTAssertNil(Holidays.embedded.entry(for: day, calendar: calendar))
        XCTAssertNotNil(defaults.data(forKey: "AuraBar.calendar.holidayCache"))
    }

    func testRefreshIfStaleChecksAgainAfterACalendarOpenOnTheNextDay() async {
        stub { request in
            let year = request.url!.lastPathComponent == "2026.json" ? 2026 : 2027
            return Self.response(url: request.url!, year: year)
        }
        var now = syncedAt
        let sync = makeSync(now: { now })
        XCTAssertTrue(sync.hasData(for: 2026))
        XCTAssertFalse(sync.hasData(for: 2027))
        await sync.refreshIfStale()
        XCTAssertTrue(sync.hasData(for: 2027))
        let initial = sync.snapshot

        now = syncedAt.addingTimeInterval(23 * 3600)
        await sync.refreshIfStale()
        XCTAssertEqual(sync.lastSyncAt, syncedAt)
        XCTAssertEqual(sync.snapshot, initial)

        now = syncedAt.addingTimeInterval(24 * 3600)
        await sync.refreshIfStale()
        XCTAssertEqual(sync.lastSyncAt, now)
    }

    func testFailedAutomaticRefreshBacksOffButManualRefreshStillWorks() async {
        stub { _ in throw URLError(.notConnectedToInternet) }
        var now = syncedAt
        let sync = makeSync(now: { now })
        await sync.refreshIfStale()
        guard case .failure = sync.status else { return XCTFail("expected offline failure") }
        XCTAssertNil(sync.lastSyncAt)

        stub { request in
            let year = request.url!.lastPathComponent == "2026.json" ? 2026 : 2027
            return Self.response(url: request.url!, year: year)
        }
        now = syncedAt.addingTimeInterval(60)
        await sync.refreshIfStale()
        XCTAssertNil(sync.lastSyncAt)
        XCTAssertFalse(sync.hasData(for: 2027))

        await sync.refreshNow()
        XCTAssertEqual(sync.status, .success)
        XCTAssertEqual(sync.lastSyncAt, now)
        XCTAssertTrue(sync.hasData(for: 2027))
    }

    func testRefreshNowKeepsPartialDataAndReportsFailure() async throws {
        stub { request in
            if request.url!.lastPathComponent == "2026.json" {
                return Self.response(url: request.url!, year: 2026)
            }
            return (
                HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!,
                Data(),
            )
        }
        let sync = makeSync()

        await sync.refreshNow()

        guard case let .partialSuccess(message) = sync.status else {
            return XCTFail("expected partial success, got \(sync.status)")
        }
        XCTAssertTrue(message.contains("2027"))
        XCTAssertTrue(message.contains("404"))
        XCTAssertEqual(sync.remoteYears, [2026])
        XCTAssertEqual(sync.lastSyncAt, syncedAt)
        XCTAssertNil(try sync.snapshot.entry(for: date(20_270_101), calendar: calendar))
    }

    func testPartialRefreshRetainsCachedFailedYear() async throws {
        let cachedJSON = """
        [
          {"name":"元旦","date":"2026-01-01","isOffDay":true},
          {"name":"春节","date":"2027-02-06","isOffDay":true}
        ]
        """
        defaults.set(Data(cachedJSON.utf8), forKey: "AuraBar.calendar.holidayCache")
        stub { request in
            if request.url!.lastPathComponent == "2026.json" {
                return Self.response(url: request.url!, year: 2026)
            }
            return (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"year":2027,"days":[]}"#.utf8),
            )
        }
        let sync = makeSync()

        await sync.refreshNow()

        guard case let .partialSuccess(message) = sync.status else {
            return XCTFail("expected partial success, got \(sync.status)")
        }
        XCTAssertTrue(message.contains("2027"))
        XCTAssertTrue(message.contains("空数据"))
        XCTAssertEqual(sync.remoteYears, [2026, 2027])
        let springFestival = try date(20_270_206)
        XCTAssertEqual(sync.snapshot.entry(for: springFestival, calendar: calendar), .init(name: "春节", kind: .rest))

        let restored = makeSync()
        XCTAssertEqual(restored.remoteYears, [2026, 2027])
        XCTAssertEqual(restored.lastSyncAt, syncedAt)
        XCTAssertEqual(restored.snapshot, sync.snapshot)
        XCTAssertFalse(restored.hasData(for: 2027), "Flat legacy entries are usable, but do not establish full coverage")
    }

    func testRefreshNowPublishesSyncingBeforeCompleting() async {
        let responseGate = DispatchSemaphore(value: 0)
        stub { request in
            if request.url!.lastPathComponent == "2026.json" {
                guard responseGate.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
            }
            let year = request.url!.lastPathComponent == "2026.json" ? 2026 : 2027
            return Self.response(url: request.url!, year: year)
        }
        let sync = makeSync()

        let refresh = Task { await sync.refreshNow() }
        for _ in 0 ..< 100 {
            if case .syncing = sync.status {
                break
            }
            await Task.yield()
        }
        guard case .syncing = sync.status else {
            responseGate.signal()
            await refresh.value
            return XCTFail("expected an observable syncing state, got \(sync.status)")
        }
        XCTAssertNil(sync.lastSyncAt)

        responseGate.signal()
        await refresh.value
        XCTAssertEqual(sync.status, .success)
        XCTAssertEqual(sync.lastSyncAt, syncedAt)
    }

    func testRefreshNowFailureRetainsEmbeddedFallback() async throws {
        stub { _ in throw URLError(.notConnectedToInternet) }
        let sync = makeSync()

        await sync.refreshNow()

        guard case .failure = sync.status else {
            return XCTFail("expected failure, got \(sync.status)")
        }
        XCTAssertTrue(sync.remoteYears.isEmpty)
        XCTAssertNil(sync.lastSyncAt)
        XCTAssertEqual(try sync.snapshot.entry(for: date(20_260_101), calendar: calendar), .init(name: "元旦", kind: .rest))
    }

    func testCachedDataRestoresYearsAndTimestamp() {
        let json = """
        [
          {"name":"元旦","date":"2026-01-01","isOffDay":true},
          {"name":"元旦","date":"2027-01-01","isOffDay":true}
        ]
        """
        defaults.set(Data(json.utf8), forKey: "AuraBar.calendar.holidayCache")
        defaults.set(syncedAt, forKey: "AuraBar.calendar.holidaySyncAt")

        let sync = HolidaySync(defaults: defaults, automaticallyRefresh: false)

        XCTAssertEqual(sync.status, .idle)
        XCTAssertEqual(sync.remoteYears, [2026, 2027])
        XCTAssertEqual(sync.lastSyncAt, syncedAt)
        XCTAssertTrue(sync.hasData(for: 2026))
        XCTAssertFalse(sync.hasData(for: 2027))
        XCTAssertEqual(HolidaySync.sourceURL.host, "github.com")
        XCTAssertEqual(HolidaySync.dataURL(for: 2027).lastPathComponent, "2027.json")
    }

    func testCachedRemoteShiftsWithFullHolidayNamesAreAssociated() throws {
        let json = """
        [
          {"name":"国庆节、中秋节","date":"2027-09-26","isOffDay":false},
          {"name":"国庆节、中秋节","date":"2027-10-01","isOffDay":true},
          {"name":"国庆节、中秋节","date":"2027-10-09","isOffDay":false}
        ]
        """
        defaults.set(Data(json.utf8), forKey: "AuraBar.calendar.holidayCache")
        let sync = HolidaySync(defaults: defaults, automaticallyRefresh: false)
        XCTAssertEqual(sync.remoteYears, [2027])

        let today = try date(20_270_920)
        let holiday = try XCTUnwrap(sync.snapshot.upcomingBlocks(from: today, limit: 1, calendar: calendar).first)
        let workdays = sync.snapshot.upcomingWorkdays(from: today, for: holiday, calendar: calendar)
        XCTAssertEqual(workdays.map { CalendarModel.dayKey(for: $0.date, calendar: calendar) }, [20_270_926, 20_271_009])
        XCTAssertTrue(workdays.allSatisfy { $0.belongs(to: holiday) })
    }

    func testPartialRefreshRetriesOnlyTheFailedYearAfterCooldown() async {
        stub { request in
            let url = request.url!
            guard url.lastPathComponent == "2026.json" else { throw URLError(.notConnectedToInternet) }
            return Self.response(url: url, year: 2026)
        }
        var now = syncedAt
        let sync = makeSync(now: { now })
        await sync.refreshIfStale()
        guard case .partialSuccess = sync.status else { return XCTFail("expected partial success") }
        XCTAssertFalse(sync.hasData(for: 2027))

        let requests = OSAllocatedUnfairLock(initialState: [String]())
        stub { request in
            let url = request.url!
            requests.withLock { $0.append(url.lastPathComponent) }
            return Self.response(url: url, year: 2027)
        }
        now = syncedAt.addingTimeInterval(14 * 60)
        await sync.refreshIfStale()
        XCTAssertTrue(requests.withLock { $0.isEmpty })

        now = syncedAt.addingTimeInterval(15 * 60)
        await sync.refreshIfStale()
        XCTAssertEqual(requests.withLock { $0 }, ["2027.json"])
        XCTAssertEqual(sync.status, .success)
        XCTAssertTrue(sync.hasData(for: 2027))
        XCTAssertEqual(sync.lastSyncAt, now)
    }

    func testYearRolloverFetchesTheNewNextYearAndPreservesHistory() async throws {
        let lastYearDate = try date(20_261_231)
        var now = lastYearDate.addingTimeInterval(23 * 3600)
        stub { request in
            let url = request.url!
            let year = url.lastPathComponent == "2026.json" ? 2026 : 2027
            return Self.response(url: url, year: year)
        }
        let sync = makeSync(now: { now })
        await sync.refreshIfStale()
        XCTAssertEqual(sync.remoteYears, [2026, 2027])

        let requests = OSAllocatedUnfairLock(initialState: [String]())
        stub { request in
            let url = request.url!
            requests.withLock { $0.append(url.lastPathComponent) }
            return Self.response(url: url, year: 2028)
        }
        now = try date(20_270_101)
        await sync.refreshIfStale()
        XCTAssertEqual(requests.withLock { $0 }, ["2028.json"])
        XCTAssertEqual(sync.remoteYears, [2026, 2027, 2028])
        XCTAssertEqual(makeSync().snapshot, sync.snapshot)
    }

    func testInvalidOrWrongYearResponsesDoNotReplaceAValidCache() async {
        stub { request in
            let url = request.url!
            return Self.response(url: url, year: url.lastPathComponent == "2026.json" ? 2026 : 2027)
        }
        let sync = makeSync()
        await sync.refreshNow()
        let original = sync.snapshot

        for json in [
            #"{"year":2027,"days":[{"name":"坏日期","date":"2027-02-29","isOffDay":true}]}"#,
            #"{"year":2028,"days":[{"name":"错误年份","date":"2028-01-01","isOffDay":true}]}"#,
            #"{"year":2027,"days":[{"name":"仅相邻年份","date":"2026-12-31","isOffDay":true}]}"#,
        ] {
            stub { request in
                let url = request.url!
                guard url.lastPathComponent == "2027.json" else { throw URLError(.notConnectedToInternet) }
                return Self.response(url: url, json: json)
            }
            await sync.refreshNow()
            guard case let .failure(message) = sync.status else { return XCTFail("expected validation failure") }
            XCTAssertTrue(message.contains("2027"))
            XCTAssertEqual(sync.snapshot, original)
            XCTAssertEqual(sync.lastSyncAt, syncedAt)
        }
        XCTAssertEqual(makeSync().snapshot, original)
        XCTAssertTrue(sync.hasData(for: 2027))
    }

    func testCrossYearEntriesDoNotEstablishCoverageOrOverrideTheirOwnYear() async throws {
        let nextYear = try date(20_270_101)
        stub { request in
            let url = request.url!
            guard url.lastPathComponent == "2026.json" else { throw URLError(.notConnectedToInternet) }
            return Self.response(url: url, json: #"""
            {"year":2026,"days":[
              {"name":"元旦","date":"2026-12-31","isOffDay":true},
              {"name":"元旦","date":"2027-01-01","isOffDay":true}
            ]}
            """#)
        }
        let sync = makeSync()
        await sync.refreshNow()
        let before = sync.snapshot
        XCTAssertEqual(before.entry(for: nextYear, calendar: calendar)?.kind, .rest)
        XCTAssertFalse(sync.hasData(for: 2027))
        XCTAssertEqual(sync.remoteYears, [2026])

        stub { request in
            let url = request.url!
            guard url.lastPathComponent == "2027.json" else { throw URLError(.notConnectedToInternet) }
            return Self.response(url: url, json: #"""
            {"year":2027,"days":[
              {"name":"元旦","date":"2027-01-01","isOffDay":false},
              {"name":"元旦","date":"2027-01-02","isOffDay":true}
            ]}
            """#)
        }
        await sync.refreshNow()
        XCTAssertTrue(sync.hasData(for: 2027))
        XCTAssertEqual(sync.snapshot.entry(for: nextYear, calendar: calendar)?.kind, .work)
        XCTAssertEqual(before.entry(for: nextYear, calendar: calendar)?.kind, .rest)
        XCTAssertEqual(makeSync().snapshot, sync.snapshot)
    }

    private func date(_ key: Int) throws -> Date {
        try XCTUnwrap(CalendarModel.date(forDayKey: key, calendar: calendar))
    }

    private func makeSync(now: (() -> Date)? = nil) -> HolidaySync {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HolidayURLProtocol.self]
        return HolidaySync(
            session: URLSession(configuration: config),
            defaults: defaults,
            now: now ?? { self.syncedAt },
            automaticallyRefresh: false,
        )
    }

    private nonisolated static func response(url: URL, year: Int) -> (HTTPURLResponse, Data) {
        response(url: url, json: #"{"year":\#(year),"days":[{"name":"元旦","date":"\#(year)-01-01","isOffDay":true}]}"#)
    }

    private nonisolated static func response(url: URL, json: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
    }
}

final class WeatherForecastTimeTests: XCTestCase {
    func testAppearancePreviewHasACompleteForecastAtItsSampleTime() async throws {
        try await MainActor.run {
            let sample = WeatherAppearancePreview.sample
            let now = WeatherAppearancePreview.sampleDate
            XCTAssertEqual(sample.clockTime(for: now), "10:20")
            XCTAssertEqual(sample.clockTime(for: sample.fetchedAt), "10:08")
            XCTAssertEqual(sample.hourly.filter { $0.date >= now }.count, 24)
            XCTAssertEqual(sample.daily.count, 7)
            XCTAssertEqual(try sample.dayLabel(for: XCTUnwrap(sample.dayForecast(on: now)).date, relativeTo: now), "今天")
            XCTAssertNotNil(sample.precipitationHint(relativeTo: now))
        }
    }

    func testTemperatureTrendUsesUpcomingUniqueReadingsInTimeOrder() throws {
        let now = Date(timeIntervalSince1970: 0)
        let first = HourPoint(date: now + 1800, temperature: -4, condition: .snow)
        let middle = HourPoint(date: now + 5400, temperature: 1, condition: .overcast)
        let last = HourPoint(date: now + 9000, temperature: 3, condition: .clear)
        let trend = try XCTUnwrap(WeatherTemperatureTrend(hours: [
            last,
            HourPoint(date: now, temperature: .nan, condition: .unknown),
            HourPoint(date: now - 1800, temperature: -20, condition: .snow),
            first, middle,
            HourPoint(date: first.date, temperature: 20, condition: .unknown),
        ], relativeTo: now))

        XCTAssertEqual(trend.hours, [first, middle, last])
        XCTAssertEqual(trend.coldest, first)
        XCTAssertEqual(trend.warmest, last)
        XCTAssertEqual(trend.timeTicks, [first.date, middle.date, last.date])
        XCTAssertEqual(trend.timeDomain, first.date ... last.date)
        XCTAssertTrue(trend.temperatureDomain.contains(first.temperature))
        XCTAssertTrue(trend.temperatureDomain.contains(last.temperature))
        XCTAssertEqual(trend.nearestHour(to: now + 6000), middle)
        XCTAssertEqual(trend.nearestHour(to: now + 7200), middle, "A midpoint shows the earlier hour")
    }

    func testTemperatureTrendKeepsSparseAndFlatForecastsReadable() throws {
        let now = Date(timeIntervalSince1970: 0)
        let first = HourPoint(date: now, temperature: -0.4, condition: .overcast)
        XCTAssertNil(WeatherTemperatureTrend(hours: [first], relativeTo: now + 60))

        let single = try XCTUnwrap(WeatherTemperatureTrend(hours: [first], relativeTo: now))
        XCTAssertEqual(single.timeTicks, [now])
        XCTAssertLessThan(single.timeDomain.lowerBound, now)
        XCTAssertGreaterThan(single.timeDomain.upperBound, now)
        XCTAssertEqual(single.temperatureTicks, [-2, 0, 2])

        let hours = [0, 1, 2, 18, 23].map { HourPoint(date: now + Double($0 * 3600), temperature: -0.4, condition: .overcast) }
        let sparse = try XCTUnwrap(WeatherTemperatureTrend(hours: hours, relativeTo: now))
        XCTAssertEqual(sparse.timeTicks, [now, now + 18 * 3600, now + 23 * 3600])
        XCTAssertEqual(sparse.temperatureDomain, single.temperatureDomain)
    }

    func testWeeklyTemperatureRangesShareOneScaleIncludingFlatDays() throws {
        let date = Date(timeIntervalSince1970: 0)
        let cold = DayForecast(date: date, condition: .snow, tempMin: -8, tempMax: -4)
        let flat = DayForecast(date: date + 86400, condition: .overcast, tempMin: 0, tempMax: 0)
        let warm = DayForecast(date: date + 172_800, condition: .clear, tempMin: 4, tempMax: 8)
        let scale = try XCTUnwrap(WeatherWeekScale(days: [cold, flat, warm]))
        XCTAssertEqual(scale.interval(for: cold), 0 ... 0.25)
        XCTAssertEqual(scale.interval(for: flat), 0.5 ... 0.5)
        XCTAssertEqual(scale.interval(for: warm), 0.75 ... 1)
        XCTAssertEqual(try XCTUnwrap(WeatherWeekScale(days: [flat])).interval(for: flat), 0.5 ... 0.5)
        XCTAssertNil(WeatherWeekScale(days: []))
    }

    func testTodayAndTomorrowChangeAtForecastCityMidnight() throws {
        let beforeMidnight = try date("2026-12-15T15:30:00Z")
        let afterMidnight = try date("2026-12-15T16:30:00Z")
        let today = try DayForecast(date: date("2026-12-14T16:00:00Z"), condition: .clear, tempMin: 2, tempMax: 10)
        let tomorrow = try DayForecast(
            date: date("2026-12-15T16:00:00Z"),
            condition: .clear,
            tempMin: 5,
            tempMax: 13,
            sunrise: date("2026-12-15T23:42:00Z"),
        )
        var snapshot = try forecast(in: "Asia/Shanghai", fetchedAt: beforeMidnight)
        snapshot.daily = [today, tomorrow]

        XCTAssertEqual(snapshot.dayForecast(on: beforeMidnight), today)
        XCTAssertEqual(snapshot.dayForecast(on: afterMidnight), tomorrow)
        XCTAssertEqual(snapshot.dayLabel(for: tomorrow.date, relativeTo: beforeMidnight), "明天")
        XCTAssertEqual(snapshot.dayLabel(for: tomorrow.date, relativeTo: afterMidnight), "今天")
        XCTAssertEqual(try snapshot.clockTime(for: XCTUnwrap(tomorrow.sunrise)), "07:42")
    }

    func testTomorrowLabelAcrossDaylightSavingTimeChange() throws {
        // 23:30 on a 25-hour local day; adding 24 hours to midnight
        // would still land on this day, not tomorrow.
        let now = try date("2026-11-02T04:30:00Z")
        let tomorrow = try date("2026-11-02T05:00:00Z")
        let snapshot = try forecast(in: "America/New_York", fetchedAt: now)
        XCTAssertEqual(snapshot.dayLabel(for: tomorrow, relativeTo: now), "明天")
        XCTAssertEqual(snapshot.hourLabel(for: tomorrow), "0 时")
    }

    func testPrecipitationHintUsesNearestUpcomingHourAndLocalDay() throws {
        let now = try date("2026-12-15T15:35:00Z")
        let midnight = try date("2026-12-15T16:00:00Z")
        var snapshot = try forecast(in: "Asia/Shanghai", fetchedAt: now)
        snapshot.hourly = try [
            HourPoint(date: date("2026-12-15T17:00:00Z"), temperature: 3, precipProbability: 95, condition: .rain),
            HourPoint(date: now.addingTimeInterval(-3600), temperature: 5, precipProbability: 100, condition: .rain),
            HourPoint(date: midnight, temperature: 4, precipProbability: 70, condition: .rain),
        ]

        XCTAssertEqual(snapshot.precipitationHint(relativeTo: now), "明天 0 时 · 降水概率 70%")
        XCTAssertEqual(snapshot.precipitationHint(relativeTo: midnight.addingTimeInterval(60)), "1 时 · 降水概率 95%")
    }

    func testMissingProbabilityDoesNotMasqueradeAsZero() throws {
        let now = try date("2026-12-16T00:00:00Z")
        var snapshot = try forecast(in: "Asia/Kathmandu", fetchedAt: now)
        snapshot.hourly = [
            HourPoint(date: now.addingTimeInterval(3600), temperature: 3, precipProbability: 0, condition: .rain),
            HourPoint(date: now.addingTimeInterval(7200), temperature: 3, precipProbability: nil, condition: .overcast),
            HourPoint(date: now.addingTimeInterval(7 * 3600), temperature: 3, precipProbability: 100, condition: .rain),
        ]
        XCTAssertNil(snapshot.precipitationHint(relativeTo: now))

        snapshot.hourly.append(HourPoint(
            date: now.addingTimeInterval(10800), temperature: 0, precipProbability: nil, condition: .snow,
        ))
        XCTAssertEqual(snapshot.precipitationHint(relativeTo: now), "08:45 · 预报：雪")
    }

    func testQWeatherParsesHourlyOffsetsWithAndWithoutSeconds() throws {
        let json = """
        {"code":"200","hourly":[
          {"fxTime":"invalid","temp":"1","icon":"100"},
          {"fxTime":"2026-12-16T06:00+08:00","temp":"2","icon":"305"},
          {"fxTime":"2026-12-16T07:00:00+08:00","temp":"3","icon":"300","pop":"70"}
        ]}
        """
        let (points, timeZone) = try QWeatherProvider.decodeHourly(Data(json.utf8))

        XCTAssertEqual(points.map(\.date), try [date("2026-12-15T22:00:00Z"), date("2026-12-15T23:00:00Z")])
        XCTAssertEqual(points.map(\.precipProbability), [nil, 70])
        XCTAssertEqual(timeZone?.secondsFromGMT(), 8 * 3600)
    }

    func testLegacySavedLocationCanStillBeDecoded() throws {
        let json = #"{"name":"北京","latitude":39.9042,"longitude":116.4074}"#
        let location = try JSONDecoder().decode(WeatherLocation.self, from: Data(json.utf8))
        XCTAssertEqual(location.name, "北京")
        XCTAssertNil(location.timeZone)
    }

    private func date(_ value: String) throws -> Date {
        try Date.ISO8601FormatStyle().parse(value)
    }

    private func forecast(in zone: String, fetchedAt: Date) throws -> WeatherSnapshot {
        try WeatherSnapshot(
            location: WeatherLocation(name: "测试城市", latitude: 0, longitude: 0),
            timeZone: XCTUnwrap(TimeZone(identifier: zone)),
            current: CurrentWeather(temperature: 3, apparentTemperature: 2, humidity: 50, windSpeedKmh: 0, condition: .clear),
            hourly: [],
            daily: [],
            fetchedAt: fetchedAt,
        )
    }
}

final class WeatherPanelAppearanceTests: XCTestCase {
    func testWeatherInksStayLegibleAcrossPalettesAndCustomAccents() {
        let environment = EnvironmentValues()
        for kind in ThemeKind.allCases {
            for scheme in [ColorScheme.light, .dark] {
                for accent in [nil, .white, .black, Color(hex: 0xB200FF)] as [Color?] {
                    let theme = ThemePreference.system.theme(for: scheme, kind: kind, accentOverride: accent)
                    let palette = WeatherPalette(theme: theme)
                    let backdrop = PaletteContrast(against: theme.inkSurfaces)
                    let hero = PaletteContrast(against: [palette.hero])
                    let heroSymbol = PaletteContrast(against: [palette.heroSymbolFill])
                    let plate = PaletteContrast(against: [palette.plate])
                    let track = PaletteContrast(against: [palette.track])
                    let variant = "\(kind.label), \(scheme), \(String(describing: accent))"
                    for ink in [palette.primary, palette.secondary] {
                        XCTAssertGreaterThanOrEqual(backdrop.contrast(ink.resolve(in: environment)), 4.5, variant)
                    }
                    for ink in [palette.heroInk, palette.heroSecondary] {
                        XCTAssertGreaterThanOrEqual(hero.contrast(ink.resolve(in: environment)), 4.5, variant)
                    }
                    let accentMark = palette.accentMark.resolve(in: environment)
                    XCTAssertGreaterThanOrEqual(heroSymbol.contrast(palette.heroSymbolInk.resolve(in: environment)), 3, variant)
                    XCTAssertGreaterThanOrEqual(plate.contrast(accentMark), 3, variant)
                    XCTAssertGreaterThanOrEqual(track.contrast(accentMark), 3, variant)
                    XCTAssertGreaterThanOrEqual(track.contrast(palette.interval.resolve(in: environment)), 3, variant)
                    XCTAssertEqual(PaletteContrast.luminance(palette.hero.resolve(in: environment)) < 0.3, theme.isDark, variant)
                }
            }
        }
    }

    func testWeatherSurfacesAndHighlightsFollowTheActiveTheme() {
        for kind in ThemeKind.allCases {
            for scheme in [ColorScheme.light, .dark] {
                let theme = ThemePreference.system.theme(for: scheme, kind: kind, accentOverride: nil)
                let palette = WeatherPalette(theme: theme)
                let customTheme = ThemePreference.system.theme(for: scheme, kind: kind, accentOverride: theme.rest)
                let custom = WeatherPalette(theme: customTheme)
                XCTAssertEqual(palette.plate, theme.insetSurface)
                XCTAssertEqual(palette.track, theme.track)
                XCTAssertEqual(custom.plate, palette.plate)
                XCTAssertNotEqual(custom.hero, palette.hero)
                XCTAssertNotEqual(custom.accentMark, palette.accentMark)
            }
        }
    }

    func testCompleteForecastFitsThePopoverInBothAppearances() async throws {
        try await MainActor.run {
            for (appearance, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                for (prefix, kind) in [("weather", ThemeKind.everforest), ("weather-aura", .aura)] {
                    let snapshot = WeatherAppearancePreview.sample
                    let image = try render(
                        WeatherPanel(snapshot: snapshot, previewDate: WeatherAppearancePreview.sampleDate, showsDetails: .constant(false), refresh: {}),
                        scheme: scheme, kind: kind, name: "\(prefix)-\(appearance)",
                    )
                    XCTAssertGreaterThan(image.height, 2 * 460)
                    XCTAssertLessThanOrEqual(image.height, 2 * Int(PanelMetrics.maximumHeight))
                }
            }
        }
    }

    func testWeatherPanelRendersExpandedCachedAndUnavailableStates() async throws {
        try await MainActor.run {
            var snapshot = WeatherAppearancePreview.sample
            snapshot.location.name = "圣克鲁斯-德特内里费 · 加那利群岛"
            snapshot.requiresAppleAttribution = true
            snapshot.current.temperature = -9
            snapshot.current.windSpeedKmh = 37
            snapshot.airQuality = .init(aqi: 132, pm25: 47)
            snapshot.hourly = Array(snapshot.hourly.prefix(1))
            snapshot.daily = Array(snapshot.daily.prefix(1))
            snapshot.daily[0].sunrise = nil
            let locations = WeatherPanel.Locations(
                autoLocation: false, saved: [snapshot.location], manualSelection: snapshot.location,
                setAutoLocation: {}, select: { _ in },
            )
            let collapsed = try render(
                WeatherPanel(
                    snapshot: snapshot, lastError: "天气请求超时", locations: locations,
                    previewDate: WeatherAppearancePreview.sampleDate, showsDetails: .constant(false), refresh: {},
                ),
                scheme: .dark, name: nil,
            )
            let expanded = try render(
                WeatherPanel(
                    snapshot: snapshot, lastError: "天气请求超时", locations: locations,
                    previewDate: WeatherAppearancePreview.sampleDate, showsDetails: .constant(true), refresh: {},
                ),
                scheme: .dark, name: "weather-details",
            )
            XCTAssertGreaterThan(expanded.height, collapsed.height)

            let loading = try render(
                WeatherPanel(snapshot: nil, isLoading: true, locations: locations, showsDetails: .constant(false), refresh: {}),
                scheme: .light, name: nil,
            )
            let unavailable = try render(
                WeatherPanel(
                    snapshot: nil, lastError: "无法连接到天气服务，请检查网络后重试。", locations: locations,
                    showsDetails: .constant(false), refresh: {},
                ),
                scheme: .light, name: "weather-unavailable",
            )
            XCTAssertGreaterThan(unavailable.height, loading.height)
        }
    }

    @MainActor
    private func render(_ panel: WeatherPanel, scheme: ColorScheme, kind: ThemeKind = .everforest, name: String?) throws -> CGImage {
        let theme = ThemePreference.system.theme(for: scheme, kind: kind, accentOverride: nil)
        let renderer = ImageRenderer(content: panel
            .environment(\.theme, theme)
            .environment(\.colorScheme, scheme)
            .environment(\.timeZone, .gmt)
            .environment(\.panelSurface, .solid)
            .environment(\.panelHeightBudget, nil))
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        XCTAssertEqual(image.width, Int(PanelMetrics.width * renderer.scale))
        if let name, let output = ProcessInfo.processInfo.environment["TEST_UNDECLARED_OUTPUTS_DIR"] {
            let file = URL(fileURLWithPath: output).appending(path: "\(name).png")
            let data = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try data.write(to: file)
        }
        return image
    }
}
