import SwiftUI

struct BatteryPopover: View, StatsPopoverContent {
    @ObservedObject var store: BatteryStore
    @AppStorage("themePreference") var themePreference = ThemePreference.system.rawValue
    @AppStorage(ThemeKind.key) var themeKind = ThemeKind.everforest.rawValue
    @AppStorage(AccentColor.key) var accentHex = ""
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        PerformancePopover(title: "电池", symbol: "battery.100", destination: .battery) {
            if let info = store.info {
                statusCard(info)
            } else {
                PerformanceOverview {
                    Label("暂无内置电池读数", systemImage: "battery.0")
                        .font(.callout)
                        .foregroundStyle(theme.statsSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
            }
            sleepCard
            if let info = store.info, info.health != nil || info.cycleCount != nil {
                healthCard(info)
            }
        }
        .environment(\.theme, theme)
        .preferredColorScheme(pinnedColorScheme)
    }

    private func statusCard(_ info: BatteryInfo) -> some View {
        let (status, symbol, color, detail) = chargePresentation(info)
        return PerformanceOverview {
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("当前电量")
                        .font(.caption)
                        .foregroundStyle(theme.statsSecondary)
                        .accessibilityHidden(true)
                    PerformanceReading(value: "\(info.percentage)", suffix: "%")
                        .accessibilityLabel("当前电量")
                        .accessibilityValue("\(info.percentage)%")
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
            PerformanceBar(fraction: Double(info.percentage) / 100, color: color)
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

    private func healthCard(_ info: BatteryInfo) -> some View {
        PerformanceOverview {
            Text("电池健康")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            HStack {
                PerformanceDetail(title: "最大容量", value: info.health.map { Formatters.percent($0 * 100) } ?? "—")
                    .help("当前充满时的容量相对于设计容量的估计值，不是当前电量。")
                Spacer()
                PerformanceDetail(title: "循环次数", value: info.cycleCount.map { "\($0) 次" } ?? "—", alignment: .trailing)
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
