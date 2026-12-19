import SwiftUI

struct DiskPopover: View {
    @ObservedObject var store: DiskStore
    @Environment(\.theme) private var theme
    @State private var writes = false

    var body: some View {
        PerformancePopover(module: .disk, subtitle: "启动卷与设备读写", destination: .storage) {
            volumeCard
            TransferOverview(metric: .disk, readings: store.transfer)
            ProcessRateLeaderboard(
                title: "进程读写速率",
                reading: store.topProcesses.reading(writes: writes),
                emptyMessage: writes ? "本次未测得写入活动" : "本次未测得读取活动",
                unavailableMessage: "暂时无法读取进程 I/O",
                attributionHelp: "仅在磁盘详情打开时采样，约每 \(DiskProcessReadings.refreshSeconds) 秒更新。系统缓存和后台写回会使进程读写与设备总速率不完全对应。",
                formatRate: { Formatters.rate($0, expanded: true) },
            ) {
                ThemedSegmented(options: [false, true], label: { $0 ? "写入" : "读取" }, selection: $writes, compact: true)
                    .accessibilityLabel("排序方向")
            }
        }
    }

    private var volumeCard: some View {
        let capacity = store.capacity
        let volume = capacity.value
        let available = volume.map { Formatters.storageAmount($0.available) }
        let total = volume.map { Formatters.storageAmount($0.total) }
        let used = volume.map { Formatters.storageAmount($0.used) }
        let fraction = volume.flatMap { $0.total > 0 ? Double($0.used) / Double($0.total) : nil }
        return PanelCard {
            HStack(spacing: 8) {
                PanelSectionTitle("启动卷")
                Spacer()
                if let name = volume?.name {
                    Text(name)
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(name)
                }
                MetricStatusBadge(state: capacity.state)
            }
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("可用空间")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityHidden(true)
                    PerformanceReading(value: available?.number, suffix: available?.unit ?? "", state: capacity.state)
                        .accessibilityLabel("可用空间")
                        .accessibilityValue(capacity.state.describe(available.map { "\($0.number) \($0.unit)" }))
                }
                Spacer(minLength: 8)
                PerformanceDetail(
                    title: "总容量",
                    value: total.map { "\($0.number) \($0.unit)" } ?? "—",
                    alignment: .trailing,
                )
                .padding(.bottom, 4)
            }
            PerformanceBar(fraction: fraction, color: capacity.state == .stale ? theme.warning : MenuBarModule.disk.panelColor(in: theme))
                .help("已用比例。可用空间包含 macOS 可以回收的空间。")
            if let used, let fraction {
                HStack {
                    Text("已用 \(used.number) \(used.unit)")
                    Spacer()
                    Text(Formatters.percent(fraction * 100))
                }
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(theme.textSecondary)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

private extension DiskProcessRanking {
    func reading(writes: Bool) -> ProcessRateReading {
        switch self {
        case .sampling: .sampling
        case .unavailable: .unavailable
        case let .ready(read, write):
            .ready((writes ? write : read).map {
                ProcessRateSample(pid: $0.id.pid, name: $0.name, rate: $0.bytesPerSecond)
            })
        }
    }
}
