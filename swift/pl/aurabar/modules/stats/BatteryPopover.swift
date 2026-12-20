import SwiftUI

struct BatteryPopover: View {
    @ObservedObject var store: BatteryStore
    @Environment(\.theme) private var theme

    var body: some View {
        PerformancePopover(module: .battery, subtitle: "电量与电源管理", destination: .battery) {
            statusCard
            PanelCard { KeepAwakeRow(prevention: store.sleepPrevention) }
            if store.presence == .present {
                powerCard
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

    private var powerCard: some View {
        let reading = store.power
        let adapter = store.adapterPower
        let watts = reading.liveValue?.watts
        let direction = watts.map { $0 > 0 ? "充电" : ($0 < 0 ? "放电" : "充放电") } ?? "充放电"
        let source = reading.liveValue?.currentSource == .average ? "（平均估算）" : ""
        let adapterValue = if let watts = adapter.liveValue {
            "\(watts) W"
        } else if adapter.state == .collecting {
            "读取中…"
        } else {
            store.charge.liveValue?.powerState == .batteryPower ? "未接入" : "未提供"
        }
        return PanelCard {
            PanelSectionTitle("电源详情")
            HStack(alignment: .top) {
                PerformanceDetail(
                    title: "电池\(direction)功率\(source)",
                    value: watts.map(Self.wattsText) ?? (reading.state == .collecting ? "读取中…" : "未提供"),
                )
                Spacer()
                PerformanceDetail(title: "适配器报告功率", value: adapterValue, alignment: .trailing)
            }
            Text("电池功率由电压与电流估算，不代表整机功耗。适配器报告值不是实时输入功率。")
                .font(PanelTypography.caption)
                .foregroundStyle(theme.textSecondary)
        }
    }

    private static func wattsText(_ watts: Double) -> String {
        let magnitude = abs(watts)
        if magnitude > 0, magnitude < 0.1 {
            return "<0.1 W"
        }
        return magnitude.formatted(.number.precision(.fractionLength(0 ... 1))) + " W"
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
    @ObservedObject var prevention: BatterySleepPrevention
    var compact = false
    @Environment(\.theme) private var theme
    @Environment(\.isPanelPreview) private var isPreview

    var body: some View {
        if compact {
            compactRow
        } else {
            detailedRow
        }
    }

    private var compactRow: some View {
        let active = prevention.mode != .off
        return HStack(spacing: 8) {
            PanelSymbolBadge(
                symbol: active ? "moon.zzz.fill" : "moon.zzz",
                color: active ? theme.warning : theme.textSecondary,
                size: OverviewMetrics.controlHeight,
            )
            Text("防休眠").font(PanelTypography.label).accessibilityHidden(true)
            Spacer(minLength: 6)
            if case let .timed(session) = prevention.mode {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    modeMenu(countdown(session), detail: session.keepDisplayAwake ? "锁屏后可熄屏" : "仅保持系统唤醒")
                }
            } else {
                modeMenu(active ? "持续开启" : "已关闭")
            }
        }
        .frame(minHeight: OverviewMetrics.controlHeight)
    }

    private func modeMenu(_ title: String, detail: String? = nil) -> some View {
        let active = prevention.mode != .off
        let hint = isPreview
            ? "仅演示防休眠，不改变系统状态。"
            : detail ?? "仅防止自动休眠，不阻止手动休眠或合盖。"
        return Menu {
            if active {
                Button("关闭防休眠") { prevention.setEnabled(false) }
            } else {
                Button("持续开启") { prevention.setEnabled(true) }
                timedOptions
            }
        } label: {
            OverviewMenuLabel(title: title, highlighted: active)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .menuOrder(.fixed)
        .accessibilityLabel("防休眠")
        .accessibilityValue(Text(detail.map { "\(title)，\($0)" } ?? title))
        .help(hint)
    }

    @ViewBuilder
    private var detailedRow: some View {
        if case let .timed(session) = prevention.mode {
            HStack(spacing: 8) {
                PanelSymbolBadge(symbol: "timer", color: theme.warning, size: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text("定时防休眠").font(PanelTypography.label)
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(countdown(session))
                            .font(PanelTypography.caption.monospacedDigit())
                            .foregroundStyle(theme.textSecondary)
                    }
                    Text(session.keepDisplayAwake ? "锁屏后可熄屏" : "仅保持系统唤醒")
                        .font(PanelTypography.caption)
                        .foregroundStyle(theme.textSecondary)
                }
                Spacer(minLength: 6)
                Button("结束") { prevention.setEnabled(false) }
                    .controlSize(.small)
                    .accessibilityLabel("结束定时防休眠")
            }
        } else {
            VStack(alignment: .leading, spacing: 5) {
                KeepAwakeControl(isOn: Binding(
                    get: { prevention.mode == .continuous }, set: prevention.setEnabled,
                ))
                if prevention.mode == .off {
                    Menu {
                        timedOptions
                    } label: {
                        Label("定时开启", systemImage: "timer")
                            .font(PanelTypography.caption)
                    }
                    .menuStyle(.borderlessButton)
                    .menuOrder(.fixed)
                    .help(isPreview ? "仅演示定时操作，不改变系统状态。" : "仅防止自动休眠；不阻止手动休眠或合盖，定时不会跨重启恢复。")
                    .padding(.leading, 34)
                }
            }
        }
    }

    private func countdown(_ session: BatterySleepPrevention.TimedSession) -> String {
        let remaining = session.remainingSeconds()
        return "剩余 \(remaining / 60):\(String(format: "%02d", remaining % 60))"
    }

    @ViewBuilder
    private var timedOptions: some View {
        Section("仅保持系统唤醒") { durationOptions(keepDisplayAwake: false) }
        Section("同时保持屏幕常亮") { durationOptions(keepDisplayAwake: true) }
    }

    private func durationOptions(keepDisplayAwake: Bool) -> some View {
        ForEach(BatterySleepPrevention.TimedDuration.allCases, id: \.self) { duration in
            Button(duration.title) { prevention.startTimed(duration, keepDisplayAwake: keepDisplayAwake) }
        }
    }
}

struct KeepAwakeControl: View {
    @Binding var isOn: Bool
    @Environment(\.theme) private var theme
    @Environment(\.isPanelPreview) private var isPreview

    private var hint: String {
        isPreview ? "只预览开关样式，不改变系统状态。" : "开启后阻止系统自动休眠；屏幕在未锁屏时保持常亮，锁屏后可熄屏。"
    }

    var body: some View {
        HStack(spacing: 8) {
            PanelSymbolBadge(symbol: isOn ? "moon.zzz.fill" : "moon.zzz", color: isOn ? theme.warning : theme.textSecondary, size: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text("持续防休眠")
                    .font(PanelTypography.label)
                Text("阻止自动休眠，锁屏后可熄屏")
                    .font(PanelTypography.caption)
                    .foregroundStyle(theme.textSecondary)
            }
            .accessibilityHidden(true)
            Spacer(minLength: 6)
            Toggle("持续防休眠", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .accessibilityHint(hint)
        }
        .help(hint)
    }
}
