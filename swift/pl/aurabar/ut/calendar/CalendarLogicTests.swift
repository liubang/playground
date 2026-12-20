import AppKit
@testable import AuraBar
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

    func testMonthGridAlways42CellsStartingOnWeekStart() throws {
        for weekStart in [WeekStart.monday, .sunday] {
            for month in [YearMonth(year: 2026, month: 2), YearMonth(year: 2026, month: 9)] {
                let grid = CalendarModel.monthGrid(month, weekStart: weekStart)
                XCTAssertEqual(grid.count, 42)
                XCTAssertEqual(
                    try cal.component(.weekday, from: XCTUnwrap(grid.first).date),
                    weekStart.rawValue,
                )
                // Cells are consecutive calendar days.
                for (a, b) in zip(grid, grid.dropFirst()) {
                    XCTAssertEqual(b.date, cal.date(byAdding: .day, value: 1, to: a.date))
                }
            }
        }
    }

    func testMonthGridCoversWholeDisplayedMonth() {
        // February 2026 (non-leap): exactly 28 in-month cells, 1st–28th.
        let grid = CalendarModel.monthGrid(YearMonth(year: 2026, month: 2), weekStart: .monday)
        let inMonth = grid.filter(\.isInDisplayedMonth)
        XCTAssertEqual(inMonth.count, 28)
        XCTAssertEqual(inMonth.first?.day, 1)
        XCTAssertEqual(inMonth.last?.day, 28)
        XCTAssertEqual(inMonth.first?.date, date(2026, 2, 1))
        XCTAssertEqual(inMonth.last?.date, date(2026, 2, 28))
    }

    func testGridOnlyLabelsTheStartOfAHolidayRun() {
        let month = YearMonth(year: 2026, month: 10)
        let grid = CalendarModel.monthGrid(month, weekStart: .monday, relativeTo: date(2026, 10, 3))
        let cells = DayCellData.month(grid, showLunar: false)
        XCTAssertEqual(cells.filter(\.day.isToday).map(\.id), [date(2026, 10, 3)])
        XCTAssertEqual(cells.filter { $0.annotation == .festival("国庆节") }.map(\.id), [date(2026, 10, 1)])
        XCTAssertEqual(cells.filter { $0.holiday?.kind == .rest }.count, 7)
        XCTAssertNil(cells.first { $0.id == date(2026, 10, 3) }?.annotation)
        XCTAssertEqual(cells.first { $0.id == date(2026, 10, 10) }?.holiday?.kind, .work)
    }

    func testAdjacentMonthCellsKeepHolidayBadgesWithoutAnnotations() {
        let cases: [(month: YearMonth, rest: Date, work: Date)] = [
            (.init(year: 2025, month: 2), date(2025, 1, 28), date(2025, 1, 26)),
            (.init(year: 2025, month: 12), date(2026, 1, 1), date(2026, 1, 4)),
        ]
        for (month, rest, work) in cases {
            let grid = CalendarModel.monthGrid(month, weekStart: .sunday)
            let adjacent = DayCellData.month(grid, showLunar: true).filter { !$0.day.isInDisplayedMonth }
            XCTAssertTrue(adjacent.allSatisfy { $0.annotation == nil })
            XCTAssertEqual(adjacent.first { $0.id == rest }?.holiday?.kind, .rest)
            XCTAssertEqual(adjacent.first { $0.id == work }?.holiday?.kind, .work)
        }
    }

    func testLunarToggleKeepsHolidayBadgesAndControlsSolarTerms() {
        let grid = CalendarModel.monthGrid(.init(year: 2026, month: 2), weekStart: .sunday)
        let visible = DayCellData.month(grid, showLunar: true)
        let hidden = DayCellData.month(grid, showLunar: false)
        let termDay = date(2026, 2, 4)
        XCTAssertEqual(visible.first { $0.id == termDay }?.annotation, .solarTerm("立春"))
        XCTAssertNil(hidden.first { $0.id == termDay }?.annotation)
        XCTAssertEqual(visible.map(\.holiday), hidden.map(\.holiday))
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

    // MARK: - SolarTerms

    func testSolarTermLookup() {
        XCTAssertEqual(SolarTerms.term(for: date(2026, 2, 4)), "立春")
        XCTAssertNil(SolarTerms.term(for: date(2026, 2, 5)))
    }

    // MARK: - Lunar

    func testLunarDayTextAroundSpringFestival() {
        // 2025-01-29 is Chinese New Year — lunar 正月初一 shows the
        // month name; the day after is 初二.
        XCTAssertEqual(Lunar.dayText(for: date(2025, 1, 29)), "正月")
        XCTAssertEqual(Lunar.dayText(for: date(2025, 1, 30)), "初二")
    }

    func testLunarTextPrefersSolarTerm() {
        // 2026-02-04 is 立春; text() surfaces the term, dayText() the
        // plain lunar annotation.
        XCTAssertEqual(Lunar.text(for: date(2026, 2, 4)), "立春")
        XCTAssertNotEqual(Lunar.dayText(for: date(2026, 2, 4)), "立春")
    }

    // MARK: - Holidays

    func testHolidayEntry() {
        XCTAssertEqual(
            Holidays.entry(for: date(2026, 9, 25)),
            Holidays.Entry(name: "中秋节", kind: .rest),
        )
        XCTAssertEqual(
            Holidays.entry(for: date(2026, 9, 20)),
            Holidays.Entry(name: "国庆调休", kind: .work),
        )
        XCTAssertNil(Holidays.entry(for: date(2026, 9, 24)))
    }

    func testHolidayCrossYearBlock() {
        // 2026 元旦: 1.1–1.3 rest, 1.4 shifted workday; from late
        // December the countdown already points at 元旦.
        XCTAssertEqual(Holidays.entry(for: date(2026, 1, 3))?.kind, .rest)
        XCTAssertEqual(Holidays.entry(for: date(2026, 1, 4))?.kind, .work)
        XCTAssertEqual(
            Holidays.nextHoliday(from: date(2025, 12, 30))?.name,
            "元旦",
        )
    }

    func testNextHolidayBeforeBlock() throws {
        // 2026-09-06 → next holiday is 中秋节, 9.25–9.27, 3 days.
        let block = try XCTUnwrap(Holidays.nextHoliday(from: date(2026, 9, 6)))
        XCTAssertEqual(block.name, "中秋节")
        XCTAssertEqual(block.start, date(2026, 9, 25))
        XCTAssertEqual(block.end, date(2026, 9, 27))
        XCTAssertEqual(block.days, 3)
    }

    func testNextHolidayInsideBlockReportsWholeBlock() throws {
        let block = try XCTUnwrap(Holidays.nextHoliday(from: date(2026, 9, 26)))
        XCTAssertEqual(block.name, "中秋节")
        XCTAssertEqual(block.start, date(2026, 9, 25))
        XCTAssertEqual(block.end, date(2026, 9, 27))
        XCTAssertEqual(block.days, 3)
    }

    func testUpcomingWorkdaysIncludeHolidayShiftsBeforeAndAfterTheBreak() throws {
        let early = date(2026, 1, 30)
        XCTAssertTrue(Holidays.upcomingWorkdays(from: early, for: Holidays.nextHoliday(from: early)).isEmpty)

        let lastDayBeforeTheHolidayWindow = date(2026, 1, 31)
        let before = date(2026, 2, 1)
        let holiday = try XCTUnwrap(Holidays.nextHoliday(from: before))
        XCTAssertEqual(
            Holidays.upcomingWorkdays(from: lastDayBeforeTheHolidayWindow, for: holiday).map(\.date),
            [date(2026, 2, 14)],
        )
        let workdays = Holidays.upcomingWorkdays(from: before, for: holiday)
        XCTAssertEqual(workdays.map(\.date), [date(2026, 2, 14), date(2026, 2, 28)])
        XCTAssertTrue(workdays.allSatisfy { $0.belongs(to: holiday) })

        let firstShift = date(2026, 2, 14)
        XCTAssertEqual(Holidays.upcomingWorkdays(from: firstShift, for: holiday).first?.date, firstShift)
        XCTAssertEqual(Holidays.upcomingWorkdays(from: date(2026, 2, 15), for: holiday).map(\.date), [date(2026, 2, 28)])
    }

    func testNearbyShiftKeepsItsOwnHolidayInsteadOfTheNearestBreak() throws {
        let before = date(2026, 9, 15)
        let midAutumn = try XCTUnwrap(Holidays.nextHoliday(from: before))
        let workdays = Holidays.upcomingWorkdays(from: before, for: midAutumn)
        XCTAssertEqual(workdays, [.init(date: date(2026, 9, 20), holidayName: "国庆")])
        XCTAssertFalse(try XCTUnwrap(workdays.first).belongs(to: midAutumn))

        let afterNationalDay = date(2026, 10, 8)
        XCTAssertEqual(Holidays.upcomingWorkdays(from: afterNationalDay, for: nil).map(\.date), [date(2026, 10, 10)])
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
            "overnight", "next", "ongoing-1", "ongoing-2", "ongoing-3", "starts-now", "all-day", "ended", "later",
        ])
        XCTAssertEqual(rows.map(\.highlight), [.inProgress, .next, .inProgress, .inProgress, .inProgress, .inProgress, nil, nil, nil])
    }

    func testTodayAgendaTransitionsAtEventBoundaries() {
        let day = date(2026, 9, 6)
        let instant = day.addingTimeInterval(3600)
        let start = instant.addingTimeInterval(3600)
        let end = start.addingTimeInterval(3600)
        let events = [event("instant", start: instant, end: instant), event("meeting", start: start, end: end)]
        XCTAssertEqual(CalendarAgenda.rows(for: events, on: day, relativeTo: day).map(\.highlight), [.next, nil])
        XCTAssertEqual(CalendarAgenda.rows(for: events, on: day, relativeTo: instant).map(\.event.identifier), ["meeting", "instant"])
        XCTAssertEqual(CalendarAgenda.rows(for: events, on: day, relativeTo: start).map(\.highlight), [.inProgress, nil])
        XCTAssertEqual(CalendarAgenda.rows(for: events, on: day, relativeTo: end).map(\.highlight), [nil, nil])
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
            XCTAssertEqual(rows.map(\.highlight), [nil, nil])
        }
    }

    func testCalendarInkStaysLegibleAcrossPalettesAndCustomAccents() {
        let environment = EnvironmentValues()
        let palettes = ThemeKind.allCases.flatMap { [$0.darkTheme, $0.lightTheme ?? $0.darkTheme] }
        for base in palettes {
            for accent in [base.accent, base.background, .white, .black] {
                var theme = base
                theme.accent = accent
                let palette = CalendarPalette(theme: theme)
                let inks = [palette.primary, palette.secondary, palette.annotation, palette.accent, palette.rest, palette.work]
                for ink in inks {
                    let foreground = luminance(ink.resolve(in: environment))
                    for color in theme.inkSurfaces + [palette.monthSelection] {
                        let background = luminance(color.resolve(in: environment))
                        XCTAssertGreaterThanOrEqual(contrast(foreground, background), 4.5)
                    }
                }
                let fill = luminance(palette.selectedFill.resolve(in: environment))
                let ink = luminance(palette.selectedInk.resolve(in: environment))
                XCTAssertGreaterThanOrEqual(contrast(ink, fill), 4.5)
                for surface in theme.inkSurfaces {
                    XCTAssertGreaterThanOrEqual(contrast(fill, luminance(surface.resolve(in: environment))), 3)
                }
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
            @MainActor func panelAlpha(theme: Theme, surface: PanelSurface) throws -> CGFloat {
                let panel = PopoverPanel {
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
                let material = try panelAlpha(theme: theme, surface: .material)
                XCTAssertGreaterThan(material, 0.15)
                XCTAssertLessThan(material, 0.5)
                XCTAssertEqual(try panelAlpha(theme: theme, surface: .solid), 1, accuracy: 0.01)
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
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = Self.handler else {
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
    private var defaults: UserDefaults!
    private var suiteName: String!
    private let syncedAt = CalendarModel.calendar.date(
        from: DateComponents(year: 2026, month: 12, day: 14, hour: 12),
    )!

    override func setUp() {
        super.setUp()
        suiteName = "HolidaySyncTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        Holidays.installRemote([:])
    }

    override func tearDown() {
        HolidayURLProtocol.handler = nil
        Holidays.installRemote([:])
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testRefreshNowInstallsCurrentAndNextYear() async throws {
        HolidayURLProtocol.handler = { request in
            let year = request.url!.lastPathComponent == "2026.json" ? 2026 : 2027
            return try Self.response(url: request.url!, year: year)
        }
        let sync = makeSync()

        await sync.refreshNow()

        XCTAssertEqual(sync.status, .success)
        XCTAssertEqual(sync.remoteYears, [2026, 2027])
        XCTAssertEqual(sync.lastSyncAt, syncedAt)
        XCTAssertEqual(
            try Holidays.entry(for: XCTUnwrap(CalendarModel.date(forDayKey: 20_270_101))),
            Holidays.Entry(name: "元旦", kind: .rest),
        )
        XCTAssertNotNil(defaults.data(forKey: "AuraBar.calendar.holidayCache"))
    }

    func testRefreshNowKeepsPartialDataAndReportsFailure() async throws {
        HolidayURLProtocol.handler = { request in
            if request.url!.lastPathComponent == "2026.json" {
                return try Self.response(url: request.url!, year: 2026)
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
        XCTAssertNil(try Holidays.entry(for: XCTUnwrap(CalendarModel.date(forDayKey: 20_270_101))))
    }

    func testPartialRefreshRetainsCachedFailedYear() async throws {
        let cachedJSON = """
        [
          {"name":"元旦","date":"2026-01-01","isOffDay":true},
          {"name":"春节","date":"2027-02-06","isOffDay":true}
        ]
        """
        defaults.set(Data(cachedJSON.utf8), forKey: "AuraBar.calendar.holidayCache")
        HolidayURLProtocol.handler = { request in
            if request.url!.lastPathComponent == "2026.json" {
                return try Self.response(url: request.url!, year: 2026)
            }
            return (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"days":[]}"#.utf8),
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
        XCTAssertEqual(
            try Holidays.entry(for: XCTUnwrap(CalendarModel.date(forDayKey: 20_270_206))),
            Holidays.Entry(name: "春节", kind: .rest),
        )

        // The retained year must survive in UserDefaults too, not just in
        // the in-memory merged table.
        let restored = HolidaySync(defaults: defaults, automaticallyRefresh: false)
        XCTAssertEqual(restored.remoteYears, [2026, 2027])
        XCTAssertEqual(
            try Holidays.entry(for: XCTUnwrap(CalendarModel.date(forDayKey: 20_270_206))),
            Holidays.Entry(name: "春节", kind: .rest),
        )
    }

    func testRefreshNowPublishesSyncingBeforeCompleting() async {
        let responseGate = DispatchSemaphore(value: 0)
        HolidayURLProtocol.handler = { request in
            if request.url!.lastPathComponent == "2026.json" {
                responseGate.wait()
            }
            let year = request.url!.lastPathComponent == "2026.json" ? 2026 : 2027
            return try Self.response(url: request.url!, year: year)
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
        HolidayURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        let sync = makeSync()

        await sync.refreshNow()

        guard case .failure = sync.status else {
            return XCTFail("expected failure, got \(sync.status)")
        }
        XCTAssertTrue(sync.remoteYears.isEmpty)
        XCTAssertNil(sync.lastSyncAt)
        XCTAssertEqual(
            try Holidays.entry(for: XCTUnwrap(CalendarModel.date(forDayKey: 20_260_101))),
            Holidays.Entry(name: "元旦", kind: .rest),
        )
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
        XCTAssertEqual(sync.revision, 1)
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

        let today = try XCTUnwrap(CalendarModel.date(forDayKey: 20_270_920))
        let holiday = try XCTUnwrap(Holidays.nextHoliday(from: today))
        let workdays = Holidays.upcomingWorkdays(from: today, for: holiday)
        XCTAssertEqual(workdays.map { CalendarModel.dayKey(for: $0.date) }, [20_270_926, 20_271_009])
        XCTAssertTrue(workdays.allSatisfy { $0.belongs(to: holiday) })
    }

    private func makeSync() -> HolidaySync {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HolidayURLProtocol.self]
        return HolidaySync(
            session: URLSession(configuration: config),
            defaults: defaults,
            now: { self.syncedAt },
            automaticallyRefresh: false,
        )
    }

    private static func response(url: URL, year: Int) throws -> (HTTPURLResponse, Data) {
        let json = """
        {"days":[{"name":"元旦","date":"\(year)-01-01","isOffDay":true}]}
        """
        return (
            HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
            Data(json.utf8),
        )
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
