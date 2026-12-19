import SwiftUI

struct BatteryPopover: View {
    @ObservedObject var store: BatteryStore
    @Environment(\.theme) private var theme

    var body: some View {
        PerformancePopover(module: .battery, subtitle: "电量与电源管理", destination: .battery) {
            statusCard
            PanelCard { KeepAwakeRow(store: store) }
            if store.presence == .present {
                healthCard
            }
        }
    }

    private var statusCard: some View {
        let charge = store.charge
        let info = charge.value
        let (status, symbol, color, detail) = charge.liveValue.map(chargePresentation) ?? (
            charge.state.title, charge.state == .stale ? "clock" : "battery.0",
            charge.state == .stale ? theme.warning : theme.textSecondary,
            charge.state == .stale ? "电源状态与续航待更新" : "等待 macOS 电池数据",
        )
        return PanelCard {
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(charge.state == .stale ? "上次电量" : "当前电量")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityHidden(true)
                    PerformanceReading(value: info.map { "\($0.percentage)" }, suffix: "%", state: charge.state)
                        .accessibilityLabel("电池电量")
                        .accessibilityValue(charge.state.describe(info.map { "\($0.percentage)%" }))
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 5) {
                    PanelBadge(title: status, symbol: symbol, color: color)
                    Text(detail)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(theme.textSecondary)
                        .multilineTextAlignment(.trailing)
                }
                .padding(.bottom, 4)
                .accessibilityElement(children: .combine)
            }
            PerformanceBar(fraction: info.map { Double($0.percentage) / 100 }, color: color)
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
                info.percentage <= 20 ? theme.rest : MenuBarModule.battery.panelColor(in: theme),
                estimate.map { "预计可用 \($0)" } ?? "暂无续航估算",
            )
        }
    }

    private var healthCard: some View {
        let health = store.health
        let cycles = store.charge.value?.cycleCount
        return PanelCard {
            HStack {
                PanelSectionTitle("电池健康")
                Spacer()
                MetricStatusBadge(state: health.state)
                    .help("此状态对应最大容量读数。")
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

struct KeepAwakeRow: View {
    @ObservedObject var store: BatteryStore

    var body: some View {
        KeepAwakeControl(isOn: $store.preventSleep)
    }
}

struct KeepAwakeControl: View {
    @Binding var isOn: Bool
    var isPreview = false
    @Environment(\.theme) private var theme

    private var hint: String {
        isPreview ? "只预览开关样式，不改变系统状态。" : "开启后阻止系统自动休眠；屏幕在未锁屏时保持常亮，锁屏后可熄屏。"
    }

    var body: some View {
        HStack(spacing: 8) {
            PanelSymbolBadge(symbol: isOn ? "moon.zzz.fill" : "moon.zzz", color: isOn ? theme.warning : theme.textSecondary, size: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text("防休眠")
                    .font(PanelTypography.label)
                Text("阻止自动休眠，锁屏后可熄屏")
                    .font(PanelTypography.caption)
                    .foregroundStyle(theme.textSecondary)
            }
            .accessibilityHidden(true)
            Spacer(minLength: 6)
            Toggle("防休眠", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .accessibilityHint(hint)
        }
        .help(hint)
    }
}
