import Charts
import SwiftUI

extension AirQuality {
    /// US EPA AQI category, 优 → 严重.
    var category: String {
        switch aqi {
        case ...50: "优"
        case ...100: "良"
        case ...150: "轻度"
        case ...200: "中度"
        case ...300: "重度"
        default: "严重"
        }
    }

    /// Semantic color per Everforest: green ok, yellow moderate, orange
    /// light pollution, red beyond.
    func color(_ theme: Theme) -> Color {
        switch aqi {
        case ...50: theme.ok
        case ...100: theme.warning
        case ...150: theme.orange
        default: theme.rest
        }
    }
}

extension WeatherCondition {
    /// Semantic color per Everforest: warm yellow sun, teal rain, aqua
    /// snow, muted grays for gloom, red thunder.
    func color(_ theme: Theme) -> Color {
        switch self {
        case .clear: theme.warning
        case .partlyCloudy: theme.orange
        case .overcast, .fog, .haze: theme.textSecondary
        case .drizzle, .rain, .heavyRain: theme.accent
        case .sleet, .snow, .hail: theme.aqua
        case .thunder: theme.rest
        case .unknown: theme.textSecondary
        }
    }
}

/// The popover shown when the weather menu bar item is clicked: a
/// current-conditions card, a 24h temperature curve with precipitation
/// hints, a 7-day forecast list and a compact footer.
struct WeatherPopover: View {
    @ObservedObject var store: WeatherStore
    @State private var showsDetails = false

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        PopoverPanel {
            PanelHeader(
                title: MenuBarModule.weather.title, subtitle: "实时天气与预报",
                symbol: MenuBarModule.weather.symbol, color: MenuBarModule.weather.panelColor(in: theme),
            )
        } content: {
            if let snapshot = store.snapshot {
                TimelineView(.everyMinute) { context in
                    VStack(alignment: .leading, spacing: PanelMetrics.sectionGap) {
                        if let error = store.lastError {
                            PanelCard { staleForecastNotice(error) }
                        }
                        currentCard(snapshot, now: context.date)
                        hourlySection(snapshot, now: context.date)
                        dailySection(snapshot, now: context.date)
                    }
                }
            } else {
                PanelCard { placeholder }
            }
        } footer: {
            footer
        }
    }

    // MARK: - Current conditions

    private func currentCard(_ snapshot: WeatherSnapshot, now: Date) -> some View {
        let current = snapshot.current
        let today = snapshot.dayForecast(on: now)
        return PanelCard {
            HStack(spacing: 4) {
                locationMenu(snapshot)
                Spacer(minLength: 8)
                PanelDisclosureButton(title: "天气详情", expandedTitle: "收起详情", isExpanded: $showsDetails)
            }

            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(snapshot.displayTemperature)
                        .font(PanelTypography.number(46))
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .accessibilityLabel("当前气温 \(snapshot.displayTemperature)")
                    Text("体感 \(Int(current.apparentTemperature.rounded()))°")
                        .font(PanelTypography.caption)
                        .foregroundStyle(theme.textSecondary)
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 6) {
                    HStack(spacing: 7) {
                        Text(current.condition.label)
                            .font(PanelTypography.label)
                        PanelSymbolBadge(symbol: current.condition.symbolName, color: current.condition.color(theme), size: 40)
                    }
                    if let today {
                        Text("高 \(Int(today.tempMax.rounded()))° · 低 \(Int(today.tempMin.rounded()))°")
                            .font(PanelTypography.caption)
                            .foregroundStyle(theme.textSecondary)
                            .accessibilityLabel("今日最高 \(Int(today.tempMax.rounded()))°，最低 \(Int(today.tempMin.rounded()))°")
                    }
                }
            }
            .monospacedDigit()

            if showsDetails {
                weatherDetails(snapshot, today: today)
            } else {
                conditionsToNote(snapshot)
            }
        }
    }

    @ViewBuilder
    private func conditionsToNote(_ snapshot: WeatherSnapshot) -> some View {
        let strongWind = snapshot.current.windSpeedKmh >= 30
        let pollutedAir = snapshot.airQuality.flatMap { $0.aqi > 100 ? $0 : nil }
        if strongWind || pollutedAir != nil {
            HStack(spacing: 12) {
                if strongWind {
                    Label("风较大 \(Int(snapshot.current.windSpeedKmh.rounded())) km/h", systemImage: "wind")
                }
                if let pollutedAir {
                    airQualityLabel(pollutedAir)
                }
            }
            .font(.caption)
            .monospacedDigit()
            .padding(.top, 2)
        }
    }

    private func weatherDetails(_ snapshot: WeatherSnapshot, today: DayForecast?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            PanelRule()
            HStack(spacing: 12) {
                Label("湿度 \(Int(snapshot.current.humidity.rounded()))%", systemImage: "humidity")
                Label("风速 \(Int(snapshot.current.windSpeedKmh.rounded())) km/h", systemImage: "wind")
            }
            if today?.sunrise != nil || today?.sunset != nil {
                HStack(spacing: 12) {
                    if let sunrise = today?.sunrise {
                        Label("日出 \(snapshot.clockTime(for: sunrise))", systemImage: "sunrise")
                    }
                    if let sunset = today?.sunset {
                        Label("日落 \(snapshot.clockTime(for: sunset))", systemImage: "sunset")
                    }
                }
            }
            if let airQuality = snapshot.airQuality {
                airQualityLabel(airQuality)
            }
        }
        .font(.caption)
        .monospacedDigit()
    }

    private func airQualityLabel(_ airQuality: AirQuality) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(theme.markInk(airQuality.color(theme)))
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text("AQI \(airQuality.aqi) · \(airQuality.category)")
        }
    }

    /// Location name with a quick-switch dropdown: auto-location plus
    /// every saved city.
    private func locationMenu(_ snapshot: WeatherSnapshot) -> some View {
        Menu {
            Button {
                store.setAutoLocation(true)
            } label: {
                HStack {
                    Label("自动定位", systemImage: "location")
                    if store.autoLocation {
                        Image(systemName: "checkmark")
                    }
                }
            }
            if !store.savedLocations.isEmpty {
                Divider()
                ForEach(store.savedLocations) { loc in
                    Button {
                        store.selectLocation(loc)
                    } label: {
                        HStack {
                            Text(loc.name)
                            if loc.id == snapshot.location.id, !store.autoLocation {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(snapshot.location.name)
                    .font(PanelTypography.section)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(theme.textSecondary)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
    }

    // MARK: - 24h curve

    private func hourlySection(_ snapshot: WeatherSnapshot, now: Date) -> some View {
        let hours = snapshot.hourly.filter { $0.date >= now }
        return PanelCard {
            HStack {
                PanelSectionTitle("未来 24 小时")
                Spacer()
                if snapshot.timeZone.secondsFromGMT(for: now) != TimeZone.current.secondsFromGMT(for: now) {
                    Text("当地时间")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                }
            }
            if let hint = snapshot.precipitationHint(relativeTo: now) {
                PanelBadge(title: hint, symbol: "drop.fill", color: theme.accent)
            }
            if hours.isEmpty {
                Text("暂无小时预报")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
            } else {
                temperatureChart(hours, snapshot: snapshot)
            }
        }
    }

    private func temperatureChart(_ hours: [HourPoint], snapshot: WeatherSnapshot) -> some View {
        let high = hours.max { $0.temperature < $1.temperature }
        let low = hours.min { $0.temperature < $1.temperature }
        let line = theme.chartInk(theme.accent, over: theme.accent)
        return Chart {
            ForEach(hours) { point in
                AreaMark(
                    x: .value("时间", point.date),
                    y: .value("温度", point.temperature),
                )
                .interpolationMethod(.catmullRom)
                .foregroundStyle(
                    LinearGradient(
                        gradient: theme.chartFill(theme.accent),
                        startPoint: .top,
                        endPoint: .bottom,
                    ),
                )
                LineMark(
                    x: .value("时间", point.date),
                    y: .value("温度", point.temperature),
                )
                .interpolationMethod(.catmullRom)
                .foregroundStyle(LinearGradient(gradient: line.line, startPoint: .leading, endPoint: .trailing))
                .alignsMarkStylesWithPlotArea()
                .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            }
            if let high {
                PointMark(
                    x: .value("时间", high.date),
                    y: .value("温度", high.temperature),
                )
                .foregroundStyle(theme.chartInk(theme.orange, over: theme.accent).mark)
                .symbolSize(18)
                .annotation(position: .top, spacing: 1) {
                    Text("\(Int(high.temperature.rounded()))°")
                        .font(PanelTypography.chartLabel)
                        .foregroundStyle(theme.textPrimary)
                        .padding(.horizontal, 3)
                        .background(theme.insetSurface, in: Capsule())
                }
            }
            if let low, low.temperature != high?.temperature {
                PointMark(
                    x: .value("时间", low.date),
                    y: .value("温度", low.temperature),
                )
                .foregroundStyle(theme.chartInk(theme.aqua, over: theme.accent).mark)
                .symbolSize(18)
                .annotation(position: .bottom, spacing: 1) {
                    Text("\(Int(low.temperature.rounded()))°")
                        .font(PanelTypography.chartLabel)
                        .foregroundStyle(theme.textPrimary)
                        .padding(.horizontal, 3)
                        .background(theme.insetSurface, in: Capsule())
                }
            }
        }
        .chartYAxis(.hidden)
        .chartXAxis {
            AxisMarks(values: .stride(by: .hour, count: 6, calendar: snapshot.calendar)) { value in
                AxisValueLabel {
                    if let date = value.as(Date.self) {
                        Text(snapshot.hourLabel(for: date))
                            .font(PanelTypography.chartLabel)
                            .foregroundStyle(theme.textSecondary)
                    }
                }
            }
        }
        .frame(height: 84)
        .padding(7)
        .background(theme.insetSurface, in: RoundedRectangle(cornerRadius: PanelMetrics.insetRadius))
    }

    // MARK: - 7-day outlook

    private func dailySection(_ snapshot: WeatherSnapshot, now: Date) -> some View {
        let localDayStart = snapshot.calendar.startOfDay(for: now)
        let days = snapshot.daily.filter { $0.date >= localDayStart }
        let weekMin = days.map(\.tempMin).min() ?? 0
        let weekMax = days.map(\.tempMax).max() ?? 1
        return PanelCard {
            PanelSectionTitle("未来 7 天")
            if days.isEmpty {
                Text("暂无每日预报")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
            }
            ForEach(days) { day in
                HStack(spacing: 8) {
                    Text(snapshot.dayLabel(for: day.date, relativeTo: now))
                        .font(PanelTypography.label)
                        .frame(width: 38, alignment: .leading)
                    Image(systemName: day.condition.symbolName)
                        .foregroundStyle(theme.markInk(day.condition.color(theme)))
                        .frame(width: 18)
                        .accessibilityLabel(day.condition.label)
                    HStack(spacing: 2) {
                        if let probability = day.precipProbability, (30 ... 100).contains(probability) {
                            Image(systemName: "drop.fill")
                                .font(.system(size: 7))
                                .foregroundStyle(theme.markInk(theme.accent))
                                .accessibilityHidden(true)
                            Text("\(probability)%")
                                .accessibilityLabel("降水概率 \(probability)%")
                        }
                    }
                    .font(.caption2)
                    .frame(width: 36, alignment: .leading)
                    Text("\(Int(day.tempMin.rounded()))°")
                        .font(PanelTypography.rowValue)
                        .foregroundStyle(theme.textSecondary)
                        .frame(width: 35, alignment: .trailing)
                        .accessibilityLabel("最低 \(Int(day.tempMin.rounded()))°")
                    rangeBar(day, weekMin: weekMin, weekMax: weekMax)
                    Text("\(Int(day.tempMax.rounded()))°")
                        .font(PanelTypography.rowValue)
                        .frame(width: 35, alignment: .trailing)
                        .accessibilityLabel("最高 \(Int(day.tempMax.rounded()))°")
                }
                .font(.callout)
                .monospacedDigit()
                .frame(minHeight: 17)
            }
        }
    }

    /// iOS-Weather-style temperature range bar: the day's [min, max]
    /// interval positioned within the week's overall span.
    private func rangeBar(_ day: DayForecast, weekMin: Double, weekMax: Double) -> some View {
        let span = max(weekMax - weekMin, 1)
        let start = (day.tempMin - weekMin) / span
        let length = max((day.tempMax - day.tempMin) / span, 0.06)
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(theme.track)
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [theme.gaugeInk(theme.aqua), theme.gaugeInk(theme.orange)],
                            startPoint: .leading,
                            endPoint: .trailing,
                        ),
                    )
                    .frame(width: geo.size.width * length)
                    .offset(x: geo.size.width * min(start, 1 - length))
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }

    // MARK: - Data availability

    private func staleForecastNotice(_ error: String) -> some View {
        Label {
            Text("正在显示上次天气")
        } icon: {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(theme.markInk(theme.warning))
        }
        .font(.caption)
        .help(error)
        .accessibilityHint(error)
    }

    private var placeholder: some View {
        HStack(spacing: 8) {
            if store.isLoading {
                ProgressView().controlSize(.small)
                Text("正在获取天气…")
            } else {
                Image(systemName: "exclamationmark.triangle")
                Text(store.lastError ?? "暂无数据")
            }
        }
        .font(.callout)
        .foregroundStyle(theme.textSecondary)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 28)
    }

    // MARK: - Footer

    private var footer: some View {
        PanelFooter {
            Text(store.snapshot.map { "更新于 \($0.clockTime(for: $0.fetchedAt))" } ?? "未更新")
                .font(.caption.monospacedDigit())
                .foregroundStyle(theme.textSecondary)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .help("更新时间按预报地当地时间显示")
            // WeatherKit's terms require visible attribution with a link
            // to the legal attribution page while its data is shown.
            if store.providerKind == .apple {
                Link(" Weather", destination: URL(
                    string: "https://weatherkit.apple.com/legal-attribution.html",
                )!)
                    .font(.caption2)
                    .foregroundStyle(theme.textSecondary)
            }
        } actions: {
            RefreshButton(isLoading: store.isLoading, justRefreshed: store.justRefreshed) {
                Task { await store.refresh() }
            }
        }
    }
}
