import SwiftUI

struct DiskPopover: View, StatsPopoverContent {
    @ObservedObject var store: DiskStore
    @AppStorage("themePreference") var themePreference = ThemePreference.system.rawValue
    @AppStorage(ThemeKind.key) var themeKind = ThemeKind.everforest.rawValue
    @AppStorage(AccentColor.key) var accentHex = ""
    @Environment(\.colorScheme) var colorScheme

    var body: some View {
        PerformancePopover(title: "磁盘", symbol: "internaldrive", destination: .storage) {
            volumeCard
            TransferOverview(metric: .disk, readings: store.transfer)
        }
        .environment(\.theme, theme)
        .preferredColorScheme(pinnedColorScheme)
    }

    private var volumeCard: some View {
        let volume = store.volume
        let available = volume.map { Formatters.storageAmount($0.available) }
        let total = volume.map { Formatters.storageAmount($0.total) }
        let used = volume.map { Formatters.storageAmount($0.used) }
        let fraction = volume.map { Double($0.used) / Double($0.total) }
        return PerformanceOverview {
            HStack {
                Text("启动卷")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let name = volume?.name {
                    Text(name)
                        .font(.caption)
                        .foregroundStyle(theme.statsSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(name)
                }
            }
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("可用空间")
                        .font(.caption)
                        .foregroundStyle(theme.statsSecondary)
                        .accessibilityHidden(true)
                    PerformanceReading(value: available?.number, suffix: available?.unit ?? "")
                        .accessibilityLabel("可用空间")
                        .accessibilityValue(available.map { "\($0.number) \($0.unit)" } ?? "暂时无法读取容量")
                }
                Spacer()
                PerformanceDetail(
                    title: "总容量",
                    value: total.map { "\($0.number) \($0.unit)" } ?? "—",
                    alignment: .trailing,
                )
                .padding(.bottom, 5)
            }
            PerformanceBar(fraction: fraction ?? 0, color: theme.accent)
                .help("已用比例。可用空间包含 macOS 可以回收的空间。")
            HStack {
                Text(used.map { "已用 \($0.number) \($0.unit)" } ?? "暂时无法读取容量")
                Spacer()
                if let fraction {
                    Text(Formatters.percent(fraction * 100))
                }
            }
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(theme.statsSecondary)
            .accessibilityElement(children: .combine)
        }
    }
}
