import SwiftUI

/// Upcoming holidays, shifted workdays and the state of the data behind
/// them. Every row jumps back to the month grid on the day it names.
struct CalendarHolidayPage: View {
    let today: Date
    let calendar: Calendar
    /// The year the grid is showing, for the "outside coverage" note.
    let displayedYear: Int
    let holidays: Holidays.Snapshot
    @ObservedObject var holidaySync: HolidaySync
    let palette: CalendarPalette
    let onSelect: (Date) -> Void

    private static let upcomingLimit = 3

    var body: some View {
        let blocks = holidays.upcomingBlocks(from: today, limit: Self.upcomingLimit, calendar: calendar)
        let workdays = holidays.upcomingWorkdays(from: today, for: blocks.first, calendar: calendar)
        return VStack(alignment: .leading, spacing: CalendarMetrics.sectionGap) {
            if let next = blocks.first {
                holidaySummary(next)
            } else {
                section("下个假期") {
                    note("暂无已知的假期安排")
                        .padding(.horizontal, CalendarMetrics.cardInset)
                }
            }
            if blocks.count > 1 {
                section("之后的假期") {
                    ForEach(blocks.dropFirst(), id: \.start) { block in
                        holidayRow(block)
                    }
                }
            }
            section("近期补班") {
                if workdays.isEmpty {
                    note("暂无已知的补班安排")
                        .padding(.horizontal, CalendarMetrics.cardInset)
                } else {
                    ForEach(workdays, id: \.date) { workday in
                        workdayRow(workday)
                    }
                }
            }
            CalendarRule(color: palette.rule)
            syncSection
                .padding(.horizontal, CalendarMetrics.cardInset)
        }
        .foregroundStyle(palette.panel.primary)
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionTitle(title)
                .padding(.horizontal, CalendarMetrics.cardInset)
            CalendarRule(color: palette.rule)
            content()
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(CalendarTypography.section)
            .accessibilityAddTraits(.isHeader)
    }

