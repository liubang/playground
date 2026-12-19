import SwiftUI

struct BatteryPopover: View, StatsPopoverContent {
    @ObservedObject var store: BatteryStore
    @AppStorage("themePreference") var themePreference = ThemePreference.system.rawValue
    @AppStorage(ThemeKind.key) var themeKind = ThemeKind.everforest.rawValue
    @AppStorage(AccentColor.key) var accentHex = ""
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        PerformancePopover(title: "电池", subtitle: "电量与电源管理", symbol: "battery.100", destination: .battery) {
            statusCard
            sleepCard
            if store.presence == .present {
                healthCard
            }
        }
        .environment(\.theme, theme)
        .preferredColorScheme(pinnedColorScheme)
    }

    private var statusCard: some View {
        let charge = store.charge
        let info = charge.value
        let (status, symbol, color, detail) = charge.liveValue.map(chargePresentation) ?? (
            charge.state.title, charge.state == .stale ? "clock" : "battery.0",
            charge.state == .stale ? theme.warning : theme.statsSecondary,
            charge.state == .stale ? "电源状态与续航待更新" : "等待 macOS 电池数据",
        )
        return PerformanceOverview {
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(charge.state == .stale ? "上次电量" : "当前电量")
                        .font(.caption)
                        .foregroundStyle(theme.statsSecondary)
                        .accessibilityHidden(true)
                    PerformanceReading(value: info.map { "\($0.percentage)" }, suffix: "%", state: charge.state)
                        .accessibilityLabel("电池电量")
                        .accessibilityValue(charge.state.describe(info.map { "\($0.percentage)%" }))
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 5) {
                    PerformanceBadge(title: status, symbol: symbol, color: color)
                    Text(detail)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(theme.statsSecondary)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2, reservesSpace: true)
                }
                .padding(.bottom, 5)
                .accessibilityElement(children: .combine)
            }
            PerformanceBar(fraction: Double(info?.percentage ?? 0) / 100, color: color)
        }
    }

    private func chargePresentation(_ info: BatteryInfo) -> (String, String, Color, String) {
        let estimate = info.timeRemaining.map(Self.minutesText)
        return switch info.powerState {
        case .charging:
            ("充电中", "bolt.fill", theme.ok, estimate.map { "距充满 \($0)" } ?? "暂无充电时长估算")
        case .charged:
            (info.percentage == 100 ? "已充满" : "已充电", "checkmark.circle.fill", theme.ok, "外接电源供电")
        case .externalPower:
            ("未充电", "powerplug", theme.accent, "外接电源供电")
        case .batteryPower:
            (
                info.percentage <= 20 ? "低电量" : "电池供电",
                info.percentage <= 20 ? "battery.25" : "battery.50",
                info.percentage <= 20 ? theme.rest : theme.accent,
                estimate.map { "预计可用 \($0)" } ?? "暂无续航估算",
            )
        }
    }

    private var healthCard: some View {
        let health = store.health
        let cycles = store.charge.value?.cycleCount
        return PerformanceOverview {
            HStack {
                Text("电池健康")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if health.state != .live {
                    MetricStatusBadge(state: health.state)
                        .help("此状态对应最大容量读数。")
                }
            }
            HStack {
                PerformanceDetail(title: "最大容量", value: health.value.map { "\($0)%" } ?? "—")
                    .help("macOS 电池健康报告中的最大容量，不是当前电量。")
                Spacer()
                PerformanceDetail(
                    title: store.charge.state == .stale && cycles != nil ? "上次循环次数" : "循环次数",
                    value: cycles.map { "\($0) 次" } ?? "—",
                    alignment: .trailing,
                )
            }
        }
    }

    private var sleepCard: some View {
        PerformanceOverview {
            HStack(spacing: 9) {
                Image(systemName: "moon.zzz")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 30, height: 30)
                    .background(
                        (store.preventSleep ? theme.warning : theme.textPrimary).opacity(store.preventSleep ? 0.22 : 0.08),
                        in: RoundedRectangle(cornerRadius: 8),
                    )
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("防休眠")
                        .font(.subheadline.weight(.semibold))
                        .accessibilityHidden(true)
                    Text("阻止自动休眠，锁屏后可熄屏")
                        .font(.caption)
                        .foregroundStyle(theme.statsSecondary)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 6)
                Toggle("防休眠", isOn: $store.preventSleep)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(theme.accent)
                    .accessibilityHint("开启后阻止系统自动休眠，屏幕在未锁屏时保持常亮。")
            }
            .help("开启后阻止系统自动休眠；屏幕在未锁屏时保持常亮，锁屏后可熄屏。")
            .animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: store.preventSleep)
        }
    }

    private static func minutesText(_ minutes: Int) -> String {
        if minutes == 0 {
            return "不到 1 分钟"
        }
        let hours = minutes / 60
        let remainder = minutes % 60
        if hours == 0 {
            return "\(remainder) 分钟"
        }
        return remainder == 0 ? "\(hours) 小时" : "\(hours) 小时 \(remainder) 分"
    }
}
