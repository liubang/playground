import SwiftUI

struct GPUPopover: View, StatsPopoverContent {
    @ObservedObject var store: GPUStore
    @AppStorage("themePreference") var themePreference = ThemePreference.system.rawValue
    @AppStorage(ThemeKind.key) var themeKind = ThemeKind.everforest.rawValue
    @AppStorage(AccentColor.key) var accentHex = ""
    @Environment(\.colorScheme) var colorScheme

    var body: some View {
        PerformancePopover(title: "GPU", subtitle: "图形设备负载", symbol: "display") {
            if store.readings.devices.isEmpty {
                deviceCard(nil)
            } else {
                ForEach(store.readings.devices) { device in
                    deviceCard(device)
                }
            }
            ProcessRateLeaderboard(
                title: "进程 GPU 用时（估算）",
                reading: store.topProcesses,
                emptyMessage: "本次未测得进程 GPU 活动",
                unavailableMessage: "暂时无法读取进程 GPU 用时",
                attributionHelp: "仅在面板打开时采样。ms/s 表示每秒可观测的 GPU 用时增量。驱动没有队列身份，短命队列可能漏记，延迟记账也可能落在下一次采样；不能换算为整卡占用率。",
                formatRate: { rate in
                    rate < 0.1 ? "<0.1 ms/s" : rate.formatted(.number.precision(.fractionLength(1))) + " ms/s"
                },
            ) {
                Text("ms/s")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(theme.statsSecondary)
            }
        }
        .environment(\.theme, theme)
        .preferredColorScheme(pinnedColorScheme)
    }

    private func deviceCard(_ info: GPUInfo?) -> some View {
        let history = info.map { store.readings.history(for: $0.id) } ?? StatsHistory()
        let emptyMessage = "暂时无法读取 GPU 使用率"
        return PerformanceOverview {
            Text(info?.name ?? "图形设备")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .help(info?.name ?? emptyMessage)
            UtilizationHeadline(
                title: "使用率",
                accessibilityTitle: "\(info?.name ?? "GPU") 使用率",
                usage: info?.utilization,
                peak: history.peak(\.self),
                state: info == nil ? .unavailable : .live,
            )
            TimeSeriesChart(
                series: [.init(label: "使用率", color: theme.accent, points: history.trend(\.self), fill: true)],
                maxY: 1,
                scaleLabel: "100%",
                accessibilityLabel: "最近 \(StatsTrend.windowMinutes) 分钟 \(info?.name ?? "GPU") 使用率趋势",
                emptyMessage: emptyMessage,
                formatValue: { Formatters.percent($0 * 100) },
            )
            .help("显示此设备由驱动报告的 GPU 负载，约每 2 秒采样。")
            Divider().overlay(theme.cardBorder.opacity(0.65))
            memoryRow(info)
        }
    }

    private func memoryRow(_ info: GPUInfo?) -> some View {
        let bytes = info?.memoryUsed
        return HStack {
            Label("GPU 已用内存", systemImage: "memorychip")
                .font(.caption)
                .foregroundStyle(theme.statsSecondary)
            Spacer()
            Text(bytes.map { Formatters.bytes($0, expanded: true) } ?? (info == nil ? "暂无读数" : "驱动未报告"))
                .font(.system(.callout, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(bytes == nil ? theme.statsSecondary : theme.textPrimary)
        }
        .accessibilityElement(children: .combine)
        .help("驱动报告的已用内存，不是已分配总量。Apple 芯片使用统一内存，并不代表独立显存。")
    }
}
