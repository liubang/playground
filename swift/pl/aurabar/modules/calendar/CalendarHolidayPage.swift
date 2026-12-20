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
        return VStack(alignment: .leading, spacing: 13) {
            if let next = blocks.first {
                holidaySummary(next)
                if blocks.count > 1 {
                    VStack(alignment: .leading, spacing: 4) {
                        PanelSectionTitle("之后的假期")
                        ForEach(blocks.dropFirst(), id: \.start) { block in
                            holidayRow(block)
                        }
                    }
                    .padding(.horizontal, 4)
                }
            } else {
                PanelCard {
                    PanelSectionTitle("下个假期")
                    Text("暂无已知的假期安排")
                        .font(.caption)
                        .foregroundStyle(palette.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                PanelSectionTitle("近期补班")
                if workdays.isEmpty {
                    Text("暂无已知的补班安排")
                        .font(.caption)
                        .foregroundStyle(palette.secondary)
                } else {
                    ForEach(workdays, id: \.date) { workday in
                        workdayRow(workday)
                    }
                }
            }
            .padding(.horizontal, 4)
            PanelRule()
            syncSection
                .padding(.horizontal, 4)
        }
        .foregroundStyle(palette.primary)
    }

    private func holidaySummary(_ holiday: Holidays.HolidayBlock) -> some View {
        let delta = holiday.daysUntil(from: today, calendar: calendar)
        let duration = holiday.days(in: calendar)
        let context = delta > 0 ? "下个假期" : "假期中"
        let dates = holiday.dateRangeLabel(relativeTo: today, calendar: calendar)
        let timing = delta > 0 ? "还有 \(delta) 天" : "第 \(1 - delta) 天"
        return Button {
            onSelect(holiday.start)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(context).foregroundStyle(palette.secondary)
                    Spacer(minLength: 8)
                    Text(timing)
                        .fontWeight(.semibold)
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(palette.selectionSurface, in: Capsule())
                }
                .font(.caption.monospacedDigit())
                HStack(spacing: 8) {
                    Text(holiday.name)
                        .font(.system(size: 22, weight: .semibold))
                    Spacer(minLength: 0)
                    chevron
                }
                Text("\(dates) · 共 \(duration) 天")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(PanelMetrics.cardInset)
        }
        .buttonStyle(.panelCard)
        .help("在月历中查看\(holiday.name)")
        .accessibilityLabel("\(context)，\(holiday.name)，\(timing)，\(dates)，共 \(duration) 天")
        .accessibilityHint("在月历中定位假期首日")
    }

    private func holidayRow(_ holiday: Holidays.HolidayBlock) -> some View {
        let dates = holiday.dateRangeLabel(relativeTo: today, calendar: calendar)
        let duration = holiday.days(in: calendar)
        let timing = "\(holiday.daysUntil(from: today, calendar: calendar)) 天后"
        return Button {
            onSelect(holiday.start)
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(holiday.name)
                        .font(.callout.weight(.medium))
                    Text("\(dates) · 共 \(duration) 天")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(palette.annotation)
                }
                Spacer(minLength: 6)
                Text(timing)
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(palette.accent)
                chevron
            }
            .frame(minHeight: 32)
        }
        .buttonStyle(.hoverablePlain)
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
            HStack(spacing: 7) {
                Text("班")
                    .foregroundStyle(palette.work)
                Text("\(title) · \(weekday)")
                    .monospacedDigit()
                Spacer(minLength: 0)
                Text(workday.holidayName)
                    .foregroundStyle(palette.secondary)
                    .lineLimit(1)
                chevron
            }
            .font(.caption)
            .frame(minHeight: 21)
        }
        .buttonStyle(.hoverablePlain)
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
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    PanelSectionTitle("节假日数据")
                    Text(feedback.title)
                        .font(.caption)
                        .foregroundStyle(palette.secondary)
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
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accent)
                    .frame(minHeight: 23)
                }
                .buttonStyle(.hoverablePlain)
                .background(palette.selectionSurface, in: RoundedRectangle(cornerRadius: 6))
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
            .font(.caption)
            .foregroundStyle(palette.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(palette.secondary)
            .accessibilityHidden(true)
    }
}
