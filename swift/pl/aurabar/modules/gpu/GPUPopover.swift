import SwiftUI

struct GPUPopover: View, StatsPopoverContent {
    @ObservedObject var store: GPUStore
    @AppStorage("themePreference") var themePreference = ThemePreference.system.rawValue
    @AppStorage(ThemeKind.key) var themeKind = ThemeKind.everforest.rawValue
    @AppStorage(AccentColor.key) var accentHex = ""
    @Environment(\.colorScheme) var colorScheme

    var body: some View {
        let info = store.readings.info
        let history = store.readings.history
        let emptyMessage = "暂时无法读取 GPU 使用率"
        PerformancePopover(title: "GPU", symbol: "memorychip.fill") {
            PerformanceOverview {
                Text(info?.name ?? "图形设备")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .help(info?.name ?? emptyMessage)
                UtilizationHeadline(
                    title: "使用率",
                    accessibilityTitle: "GPU 使用率",
                    usage: info?.utilization,
                    peak: history.peak(\.utilization),
                    emptyMessage: emptyMessage,
                )
                TimeSeriesChart(
                    series: [.init(color: theme.accent, points: history.trend(\.utilization), fill: true)],
                    maxY: 1,
                    scaleLabel: "100%",
                    accessibilityLabel: "最近 \(StatsTrend.windowMinutes) 分钟 GPU 使用率趋势",
                    emptyMessage: emptyMessage,
                )
                .help("显示驱动报告的 GPU 设备负载，约每 2 秒采样。")
                Divider().overlay(theme.cardBorder.opacity(0.65))
                memoryRow(info)
            }
        }
        .environment(\.theme, theme)
        .preferredColorScheme(pinnedColorScheme)
    }

    private func memoryRow(_ info: GPUInfo?) -> some View {
        let bytes = info?.memoryUsed
        return HStack {
            Label("GPU 内存", systemImage: "memorychip")
                .font(.caption)
                .foregroundStyle(theme.statsSecondary)
            Spacer()
            Text(bytes.map { Formatters.bytes($0, expanded: true) } ?? (info == nil ? "暂无读数" : "驱动未报告"))
                .font(.system(.callout, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(bytes == nil ? theme.statsSecondary : theme.textPrimary)
        }
        .accessibilityElement(children: .combine)
        .help("驱动报告的已用或已分配内存。Apple 芯片使用统一内存，并不代表独立显存。")
    }
}
