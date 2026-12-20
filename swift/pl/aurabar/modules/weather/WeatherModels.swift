import Foundation

/// A resolved place to fetch weather for. Codable so it persists in
/// UserDefaults once resolved from a city name.
struct WeatherLocation: Equatable, Sendable, Codable, Identifiable {
    var name: String
    var latitude: Double
    var longitude: Double
    /// Geocoder metadata; older saved locations may not have it.
    var timeZone: TimeZone?

    var id: String {
        "\(latitude),\(longitude)"
    }
}

/// Unified weather condition across providers. Open-Meteo's WMO codes and
/// 和风天气's icon codes both map onto this set.
enum WeatherCondition: String, Sendable, Equatable, Codable {
    case clear
    case partlyCloudy
    case overcast
    case fog
    case haze
    case drizzle
    case rain
    case heavyRain
    case sleet
    case snow
    case thunder
    case hail
    case unknown

    var label: String {
        switch self {
        case .clear: "晴"
        case .partlyCloudy: "多云"
        case .overcast: "阴"
        case .fog: "雾"
        case .haze: "霾"
        case .drizzle: "毛毛雨"
        case .rain: "雨"
        case .heavyRain: "大雨"
        case .sleet: "雨夹雪"
        case .snow: "雪"
        case .thunder: "雷阵雨"
        case .hail: "冰雹"
        case .unknown: "未知"
        }
    }

    var isPrecipitating: Bool {
        switch self {
        case .drizzle, .rain, .heavyRain, .sleet, .snow, .thunder, .hail: true
        case .clear, .partlyCloudy, .overcast, .fog, .haze, .unknown: false
        }
    }

    /// SF Symbol used in the menu bar and the popover. Rendered as a
    /// template image in the menu bar, tinted per-condition in the popover.
    var symbolName: String {
        switch self {
        case .clear: "sun.max.fill"
        case .partlyCloudy: "cloud.sun.fill"
        case .overcast: "cloud.fill"
        case .fog: "cloud.fog.fill"
        case .haze: "sun.haze.fill"
        case .drizzle: "cloud.drizzle.fill"
        case .rain: "cloud.rain.fill"
        case .heavyRain: "cloud.heavyrain.fill"
        case .sleet: "cloud.sleet.fill"
        case .snow: "cloud.snow.fill"
        case .thunder: "cloud.bolt.rain.fill"
        case .hail: "cloud.hail.fill"
        case .unknown: "questionmark"
        }
    }
}

struct CurrentWeather: Equatable, Sendable {
    /// °C.
    var temperature: Double
    /// °C.
    var apparentTemperature: Double
    /// Percent, 0-100.
    var humidity: Double
    var windSpeedKmh: Double
    var condition: WeatherCondition
}

struct HourPoint: Equatable, Sendable, Identifiable {
    var date: Date
    /// °C.
    var temperature: Double
    /// Percent 0-100, when the provider offers it.
    var precipProbability: Int?
    var condition: WeatherCondition

    fileprivate var validPrecipProbability: Int? {
        guard let precipProbability, (0 ... 100).contains(precipProbability) else { return nil }
        return precipProbability
    }

    var id: Date {
        date
    }
}

struct DayForecast: Equatable, Sendable, Identifiable {
    var date: Date
    var condition: WeatherCondition
    /// °C.
    var tempMin: Double
    /// °C.
    var tempMax: Double
    /// Percent 0-100, when the provider offers it.
    var precipProbability: Int?
    var sunrise: Date?
    var sunset: Date?

    var id: Date {
        date
    }
}

/// Air quality reading, US EPA AQI scale (Open-Meteo air-quality API).
struct AirQuality: Equatable, Sendable {
    /// US EPA AQI.
    var aqi: Int
    /// µg/m³.
    var pm25: Double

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
}

/// One full fetch result: current conditions, the next 24 hourly points
/// and a 7-day outlook.
struct WeatherSnapshot: Equatable, Sendable {
    var location: WeatherLocation
    var timeZone: TimeZone
    var current: CurrentWeather
    var hourly: [HourPoint]
    var daily: [DayForecast]
    var fetchedAt: Date
    /// Best-effort extra; only Open-Meteo provides it for now.
    var airQuality: AirQuality?
    /// The attribution follows the displayed snapshot, even after a provider switch.
    var requiresAppleAttribution = false

    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    func dayForecast(on date: Date) -> DayForecast? {
        let calendar = calendar
        return daily.first { calendar.isDate($0.date, inSameDayAs: date) }
    }

