import Charts
import SwiftUI

private enum WeatherTypography {
    static let location = Font.system(size: 24, weight: .semibold)
    static let temperature = PanelTypography.number(56)
    static let condition = Font.system(size: 16, weight: .semibold)
    static let section = Font.system(size: 14, weight: .semibold)
    static let row = Font.system(size: 13)
    static let reading = PanelTypography.number(13, weight: .medium)
    static let metadata = Font.system(size: 11).monospacedDigit()
    static let axis = Font.system(size: 10, weight: .medium).monospacedDigit()
}

private enum WeatherMetrics {
    static let sectionGap: CGFloat = 14
    static let heroRadius: CGFloat = 16
    static let heroInset: CGFloat = 14
    static let plateRadius: CGFloat = 12
    static let chartHeight: CGFloat = 84
    static let controlHeight: CGFloat = 28
    static let dayHeight: CGFloat = 26
    static let rangeHeight: CGFloat = 4
}

struct WeatherPalette {
    let primary: Color
    let secondary: Color
    let plate: Color
    let hero: Color
    let heroInk: Color
    let heroSecondary: Color
    let heroSymbolFill: Color
    let heroSymbolInk: Color
    let accentMark: Color
    let guide: Color
    let track: Color
    let interval: Color

    init(theme: Theme) {
        let surfaces = theme.inkSurfaces
        let panel = PaletteContrast(against: surfaces)
        primary = panel.text(theme.textPrimary)
        secondary = panel.text(theme.textSecondary)
        plate = theme.insetSurface
        guide = theme.rule
        track = theme.track

        // Keep the temperature block distinct without inverting the active theme.
        hero = PaletteContrast.blend(theme.cardBackground, toward: theme.accent, by: theme.isDark ? 0.08 : 0.06)
        let onHero = PaletteContrast(against: [hero])
        heroInk = onHero.text(theme.textPrimary)
        heroSecondary = onHero.text(theme.textSecondary)
        heroSymbolFill = PaletteContrast.blend(hero, toward: theme.accent, by: 0.12)
        heroSymbolInk = theme.markInk(theme.accent, on: heroSymbolFill)

        // The same accent draws the hourly trace and singles out today's range.
        let marks = PaletteContrast(against: surfaces + [track])
        accentMark = marks.mark(theme.accent)
        interval = marks.mark(theme.textSecondary)
    }
}

struct WeatherPopover: View {
    @ObservedObject var store: WeatherStore
    @State private var showsDetails = false

    var body: some View {
        WeatherPanel(
            snapshot: store.snapshot,
            lastError: store.lastError,
            isLoading: store.isLoading,
            justRefreshed: store.justRefreshed,
            locations: .init(
                autoLocation: store.autoLocation, saved: store.savedLocations, manualSelection: store.manualSelection,
                setAutoLocation: { store.setAutoLocation(true) }, select: store.selectLocation,
            ),
            showsDetails: $showsDetails,
            refresh: { Task { await store.refresh() } },
        )
    }
}

/// Shared by the live popover and the settings sample, which has no weather store.
struct WeatherPanel: View {
    struct Locations {
        let autoLocation: Bool
        let saved: [WeatherLocation]
        let manualSelection: WeatherLocation
        let setAutoLocation: () -> Void
        let select: (WeatherLocation) -> Void
    }

