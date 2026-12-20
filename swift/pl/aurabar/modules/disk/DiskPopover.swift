import SwiftUI

struct DiskPopover: View {
    @ObservedObject var store: DiskStore
    @Environment(\.theme) private var theme
    @State private var writes = false

    var body: some View {
        PerformancePopover(module: .disk, subtitle: "卷容量与设备读写", destination: .storage) {
            volumeCard
            TransferOverview(metric: .disk, readings: store.transfer)
            DiskExternalVolumesCard(reading: store.externalVolumes)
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

private struct DiskExternalVolumesCard: View {
    let reading: DiskExternalVolumeReading
    @Environment(\.theme) private var theme
    @State private var isExpanded = false
    private let collapsedLimit = 2

    var body: some View {
        PanelCard {
            HStack(spacing: 8) {
                PanelSectionTitle("本地外接卷")
                Spacer(minLength: 0)
                if case let .ready(scan) = reading, !scan.volumes.isEmpty {
                    Text("可用 / 总容量")
                        .font(.caption2)
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityHidden(true)
                }
            }
            switch reading {
            case .collecting:
                message("正在读取外接卷…")
            case .unavailable:
                message("暂时无法读取外接卷")
            case let .ready(scan):
                if scan.volumes.isEmpty, !scan.hasUnidentifiedMounts {
                    message("未挂载本地外接卷")
                }
                let shown = isExpanded ? scan.volumes[...] : scan.volumes.prefix(collapsedLimit)
                if !shown.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(shown, content: volumeRow)
                    }
                }
                if scan.volumes.count > collapsedLimit {
                    PanelDisclosureButton(
                        title: "另有 \(scan.volumes.count - collapsedLimit) 个卷",
                        expandedTitle: "收起外接卷",
                        isExpanded: $isExpanded,
                    )
                }
                if scan.hasUnidentifiedMounts {
                    message("部分挂载卷无法识别")
                }
                if scan.refreshTimedOut {
                    message("外接卷读取超时，部分数据可能未更新")
                }
            }
        }
        .onChange(of: reading) { _, next in
            if case let .ready(scan) = next, scan.volumes.count <= collapsedLimit {
                isExpanded = false
            }
        }
    }

    private func volumeRow(_ volume: DiskSampler.ExternalVolume) -> some View {
        let available = volume.capacity.map { amount($0.available) }
        let total = volume.capacity.map { amount($0.total) }
        let (value, spokenValue) = if let available, let total {
            ("\(available) / \(total)", "可用 \(available)，总容量 \(total)")
        } else {
            ("容量暂不可用", "容量暂不可用")
        }
        return HStack(spacing: 6) {
            Text(volume.name)
                .font(.caption.weight(.medium))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help("\(volume.name)\n\(volume.id)")
            if volume.isAPFS {
                Text("APFS 共享")
                    .font(.caption2)
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize()
                    .accessibilityLabel("APFS 共享容量，不可相加")
                    .help("同一 APFS 容器内的卷可能共用空间；卷有配额时报告值也可能不同，不可相加。")
            }
            Spacer(minLength: 4)
            Text(value)
                .font(.caption.monospacedDigit())
                .foregroundStyle(theme.textSecondary)
                .fixedSize()
                .accessibilityLabel(spokenValue)
        }
        .accessibilityElement(children: .combine)
    }

    private func amount(_ bytes: UInt64) -> String {
        let value = Formatters.storageAmount(bytes)
        return "\(value.number) \(value.unit)"
    }

    private func message(_ title: String) -> some View {
        Text(title)
            .font(.caption)
            .foregroundStyle(theme.textSecondary)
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