    private func holidaySummary(_ holiday: Holidays.HolidayBlock) -> some View {
        let delta = holiday.daysUntil(from: today, calendar: calendar)
        let upcoming = delta > 0
        let duration = holiday.days(in: calendar)
        let dates = holiday.dateRangeLabel(relativeTo: today, calendar: calendar)
        let timing = upcoming ? "还有 \(delta) 天" : "假期第 \(1 - delta) 天"
        return Button {
            onSelect(holiday.start)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: CalendarMetrics.gap) {
                Image(systemName: "calendar")
                    .font(CalendarTypography.chevron)
                    .foregroundStyle(palette.summary.rest)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(holiday.name)
                        .font(CalendarTypography.dateTitle)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("\(dates) · 共 \(duration) 天")
                        .font(CalendarTypography.metadata)
                        .foregroundStyle(palette.summary.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Text(timing)
                    .font(CalendarTypography.metadata)
                    .foregroundStyle(palette.summary.rest)
                    .fixedSize()
                Image(systemName: "chevron.right")
                    .font(CalendarTypography.chevron)
                    .foregroundStyle(palette.summary.secondary)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(palette.summary.primary)
            .padding(CalendarMetrics.cardInset)
        }
        .buttonStyle(CalendarControlStyle(palette: palette, appearance: .summary, radius: CalendarMetrics.cardRadius))
        .help("在月历中查看\(holiday.name)")
        .accessibilityLabel("\(holiday.name)，\(timing)，\(dates)，共 \(duration) 天")
        .accessibilityHint("在月历中定位假期首日")
    }

    private func holidayRow(_ holiday: Holidays.HolidayBlock) -> some View {
        let dates = holiday.dateRangeLabel(relativeTo: today, calendar: calendar)
        let duration = holiday.days(in: calendar)
        let timing = "\(holiday.daysUntil(from: today, calendar: calendar)) 天后"
        return Button {
            onSelect(holiday.start)
        } label: {
            HStack(spacing: CalendarMetrics.gap) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(holiday.name)
                        .font(CalendarTypography.row)
                    Text("\(dates) · 共 \(duration) 天")
                        .font(CalendarTypography.metadata)
                        .foregroundStyle(palette.panel.secondary)
                }
                Spacer(minLength: 0)
                Text(timing)
                    .font(CalendarTypography.metadata)
                    .foregroundStyle(palette.panel.rest)
                    .fixedSize()
                CalendarChevron(palette: palette)
            }
            .padding(.horizontal, CalendarMetrics.cardInset)
            .padding(.vertical, 5)
        }
        .buttonStyle(CalendarControlStyle(palette: palette))
        .help("在月历中查看\(holiday.name)")
        .accessibilityLabel("\(holiday.name)，\(dates)，共 \(duration) 天，\(timing)")
        .accessibilityHint("在月历中定位假期首日")
    }

    private func workdayRow(_ workday: Holidays.ShiftedWorkday) -> some View {
        let date = workday.date
        let includeYear = !calendar.isDate(date, equalTo: today, toGranularity: .year)
        let title = CalendarModel.dateLabel(date, includeYear: includeYear, calendar: calendar)
        let weekday = CalendarModel.weekdayName(date, calendar: calendar)
        return Button {
            onSelect(date)
        } label: {
            HStack(spacing: CalendarMetrics.gap) {
                Text(Holidays.Kind.work.badge)
                    .font(CalendarTypography.action)
                    .foregroundStyle(palette.workBadge.ink)
                    .frame(width: 22, height: 20)
                    .background(palette.workBadge.fill, in: RoundedRectangle(cornerRadius: 5))
                    .overlay {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(palette.workBadge.border, lineWidth: 0.75)
                            .allowsHitTesting(false)
                    }
                Text("\(title) · \(weekday)")
                    .font(CalendarTypography.row)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                Text(workday.holidayName)
                    .font(CalendarTypography.metadata)
                    .foregroundStyle(palette.panel.secondary)
                    .lineLimit(1)
                CalendarChevron(palette: palette)
            }
            .padding(.horizontal, CalendarMetrics.cardInset)
            .frame(minHeight: CalendarMetrics.controlHeight)
        }
        .buttonStyle(CalendarControlStyle(palette: palette))
        .accessibilityLabel("补班，\(title)，\(weekday)\(workday.holidayName.isEmpty ? "" : "，\(workday.holidayName)")")
        .accessibilityHint("在月历中定位补班日")
    }

    private var syncSection: some View {
        let syncYears = HolidaySync.requestedYears(containing: today, calendar: calendar)
        let missing = syncYears.filter { !holidaySync.hasData(for: $0) }
        let browsingOutsideCoverage = !syncYears.contains(displayedYear) && !holidaySync.hasData(for: displayedYear)
        let isSyncing = holidaySync.status == .syncing
        let feedback: (title: String, detail: String?) = switch holidaySync.status {
        case .idle: (holidaySync.remoteYears.isEmpty ? "使用内置数据" : "已加载缓存", nil)
        case .syncing: ("正在更新今年和明年的数据…", nil)
        case .success: ("数据已同步", nil)
        case let .partialSuccess(error): ("部分年份已更新", error)
        case let .failure(error): ("同步失败，继续使用现有数据", error)
        }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: CalendarMetrics.gap) {
                VStack(alignment: .leading, spacing: 3) {
                    sectionTitle("节假日数据")
                    Text(feedback.title)
                        .font(CalendarTypography.metadata)
                        .foregroundStyle(palette.panel.secondary)
                        .help(feedback.detail ?? feedback.title)
                        .accessibilityHint(feedback.detail ?? "")
                }
                Spacer(minLength: 0)
                Button {
                    Task { await holidaySync.refreshNow() }
                } label: {
                    HStack(spacing: 5) {
                        if isSyncing {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                        } else {
                            Image(systemName: "arrow.clockwise").accessibilityHidden(true)
                        }
                        Text(isSyncing ? "同步中" : "同步")
                    }
                    .font(CalendarTypography.action)
                    .foregroundStyle(palette.panel.accent)
                    .padding(.horizontal, CalendarMetrics.gap)
                    .frame(minHeight: CalendarMetrics.controlHeight)
                }
                .buttonStyle(CalendarControlStyle(palette: palette))
                .disabled(isSyncing)
                .help("同步今年和明年的节假日数据")
            }
            if !missing.isEmpty {
                let years = missing.map(String.init).joined(separator: "、")
                note("\(years) 年暂无完整节假日数据")
            }
            if browsingOutsideCoverage {
                note("\(displayedYear) 年数据暂缺；在线同步仅覆盖今年和明年")
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(CalendarTypography.metadata)
            .foregroundStyle(palette.panel.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