    func dayLabel(for date: Date, relativeTo now: Date) -> String {
        let calendar = calendar
        if calendar.isDate(date, inSameDayAs: now) {
            return "今天"
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)),
           calendar.isDate(date, inSameDayAs: tomorrow)
        {
            return "明天"
        }
        let names = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        return names[calendar.component(.weekday, from: date) - 1]
    }

    func clockTime(for date: Date) -> String {
        let calendar = calendar
        return String(
            format: "%02d:%02d",
            calendar.component(.hour, from: date),
            calendar.component(.minute, from: date),
        )
    }

    func hourLabel(for date: Date) -> String {
        let calendar = calendar
        if calendar.component(.minute, from: date) == 0 {
            return "\(calendar.component(.hour, from: date)) 时"
        }
        return clockTime(for: date)
    }

    /// Keep the nearest actionable hour, not the highest chance later in the day.
    /// Without a probability, report the forecast condition rather than guessing a percentage.
    func precipitationHint(relativeTo now: Date) -> String? {
        let window = now ... now.addingTimeInterval(6 * 60 * 60)
        let next = hourly.filter { point in
            guard window.contains(point.date) else { return false }
            if let probability = point.validPrecipProbability {
                return probability >= 50
            }
            return point.condition.isPrecipitating
        }.min { $0.date < $1.date }
        guard let next else { return nil }

        let clock = hourLabel(for: next.date)
        let time = calendar.isDate(next.date, inSameDayAs: now)
            ? clock : "\(dayLabel(for: next.date, relativeTo: now)) \(clock)"
        if let probability = next.validPrecipProbability {
            return "\(time) · 降水概率 \(probability)%"
        }
        return "\(time) · 预报：\(next.condition.label)"
    }

    /// "23°" — the menu-bar label rendering of the current temperature.
    var displayTemperature: String {
        "\(Int(current.temperature.rounded()))°"
    }
}

// MARK: - Forecast presentation

struct WeatherTemperatureTrend {
    let hours: [HourPoint]
    let coldest: HourPoint
    let warmest: HourPoint
    let timeTicks: [Date]
    let timeDomain: ClosedRange<Date>
    let temperatureTicks: [Double]
    let temperatureDomain: ClosedRange<Double>

    init?(hours: [HourPoint], relativeTo now: Date) {
        var seen: Set<Date> = []
        let upcoming = hours.filter {
            $0.date >= now && $0.temperature.isFinite && seen.insert($0.date).inserted
        }.sorted { $0.date < $1.date }
        guard let first = upcoming.first, let last = upcoming.last,
              let coldest = upcoming.min(by: { $0.temperature < $1.temperature }),
              let warmest = upcoming.max(by: { $0.temperature < $1.temperature })
        else { return nil }
        self.hours = upcoming
        self.coldest = coldest
        self.warmest = warmest

        let tickCount = min(4, upcoming.count)
        if tickCount == 1 {
            timeTicks = [first.date]
            timeDomain = (first.date - 1800) ... (first.date + 1800)
        } else {
            let gap = last.date.timeIntervalSince(first.date) / Double(tickCount - 1)
            var ticks = [first.date]
            var previous = first.date
            for index in 1 ..< tickCount - 1 {
                let target = first.date.addingTimeInterval(Double(index) * gap)
                guard let tick = Self.closestHour(in: upcoming, to: target)?.date else { continue }
                // Avoid colliding labels if a partial response has a large gap.
                if tick.timeIntervalSince(previous) >= gap * 0.65, last.date.timeIntervalSince(tick) >= gap * 0.65 {
                    ticks.append(tick)
                    previous = tick
                }
            }
            timeTicks = ticks + [last.date]
            timeDomain = first.date ... last.date
        }

        // Whole-degree guides stay useful on a flat forecast and leave room for the extrema dots.
        let low = coldest.temperature
        let high = warmest.temperature
        let center = ((low + high) / 2).rounded()
        let step = max(2, ceil(max(center - low, high - center)))
        temperatureTicks = [center - step, center, center + step]
        temperatureDomain = (center - 1.25 * step) ... (center + 1.25 * step)
    }

    func nearestHour(to date: Date) -> HourPoint? {
        Self.closestHour(in: hours, to: date)
    }

    private static func closestHour(in hours: [HourPoint], to date: Date) -> HourPoint? {
        hours.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
    }
}

struct WeatherWeekScale {
    private let minimum: Double
    private let span: Double

    init?(days: [DayForecast]) {
        guard let minimum = days.lazy.map({ min($0.tempMin, $0.tempMax) }).min(),
              let maximum = days.lazy.map({ max($0.tempMin, $0.tempMax) }).max()
        else { return nil }
        self.minimum = minimum
        span = maximum - minimum
    }

    func interval(for day: DayForecast) -> ClosedRange<Double> {
        guard span > 0 else { return 0.5 ... 0.5 }
        let start = (min(day.tempMin, day.tempMax) - minimum) / span
        let end = (max(day.tempMin, day.tempMax) - minimum) / span
        return start ... end
    }
}

enum WeatherError: LocalizedError {
    case missingAPIKey
    case cityNotFound(String)
    case badResponse(String)
    case appleUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            "请先在设置中填写和风天气 API Key"
        case let .cityNotFound(city):
            "找不到城市「\(city)」"
        case let .badResponse(detail):
            "天气服务返回异常：\(detail)"
        case let .appleUnavailable(detail):
            "Apple 天气不可用：\(detail)（需开发者账号开启 WeatherKit capability）"
        }
    }
}