    let snapshot: WeatherSnapshot?
    var lastError: String?
    var isLoading = false
    var justRefreshed = false
    var locations: Locations?
    var previewDate: Date?
    @Binding var showsDetails: Bool
    let refresh: () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let palette = WeatherPalette(theme: theme)
        let detailsVisible = showsDetails
        PopoverPanel(flatBackdrop: true) {
            heading(palette)
        } content: {
            if let snapshot {
                if let previewDate {
                    forecast(snapshot, now: previewDate, showsDetails: detailsVisible, palette: palette)
                } else {
                    TimelineView(.everyMinute) { forecast(snapshot, now: $0.date, showsDetails: detailsVisible, palette: palette) }
                }
            } else {
                placeholder(palette)
            }
        } footer: {
            footer(palette)
        }
        .foregroundStyle(palette.primary)
    }

    // MARK: - Location and actions

    private var locationName: String? {
        if let snapshot {
            return snapshot.location.name
        }
        return locations.map { $0.autoLocation ? "自动定位" : $0.manualSelection.name }
    }

    private func heading(_ palette: WeatherPalette) -> some View {
        HStack(alignment: .bottom, spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                if let locationName {
                    Text(MenuBarModule.weather.title)
                        .font(WeatherTypography.metadata)
                        .tracking(0.5)
                        .foregroundStyle(palette.secondary)
                    locationControl(locationName, palette: palette)
                } else {
                    locationTitle(MenuBarModule.weather.title)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if snapshot != nil {
                PanelDisclosureButton(title: "天气详情", expandedTitle: "收起详情", isExpanded: $showsDetails, compact: false)
                    .fixedSize()
            }
        }
    }

    @ViewBuilder
    private func locationControl(_ name: String, palette: WeatherPalette) -> some View {
        if let locations {
            Menu {
                Button(action: locations.setAutoLocation) {
                    Label("自动定位", systemImage: locations.autoLocation ? "checkmark" : "location")
                }
                if !locations.saved.isEmpty {
                    Divider()
                    ForEach(locations.saved) { city in
                        Button {
                            locations.select(city)
                        } label: {
                            if !locations.autoLocation, city.id == locations.manualSelection.id {
                                Label(city.name, systemImage: "checkmark")
                            } else {
                                Text(city.name)
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    locationTitle(name)
                    Image(systemName: "chevron.down")
                        .font(WeatherTypography.axis.weight(.semibold))
                        .foregroundStyle(palette.secondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: WeatherMetrics.controlHeight)
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .accessibilityLabel("切换预报位置：\(name)")
            .help("切换预报位置：\(name)")
        } else {
            locationTitle(name)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func locationTitle(_ name: String) -> some View {
        Text(verbatim: name)
            .font(WeatherTypography.location)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    // MARK: - Current conditions

    private func forecast(_ snapshot: WeatherSnapshot, now: Date, showsDetails: Bool, palette: WeatherPalette) -> some View {
        VStack(alignment: .leading, spacing: WeatherMetrics.sectionGap) {
            let today = snapshot.dayForecast(on: now)
            VStack(alignment: .leading, spacing: 8) {
                currentConditions(snapshot, today: today, palette: palette)
                if let lastError {
                    notice("正在显示上次天气", symbol: "exclamationmark.triangle.fill", palette: palette)
                        .help(lastError)
                        .accessibilityHint(lastError)
                }
                if showsDetails {
                    weatherDetails(snapshot, today: today, palette: palette)
                } else {
                    conditionsToNote(snapshot, palette: palette)
                }
            }
            WeatherHourlySection(snapshot: snapshot, now: now, palette: palette)
                .id(snapshot.location.id)
            WeatherDailySection(snapshot: snapshot, now: now, palette: palette)
        }
    }

    private func currentConditions(_ snapshot: WeatherSnapshot, today: DayForecast?, palette: WeatherPalette) -> some View {
        let current = snapshot.current
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 0) {
                Text(snapshot.displayTemperature)
                    .font(WeatherTypography.temperature)
                    .tracking(-1.5)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .accessibilityLabel("当前气温 \(snapshot.displayTemperature)")
                Text("体感 \(degrees(current.apparentTemperature))")
                    .font(WeatherTypography.metadata)
                    .foregroundStyle(palette.heroSecondary)
            }
            .layoutPriority(1)

            Spacer(minLength: 0)

            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 8) {
                    Text(current.condition.label)
                        .font(WeatherTypography.condition)
                    Image(systemName: current.condition.symbolName)
                        .symbolRenderingMode(.monochrome)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(palette.heroSymbolInk)
                        .frame(width: 34, height: 34)
                        .background(palette.heroSymbolFill, in: Circle())
                        .accessibilityHidden(true)
                }
                if let today {
                    Text("最高 \(degrees(today.tempMax)) · 最低 \(degrees(today.tempMin))")
                        .font(WeatherTypography.metadata)
                        .foregroundStyle(palette.heroSecondary)
                }
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        }
        .foregroundStyle(palette.heroInk)
        .padding(.horizontal, WeatherMetrics.heroInset)
        .padding(.vertical, 11)
        .background(palette.hero, in: RoundedRectangle(cornerRadius: WeatherMetrics.heroRadius))
    }

    @ViewBuilder
    private func conditionsToNote(_ snapshot: WeatherSnapshot, palette: WeatherPalette) -> some View {
        let strongWind = snapshot.current.windSpeedKmh >= 30
        let pollutedAir = snapshot.airQuality.flatMap { $0.aqi > 100 ? $0 : nil }
        if strongWind || pollutedAir != nil {
            HStack(spacing: 14) {
                if strongWind {
                    notice("风较大 \(windSpeed(snapshot.current))", symbol: "wind", palette: palette)
                }
                if let pollutedAir {
                    notice(airQualityReading(pollutedAir), symbol: "aqi.medium", palette: palette)
                }
            }
        }
    }

    private func weatherDetails(_ snapshot: WeatherSnapshot, today: DayForecast?, palette: WeatherPalette) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 7) {
            GridRow {
                detail("湿度", value: "\(Int(snapshot.current.humidity.rounded()))%", palette: palette)
                detail("风速", value: windSpeed(snapshot.current), palette: palette)
            }
            if today?.sunrise != nil || today?.sunset != nil {
                GridRow {
                    if let sunrise = today?.sunrise {
                        detail("日出", value: snapshot.clockTime(for: sunrise), palette: palette)
                    } else {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical]).accessibilityHidden(true)
                    }
                    if let sunset = today?.sunset {
                        detail("日落", value: snapshot.clockTime(for: sunset), palette: palette)
                    }
                }
            }
            if let airQuality = snapshot.airQuality {
                GridRow {
                    detail("空气质量", value: airQualityReading(airQuality), palette: palette)
                        .gridCellColumns(2)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private func detail(_ label: String, value: String, palette: WeatherPalette) -> some View {
        HStack(spacing: 6) {
            Text(label).foregroundStyle(palette.secondary)
            Spacer(minLength: 0)
            Text(value).font(WeatherTypography.reading)
        }
        .font(WeatherTypography.metadata)
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private func windSpeed(_ current: CurrentWeather) -> String {
        "\(Int(current.windSpeedKmh.rounded())) km/h"
    }

    private func airQualityReading(_ airQuality: AirQuality) -> String {
        "AQI \(airQuality.aqi) · \(airQuality.category)"
    }

    // MARK: - Availability and footer

    private func placeholder(_ palette: WeatherPalette) -> some View {
        VStack(spacing: 7) {
            if isLoading {
                ProgressView().controlSize(.small).accessibilityHidden(true)
            } else {
                Image(systemName: lastError == nil ? "cloud.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(palette.secondary)
                    .accessibilityHidden(true)
            }
            Text(isLoading ? "正在获取天气…" : (lastError == nil ? "暂无天气数据" : "暂时无法获取天气"))
                .font(WeatherTypography.section)
            if !isLoading, let lastError {
                Text(lastError)
                    .font(WeatherTypography.row)
                    .foregroundStyle(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, WeatherMetrics.heroInset)
        .padding(.vertical, 28)
        .frame(maxWidth: .infinity)
        .background(palette.plate, in: RoundedRectangle(cornerRadius: WeatherMetrics.plateRadius))
    }

    private func footer(_ palette: WeatherPalette) -> some View {
        PanelFooter {
            Text(snapshot.map { "更新于 \($0.clockTime(for: $0.fetchedAt))" } ?? "未更新")
                .font(WeatherTypography.metadata)
                .foregroundStyle(palette.secondary)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .help("更新时间按预报地当地时间显示")
            if snapshot?.requiresAppleAttribution == true {
                Link(destination: URL(string: "https://weatherkit.apple.com/legal-attribution.html")!) {
                    Text("Apple Weather")
                        .font(WeatherTypography.axis)
                        .foregroundStyle(palette.secondary)
                }
                .accessibilityLabel("Apple Weather 来源与署名")
            }
        } actions: {
            RefreshButton(isLoading: isLoading, justRefreshed: justRefreshed, action: refresh)
        }
    }
}

private struct WeatherHourlySection: View {
    let snapshot: WeatherSnapshot
    let now: Date
    let palette: WeatherPalette
    @Environment(\.timeZone) private var systemTimeZone
    @State private var hoveredHour: Date?

    var body: some View {
        let trend = WeatherTemperatureTrend(hours: snapshot.hourly, relativeTo: now)
        let selected = trend?.hours.first { $0.date == hoveredHour }
        let hint = snapshot.precipitationHint(relativeTo: now)
        let usesLocalTime = snapshot.timeZone.secondsFromGMT(for: now) != systemTimeZone.secondsFromGMT(for: now)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                sectionTitle("未来 24 小时")
                if usesLocalTime, trend != nil {
                    Text("当地时间")
                        .font(WeatherTypography.metadata)
                        .foregroundStyle(palette.secondary)
                }
                Spacer(minLength: 0)
                if let trend {
                    trendReading(trend, selected: selected)
                        .font(WeatherTypography.metadata)
                        .foregroundStyle(palette.secondary)
                }
            }
            if let hint {
                notice(hint, symbol: "drop.fill", palette: palette)
            }
            if let trend {
                chart(trend, selected: selected)
            } else {
                Text("暂无小时预报")
                    .font(WeatherTypography.metadata)
                    .foregroundStyle(palette.secondary)
            }
        }
    }

    @ViewBuilder
    private func trendReading(_ trend: WeatherTemperatureTrend, selected: HourPoint?) -> some View {
        if let selected {
            let time = snapshot.clockTime(for: selected.date)
            let temperature = degrees(selected.temperature)
            Text("\(time) · \(temperature)")
                .accessibilityLabel("\(time) 气温 \(temperature)")
        } else {
            let low = degrees(trend.coldest.temperature)
            let high = degrees(trend.warmest.temperature)
            Text(low == high ? low : "\(low) – \(high)")
                .accessibilityLabel("最低 \(low)，最高 \(high)")
        }
    }

    private func chart(_ trend: WeatherTemperatureTrend, selected: HourPoint?) -> some View {
        Chart {
            if let selected {
                RuleMark(x: .value("时间", selected.date))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    .foregroundStyle(palette.secondary)
                    .accessibilityHidden(true)
            }
            ForEach(trend.hours) { point in
                LineMark(x: .value("时间", point.date), y: .value("气温", point.temperature))
                    .foregroundStyle(palette.accentMark)
                    .lineStyle(StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            }
            temperaturePoint(trend.coldest)
            let hasDistinctExtremes = trend.warmest.temperature != trend.coldest.temperature
            if hasDistinctExtremes {
                temperaturePoint(trend.warmest)
            }
            if let selected, selected.id != trend.coldest.id, !hasDistinctExtremes || selected.id != trend.warmest.id {
                temperaturePoint(selected)
            }
        }
        .chartXScale(domain: trend.timeDomain, range: .plotDimension(padding: 16))
        .chartYScale(domain: trend.temperatureDomain)
        .chartXAxis {
            AxisMarks(values: trend.timeTicks) { value in
                AxisValueLabel {
                    if let date = value.as(Date.self) {
                        Text(snapshot.clockTime(for: date))
                            .font(WeatherTypography.axis)
                            .foregroundStyle(palette.secondary)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: trend.temperatureTicks) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.65))
                    .foregroundStyle(palette.guide)
                AxisValueLabel {
                    if let temperature = value.as(Double.self) {
                        Text(degrees(temperature))
                            .font(WeatherTypography.axis)
                            .foregroundStyle(palette.secondary)
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Color.clear
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        let hour: Date? = if case let .active(location) = phase, let plot = proxy.plotFrame {
                            hourUnderPointer(location, in: geometry[plot], proxy: proxy, trend: trend)
                        } else {
                            nil
                        }
                        if hoveredHour != hour {
                            hoveredHour = hour
                        }
                    }
                    .accessibilityHidden(true)
            }
        }
        .accessibilityLabel("逐小时气温趋势")
        .frame(height: WeatherMetrics.chartHeight)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.plate, in: RoundedRectangle(cornerRadius: WeatherMetrics.plateRadius))
    }

    private func hourUnderPointer(_ location: CGPoint, in plot: CGRect, proxy: ChartProxy, trend: WeatherTemperatureTrend) -> Date? {
        guard plot.contains(location), let time = proxy.value(atX: location.x - plot.minX, as: Date.self) else { return nil }
        return trend.nearestHour(to: time)?.date
    }

    private func temperaturePoint(_ point: HourPoint) -> some ChartContent {
        PointMark(x: .value("时间", point.date), y: .value("气温", point.temperature))
            .foregroundStyle(palette.primary)
            .symbolSize(22)
            .accessibilityHidden(true)
    }
}

private struct WeatherDailySection: View {
    let snapshot: WeatherSnapshot
    let now: Date
    let palette: WeatherPalette

    var body: some View {
        let dayStart = snapshot.calendar.startOfDay(for: now)
        let days = snapshot.daily.filter { $0.date >= dayStart && $0.tempMin.isFinite && $0.tempMax.isFinite }
        VStack(alignment: .leading, spacing: 4) {
            sectionTitle("未来 7 天")
            if let scale = WeatherWeekScale(days: days) {
                VStack(spacing: 0) {
                    ForEach(days) { day in
                        row(day, interval: scale.interval(for: day))
                    }
                }
            } else {
                Text("暂无每日预报")
                    .font(WeatherTypography.metadata)
                    .foregroundStyle(palette.secondary)
            }
        }
    }

    private func row(_ day: DayForecast, interval: ClosedRange<Double>) -> some View {
        let isToday = snapshot.calendar.isDate(day.date, inSameDayAs: now)
        return HStack(spacing: 8) {
            Text(snapshot.dayLabel(for: day.date, relativeTo: now))
                .font(WeatherTypography.row.weight(isToday ? .semibold : .regular))
                .frame(width: 36, alignment: .leading)
            Image(systemName: day.condition.symbolName)
                .symbolRenderingMode(.monochrome)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 19)
                .accessibilityLabel(day.condition.label)
            precipitation(day.precipProbability)
                .frame(width: 40, alignment: .leading)
            Text(degrees(day.tempMin))
                .foregroundStyle(palette.secondary)
                .frame(width: 31, alignment: .trailing)
                .accessibilityLabel("最低 \(degrees(day.tempMin))")
            rangeBar(interval, accent: isToday)
            Text(degrees(day.tempMax))
                .frame(width: 31, alignment: .trailing)
                .accessibilityLabel("最高 \(degrees(day.tempMax))")
        }
        .font(WeatherTypography.reading)
        .lineLimit(1)
        .frame(minHeight: WeatherMetrics.dayHeight)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func precipitation(_ probability: Int?) -> some View {
        if let probability, (30 ... 100).contains(probability) {
            HStack(spacing: 3) {
                Image(systemName: "drop.fill").font(.system(size: 8)).accessibilityHidden(true)
                Text("\(probability)%").accessibilityLabel("降水概率 \(probability)%")
            }
            .font(WeatherTypography.axis)
            .foregroundStyle(palette.secondary)
        } else {
            Color.clear.frame(height: 1).accessibilityHidden(true)
        }
    }

    private func rangeBar(_ interval: ClosedRange<Double>, accent: Bool) -> some View {
        GeometryReader { geometry in
            let dot = min(WeatherMetrics.rangeHeight, geometry.size.width)
            // Capsule centers, not edges, represent the two endpoints. A
            // zero-width interval is a dot rather than an exaggerated bar.
            let width = geometry.size.width - dot
            ZStack(alignment: .leading) {
                Capsule().fill(palette.track)
                Capsule().fill(accent ? palette.accentMark : palette.interval)
                    .frame(width: width * (interval.upperBound - interval.lowerBound) + dot)
                    .offset(x: width * interval.lowerBound)
            }
        }
        .frame(height: WeatherMetrics.rangeHeight)
        .accessibilityHidden(true)
    }
}

private func sectionTitle(_ title: String) -> some View {
    Text(title)
        .font(WeatherTypography.section)
        .accessibilityAddTraits(.isHeader)
}

private func notice(_ title: String, symbol: String, palette: WeatherPalette) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 5) {
        Image(systemName: symbol).accessibilityHidden(true)
        Text(title).fixedSize(horizontal: false, vertical: true)
    }
    .font(WeatherTypography.metadata)
    .foregroundStyle(palette.secondary)
}

private func degrees(_ temperature: Double) -> String {
    "\(Int(temperature.rounded()))°"
}

struct WeatherAppearancePreview: View {
    @State private var refreshCount = 0
    @State private var justRefreshed = false
    @State private var showsDetails = false

    var body: some View {
        var snapshot = Self.sample
        if refreshCount > 0 {
            snapshot.fetchedAt = Self.sampleDate
        }
        return WeatherPanel(snapshot: snapshot, justRefreshed: justRefreshed, previewDate: Self.sampleDate, showsDetails: $showsDetails) {
            refreshCount += 1
            justRefreshed = true
        }
        .task(id: refreshCount) { [count = refreshCount] in
            guard count > 0 else { return }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard count == refreshCount else { return }
            justRefreshed = false
        }
    }

    // 10:20 in the example city; the forecast and clock stay in sync even
    // when the settings window is left open or the Mac is in another zone.
    static let sampleDate = Date(timeIntervalSince1970: 1_749_954_000)
    static let sample: WeatherSnapshot = {
        let zone = TimeZone(identifier: "Asia/Shanghai") ?? .gmt
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let today = calendar.startOfDay(for: sampleDate)
        let nextHour = calendar.dateInterval(of: .hour, for: sampleDate)?.end ?? sampleDate
        let temperatures: [Double] = [24, 25, 26, 26, 25, 24, 23, 22, 21, 21, 20, 20, 19, 19, 18, 18, 18, 19, 20, 21, 22, 23, 24, 25]
        let days: [(WeatherCondition, Double, Double, Int)] = [
            (.partlyCloudy, 18, 26, 65), (.clear, 19, 27, 10), (.rain, 18, 24, 75),
            (.overcast, 17, 23, 25), (.partlyCloudy, 17, 25, 10), (.clear, 19, 27, 5), (.clear, 20, 28, 5),
        ]
        return WeatherSnapshot(
            location: .init(name: "北京", latitude: 39.9042, longitude: 116.4074, timeZone: zone),
            timeZone: zone,
            current: .init(temperature: 23, apparentTemperature: 24, humidity: 62, windSpeedKmh: 12, condition: .partlyCloudy),
            hourly: temperatures.enumerated().map { hour, temperature in
                let rain = (4 ... 6).contains(hour)
                return HourPoint(date: nextHour + Double(hour * 3600), temperature: temperature, precipProbability: rain ? 65 : 10, condition: rain ? .rain : .partlyCloudy)
            },
            daily: days.enumerated().map { index, forecast in
                let day = today + Double(index * 86400)
                return DayForecast(
                    date: day, condition: forecast.0, tempMin: forecast.1, tempMax: forecast.2, precipProbability: forecast.3,
                    sunrise: day + Double(5 * 3600 + 42 * 60), sunset: day + Double(19 * 3600 + 9 * 60),
                )
            },
            fetchedAt: sampleDate - 12 * 60,
            airQuality: .init(aqi: 42, pm25: 8),
        )
    }()
}
