import SwiftUI

struct DiskPopover: View, StatsPopoverContent {
    @ObservedObject var store: DiskStore
    @AppStorage("themePreference") var themePreference = ThemePreference.system.rawValue
    @AppStorage(ThemeKind.key) var themeKind = ThemeKind.everforest.rawValue
    @AppStorage(AccentColor.key) var accentHex = ""
    @Environment(\.colorScheme) var colorScheme

    var body: some View {
        PerformancePopover(title: "磁盘", subtitle: "启动卷与设备读写", symbol: "internaldrive", destination: .storage) {
            volumeCard
            TransferOverview(metric: .disk, readings: store.transfer)
            DiskProcessLeaderboard(ranking: store.topProcesses)
        }
        .environment(\.theme, theme)
        .preferredColorScheme(pinnedColorScheme)
    }

    private var volumeCard: some View {
        let capacity = store.capacity
        let volume = capacity.value
        let available = volume.map { Formatters.storageAmount($0.available) }
        let total = volume.map { Formatters.storageAmount($0.total) }
        let used = volume.map { Formatters.storageAmount($0.used) }
        let fraction = volume.map { Double($0.used) / Double($0.total) }
        return PerformanceOverview {
            HStack(spacing: 8) {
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
                MetricStatusBadge(state: capacity.state, liveTitle: "已更新")
            }
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("可用空间")
                        .font(.caption)
                        .foregroundStyle(theme.statsSecondary)
                        .accessibilityHidden(true)
                    PerformanceReading(value: available?.number, suffix: available?.unit ?? "", state: capacity.state)
                        .accessibilityLabel("可用空间")
                        .accessibilityValue(capacity.state.describe(available.map { "\($0.number) \($0.unit)" }))
                }
                Spacer()
                PerformanceDetail(
                    title: "总容量",
                    value: total.map { "\($0.number) \($0.unit)" } ?? "—",
                    alignment: .trailing,
                )
                .padding(.bottom, 5)
            }
            PerformanceBar(fraction: fraction ?? 0, color: theme.accent.opacity(capacity.state == .stale ? 0.55 : 1))
                .help("已用比例。可用空间包含 macOS 可以回收的空间。")
            HStack {
                Text(used.map { "已用 \($0.number) \($0.unit)" } ?? (capacity.state == .collecting ? "正在读取容量…" : "暂时无法读取容量"))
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

private struct DiskProcessLeaderboard: View {
    private enum Direction: String, CaseIterable, Identifiable {
        case read = "读取"
        case write = "写入"

        var id: Self {
            self
        }
    }

    let ranking: DiskProcessRanking
    @Environment(\.theme) private var theme
    @State private var direction: Direction = .read
    @ScaledMetric(relativeTo: .callout) private var rowHeight: CGFloat = 22

    private var attributionHelp: String {
        "仅在磁盘面板打开时采样，约每 \(DiskProcessReadings.refreshSeconds) 秒更新。仅统计可读取的进程；系统缓存和后台写回会使进程读写与设备总速率不完全对应。"
    }

    var body: some View {
        PerformanceOverview {
            HStack(spacing: 8) {
                Text("进程读写速率")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .help(attributionHelp)
                Spacer(minLength: 0)
                Picker("排序方向", selection: $direction) {
                    ForEach(Direction.allCases) { direction in
                        Text(direction.rawValue).tag(direction)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .fixedSize()
            }
            VStack(spacing: 0) {
                switch ranking {
                case .sampling:
                    placeholder("正在采样进程读写…", symbol: "waveform.path")
                case .unavailable:
                    placeholder("暂时无法读取进程 I/O", symbol: "exclamationmark.circle")
                case let .ready(read, write):
                    let rows = direction == .read ? read : write
                    if rows.isEmpty {
                        placeholder("本次未测得\(direction.rawValue)活动", symbol: "minus.circle")
                    } else {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, process in
                            row(process, rank: index + 1)
                        }
                    }
                }
            }
            .frame(
                maxWidth: .infinity,
                minHeight: rowHeight * CGFloat(DiskProcessReadings.limit),
                alignment: .top,
            )
        }
    }

    private func placeholder(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.caption)
            .foregroundStyle(theme.statsSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: rowHeight * CGFloat(DiskProcessReadings.limit))
    }

    private func row(_ process: DiskProcessSample, rank: Int) -> some View {
        let rate = Formatters.rate(process.bytesPerSecond, expanded: true)
        return HStack(spacing: 7) {
            Text("\(rank)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(theme.statsSecondary)
                .frame(width: 14, alignment: .trailing)
            Text(process.name)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 7)
            Text(rate)
                .font(.system(.callout, design: .rounded).weight(.medium))
                .monospacedDigit()
                .fixedSize()
        }
        .padding(.horizontal, 6)
        .frame(height: rowHeight)
        .background(
            (direction == .read ? theme.accent : theme.orange).opacity(rank == 1 ? 0.12 : 0),
            in: RoundedRectangle(cornerRadius: 6),
        )
        .help("\(process.name) · PID \(process.id.pid)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("第 \(rank) 位，\(process.name)")
        .accessibilityValue("\(direction.rawValue) \(rate)")
    }
}
