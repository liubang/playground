import AppKit
import SwiftUI

/// Shared theme plumbing for the stats popovers.
protocol StatsPopoverContent: View {
    var themePreference: String { get }
    var themeKind: String { get }
    var accentHex: String { get }
    var colorScheme: ColorScheme { get }
}

extension StatsPopoverContent {
    var theme: Theme {
        (ThemePreference(rawValue: themePreference) ?? .system).theme(
            for: colorScheme,
            kind: ThemeKind(rawValue: themeKind) ?? .everforest,
            accentOverride: Color(hexString: accentHex),
        )
    }

    var pinnedColorScheme: ColorScheme? {
        (ThemePreference(rawValue: themePreference) ?? .system).pinnedColorScheme
    }
}

struct CPUPopover: View, StatsPopoverContent {
    @ObservedObject var store: SystemStatsStore
    @AppStorage("themePreference") var themePreference = ThemePreference.system.rawValue
    @AppStorage(ThemeKind.key) var themeKind = ThemeKind.everforest.rawValue
    @AppStorage(AccentColor.key) var accentHex = ""
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsCores = false

    var body: some View {
        PerformancePopover(title: "CPU", subtitle: "处理器负载", symbol: "cpu") {
            PerformanceOverview {
                UtilizationHeadline(
                    title: "整机使用率",
                    accessibilityTitle: "整机 CPU 使用率",
                    usage: store.cpu.snapshot.value,
                    peak: store.cpu.peak,
                    state: store.cpu.snapshot.state,
                )
                TimeSeriesChart(
                    series: [.init(label: "使用率", color: theme.accent, points: store.cpu.trend, fill: true)],
                    maxY: 1,
                    scaleLabel: "100%",
                    accessibilityLabel: "最近 \(StatsTrend.windowMinutes) 分钟 CPU 使用率趋势",
                    emptyMessage: store.cpu.snapshot.state.title,
                    formatValue: { Formatters.percent($0 * 100) },
                )
                .help("整机使用率约每 2 秒采样，纵轴固定为 0–100%。")
                Divider().overlay(theme.cardBorder.opacity(0.65))
                coreDisclosure
                if showsCores, !store.cpu.perCore.isEmpty {
                    coreGrid.transition(.opacity)
                }
            }
            ProcessLeaderboard(metric: .cpu, ranking: store.topCPU)
        }
        .environment(\.theme, theme)
        .preferredColorScheme(pinnedColorScheme)
    }

    private var coreDisclosure: some View {
        let count = store.cpu.perCore.count
        return Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.20)) { showsCores.toggle() }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "square.grid.2x2")
                    .accessibilityHidden(true)
                Text("每核心用量")
                Spacer()
                if count > 0 {
                    Text("\(count) 个逻辑核心")
                        .monospacedDigit()
                }
                Image(systemName: showsCores ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .font(.caption)
            .foregroundStyle(theme.statsSecondary)
            .padding(.vertical, 1)
        }
        .buttonStyle(.hoverablePlain)
        .disabled(!showsCores && count == 0)
        .accessibilityValue(showsCores ? "已展开" : "已折叠")
    }

    private var coreGrid: some View {
        let usages = store.cpu.perCore
        let columns = 4
        let rows = (usages.count + columns - 1) / columns
        return ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns), spacing: 6) {
                ForEach(usages.indices, id: \.self) { index in
                    coreTile(index: index, usage: usages[index])
                }
            }
        }
        .frame(height: CGFloat(min(rows, 3) * 38 - 6))
        .scrollBounceBehavior(.basedOnSize)
    }

    private func coreTile(index: Int, usage: Double) -> some View {
        let value = "\(Int((usage * 100).rounded()))%"
        return VStack(spacing: 4) {
            HStack(spacing: 3) {
                Text("\(index + 1)")
                    .foregroundStyle(theme.statsSecondary)
                Spacer(minLength: 0)
                Text(value).fontWeight(.medium)
            }
            .font(.caption2)
            .monospacedDigit()
            GeometryReader { geo in
                Capsule()
                    .fill(theme.accent)
                    .frame(width: geo.size.width * usage)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.cardBorder, in: Capsule())
            }
            .frame(height: 3)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: usage)
        }
        .padding(.horizontal, 6)
        .frame(height: 32)
        .background(theme.background, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("逻辑核心 \(index + 1)")
        .accessibilityValue(value)
    }
}

struct MemoryPopover: View, StatsPopoverContent {
    @ObservedObject var store: SystemStatsStore
    @AppStorage("themePreference") var themePreference = ThemePreference.system.rawValue
    @AppStorage(ThemeKind.key) var themeKind = ThemeKind.everforest.rawValue
    @AppStorage(AccentColor.key) var accentHex = ""
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        PerformancePopover(title: "内存", subtitle: "压力与内存组成", symbol: "memorychip") {
            PerformanceOverview {
                pressureHeader
                usageReading
                memoryComposition
            }
            ProcessLeaderboard(metric: .memory, ranking: store.topMemory)
        }
        .environment(\.theme, theme)
        .preferredColorScheme(pinnedColorScheme)
    }

    private var pressureHeader: some View {
        let (status, symbol, color, explanation) = switch store.memoryPressure {
        case .level(.normal): ("正常", "checkmark.circle.fill", theme.ok, "系统目前可以满足内存需求。")
        case .level(.warning): ("偏高", "exclamationmark.circle.fill", theme.warning, "内存吃紧，可查看下方占用较高的进程。")
        case .level(.critical): ("严重", "exclamationmark.triangle.fill", theme.rest, "内存严重吃紧，建议关闭不用的应用。")
        case .sampling: ("采样中", "waveform.path", theme.statsSecondary, "正在读取 macOS 内存压力。")
        case .unavailable: ("不可用", "minus.circle", theme.statsSecondary, "未读到 macOS 内存压力。")
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("内存压力")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                PerformanceBadge(title: status, symbol: symbol, color: color)
            }
            Text(explanation)
                .font(.caption)
                .foregroundStyle(theme.statsSecondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("内存压力")
        .accessibilityValue(status)
        .accessibilityHint(explanation)
        .help("\(explanation) 内存压力由 macOS 报告，不等同于已用比例。")
    }

    private var usageReading: some View {
        let reading = store.memory
        let amounts = reading.value.map { Formatters.capacityAmounts($0.used, $0.total) }
        return VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text("已用内存")
                    .font(.caption)
                    .foregroundStyle(theme.statsSecondary)
                    .accessibilityHidden(true)
                Spacer()
                MetricStatusBadge(state: reading.state)
            }
            PerformanceReading(value: amounts?.used, suffix: amounts.map { "/ \($0.total)" } ?? "", state: reading.state)
                .accessibilityLabel("已用内存")
                .accessibilityValue(reading.state.describe(amounts.map { "\($0.used) / \($0.total)" }))
        }
    }

    private var memoryComposition: some View {
        let memory = store.memory.value
        let segments: [(title: String, color: Color, bytes: UInt64?)] = [
            ("应用内存", theme.aqua, memory?.app),
            ("固定内存", theme.accent, memory?.wired),
            ("压缩内存", theme.orange, memory?.compressed),
        ]
        return VStack(alignment: .leading, spacing: 9) {
            GeometryReader { geo in
                HStack(spacing: 0) {
                    ForEach(segments, id: \.title) { segment in
                        Rectangle()
                            .fill(segment.color)
                            .frame(width: geo.size.width * Double(segment.bytes ?? 0) / Double(memory?.total ?? 1))
                    }
                    Spacer(minLength: 0)
                }
                .background(theme.background)
                .clipShape(Capsule())
            }
            .frame(height: 8)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.24), value: segments.map(\.bytes))
            .accessibilityHidden(true)
            .help("按物理内存总量绘制；未填充部分包含可回收缓存，并非全是空闲内存。")

            HStack(spacing: 8) {
                ForEach(segments, id: \.title) { segment in
                    let value = segment.bytes.map { Formatters.bytes($0, expanded: true) } ?? "—"
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Circle().fill(segment.color).frame(width: 6, height: 6)
                            Text(segment.title)
                                .font(.caption2)
                                .foregroundStyle(theme.statsSecondary)
                        }
                        Text(value)
                            .font(.system(.callout, design: .rounded).weight(.medium))
                            .monospacedDigit()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(segment.title)
                    .accessibilityValue(segment.bytes == nil ? "暂无读数" : value)
                }
            }
        }
    }
}

struct NetworkPopover: View, StatsPopoverContent {
    @ObservedObject var store: SystemStatsStore
    @AppStorage("themePreference") var themePreference = ThemePreference.system.rawValue
    @AppStorage(ThemeKind.key) var themeKind = ThemeKind.everforest.rawValue
    @AppStorage(AccentColor.key) var accentHex = ""
    @Environment(\.colorScheme) var colorScheme
    @ScaledMetric(relativeTo: .callout) private var interfaceRowHeight: CGFloat = 44
    @State private var sortByUpload = false
    private let visibleInterfaceCount = 3

    var body: some View {
        PerformancePopover(title: "网络", subtitle: "吞吐与连接", symbol: "network", destination: .network) {
            TransferOverview(metric: .network, readings: store.networkTransfer)
            connectionCard
            processLeaderboard
        }
        .environment(\.theme, theme)
        .preferredColorScheme(pinnedColorScheme)
    }

    private var processLeaderboard: some View {
        ProcessRateLeaderboard(
            title: "进程网络速率",
            reading: store.topNetwork.reading(outgoing: sortByUpload),
            emptyMessage: sortByUpload ? "本次未测得进程发送流量" : "本次未测得进程接收流量",
            unavailableMessage: "暂时无法读取进程网络流量",
            attributionHelp: "仅在面板打开时采样。按进程统计 TCP/UDP 连接（含本机连接）的收发字节；与网卡总速率口径不同。",
            formatRate: { Formatters.rate($0, expanded: true) },
        ) {
            Picker("排序方向", selection: $sortByUpload) {
                Text("下行").tag(false)
                Text("上行").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .fixedSize()
        }
    }

    private var connectionCard: some View {
        PerformanceOverview {
            Text("网络连接")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            switch store.interfaces {
            case .sampling:
                connectionMessage("正在读取网络接口…", symbol: "ellipsis.circle")
            case .unavailable:
                connectionMessage("暂时无法读取网络接口", symbol: "exclamationmark.circle")
            case let .ready(infos):
                if infos.isEmpty {
                    connectionMessage("未检测到可用的本机 IPv4 地址", symbol: "network.slash")
                } else {
                    interfaceList(infos)
                }
            }
            Divider().overlay(theme.cardBorder.opacity(0.65))
            HStack {
                Label("公网 IPv4", systemImage: "globe")
                    .font(.caption)
                    .foregroundStyle(theme.statsSecondary)
                    .help("由外部服务探测；经 VPN 或代理时，可能显示其出口地址。")
                Spacer()
                if case let .ready(infos) = store.interfaces, !infos.isEmpty, let ip = store.publicIP {
                    CopyableIPText(ip: ip, label: "公网 IPv4")
                } else {
                    Text("—")
                        .font(.caption)
                        .foregroundStyle(theme.statsSecondary)
                        .accessibilityLabel("暂无公网 IPv4")
                }
            }
            .frame(minHeight: 18)
        }
    }

    private func connectionMessage(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption)
            .foregroundStyle(theme.statsSecondary)
            .frame(maxWidth: .infinity, minHeight: interfaceRowHeight)
    }

    private func interfaceList(_ infos: [SystemSampler.InterfaceInfo]) -> some View {
        let scrollable = infos.count > visibleInterfaceCount
        return ScrollView {
            VStack(spacing: 0) {
                ForEach(infos) { info in
                    interfaceRow(info)
                }
            }
            .padding(.horizontal, 2)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(scrollable ? .automatic : .hidden)
        .scrollDisabled(!scrollable)
        .frame(height: interfaceRowHeight * CGFloat(min(infos.count, visibleInterfaceCount)))
    }

    private func interfaceRow(_ info: SystemSampler.InterfaceInfo) -> some View {
        HStack(spacing: 8) {
            Image(systemName: info.kind == .wifi ? "wifi" : "cable.connector")
                .font(.callout.weight(.medium))
                .frame(width: 26, height: 26)
                .background(theme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(info.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(info.title)
                    Spacer(minLength: 0)
                    if info.isPrimary {
                        Text("默认路由")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(theme.accent.opacity(0.14), in: Capsule())
                            .fixedSize()
                    }
                }
                HStack(spacing: 4) {
                    CopyableIPText(ip: info.localIP, label: "本机 IPv4")
                    Spacer(minLength: 0)
                    if let rssi = info.rssi, rssi < 0 {
                        signalReading(rssi)
                    }
                }
            }
        }
        .frame(height: interfaceRowHeight)
    }

    private func signalReading(_ rssi: Int) -> some View {
        let (label, color) = if rssi >= -60 {
            ("良好", theme.ok)
        } else if rssi >= -70 {
            ("一般", theme.warning)
        } else {
            ("较弱", theme.rest)
        }
        return HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text("\(rssi) dBm · \(label)")
                .monospacedDigit()
        }
        .font(.caption2)
        .foregroundStyle(theme.statsSecondary)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Wi-Fi 信号\(label)")
        .accessibilityValue("\(rssi) dBm")
    }
}

private struct CopyableIPText: View {
    let ip: String
    let label: String
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied = false
    @State private var copiedGeneration = 0
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: copy) {
            HStack(spacing: 5) {
                Text(ip)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(hovering ? theme.accent : theme.textPrimary)
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(copied ? theme.ok : theme.statsSecondary)
                    .frame(width: 12)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: copied)
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { hovering = $0 }
        .onChange(of: ip) {
            copiedGeneration &+= 1
            copied = false
        }
        .overlay {
            if focused {
                RoundedRectangle(cornerRadius: 3)
                    .stroke(theme.accent.opacity(0.6), lineWidth: 1)
                    .padding(-2)
                    .allowsHitTesting(false)
            }
        }
        .contextMenu {
            Button("复制 IP", action: copy)
        }
        .help(copied ? "已复制" : "复制 \(label)")
        .accessibilityLabel("复制 \(label)")
        .accessibilityValue(copied ? "\(ip)，已复制" : ip)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(ip, forType: .string) else { return }
        copiedGeneration &+= 1
        let generation = copiedGeneration
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            guard copiedGeneration == generation else { return }
            copied = false
        }
    }
}

// MARK: - Monitoring popover components

extension Theme {
    /// Use the primary ink at lower emphasis: some palettes' secondary color
    /// is too faint for small labels on a tinted surface.
    var statsSecondary: Color {
        textPrimary.opacity(0.9)
    }
}

enum PerformanceDestination {
    case activityMonitor
    case network
    case storage
    case battery

    var title: String {
        switch self {
        case .activityMonitor: "活动监视器"
        case .network: "网络设置"
        case .storage: "储存空间设置"
        case .battery: "电池设置"
        }
    }

    private var url: URL? {
        switch self {
        case .activityMonitor:
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor")
        case .network:
            URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension")
        case .storage:
            URL(string: "x-apple.systempreferences:com.apple.settings.Storage")
        case .battery:
            URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension")
        }
    }

    func open() {
        guard let url, NSWorkspace.shared.open(url) else { return }
        NotificationCenter.default.post(name: .statusItemPopoverCloseRequest, object: nil)
    }
}

struct PerformancePopover<Content: View>: View {
    let title: String
    let subtitle: String
    let symbol: String
    var destination: PerformanceDestination = .activityMonitor
    @ViewBuilder let content: Content
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(theme.accent)
                    .frame(width: 36, height: 36)
                    .background(theme.accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(theme.statsSecondary)
                }
                Spacer()
            }
            content
            Divider().overlay(theme.cardBorder.opacity(0.65))
            HStack(spacing: 10) {
                Button(action: destination.open) {
                    HStack(spacing: 5) {
                        Text(destination.title)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 8, weight: .semibold))
                            .accessibilityHidden(true)
                    }
                    .font(.caption)
                    .foregroundStyle(theme.statsSecondary)
                }
                .buttonStyle(.hoverablePlain)
                .help("打开 macOS \(destination.title)")
                Spacer()
                SettingsGearMenu()
            }
            .padding(.horizontal, 2)
        }
        .padding(14)
        .frame(width: 344)
        .foregroundStyle(theme.textPrimary)
        .background {
            if reduceTransparency {
                theme.background
            } else {
                Rectangle()
                    .fill(.regularMaterial)
                    .overlay(theme.background.opacity(0.9))
            }
        }
    }
}

struct PerformanceOverview<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(theme.cardBackground, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(theme.cardBorder.opacity(0.7), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }
}

struct PerformanceReading: View {
    let value: String?
    let suffix: String
    var size: CGFloat = 40
    var state: MetricState = .live
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(value ?? "—")
                .font(.system(size: size, weight: .semibold, design: .rounded))
                .minimumScaleFactor(0.75)
                .monospacedDigit()
                .foregroundStyle(state == .live ? theme.textPrimary : theme.statsSecondary)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: value)
            if value != nil, !suffix.isEmpty {
                Text(suffix)
                    .font(.system(size: size * 0.4, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(theme.statsSecondary)
                    .layoutPriority(1)
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
    }
}

struct UtilizationHeadline: View {
    let title: String
    let accessibilityTitle: String
    let usage: Double?
    let peak: Double?
    let state: MetricState
    @Environment(\.theme) private var theme

    var body: some View {
        let formatted = usage.map { Formatters.percent($0 * 100) }
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(theme.statsSecondary)
                    .accessibilityHidden(true)
                Spacer()
                MetricStatusBadge(state: state)
            }
            HStack(alignment: .bottom) {
                PerformanceReading(value: formatted.map { String($0.dropLast()) }, suffix: "%", state: state)
                    .accessibilityLabel(accessibilityTitle)
                    .accessibilityValue(state.describe(formatted))
                Spacer(minLength: 12)
                PerformanceDetail(
                    title: "近 \(StatsTrend.windowMinutes) 分钟峰值",
                    value: peak.map { Formatters.percent($0 * 100) } ?? "—",
                    alignment: .trailing,
                )
                .padding(.bottom, 5)
                .help("最近 \(StatsTrend.windowMinutes) 分钟内测得的最高使用率")
            }
        }
    }
}

struct TransferOverview: View {
    enum Metric {
        case network
        case disk

        var incomingLabel: String {
            self == .network ? "下行" : "读取"
        }

        var outgoingLabel: String {
            self == .network ? "上行" : "写入"
        }

        var trendLabel: String {
            self == .network ? "网络速率趋势" : "磁盘读写速率趋势"
        }

        var help: String {
            self == .network
                ? "只统计 Wi-Fi 和有线网口（en*），不重复叠加 VPN、回环或桥接接口。每点为实际采样区间的平均速率。"
                : "受支持的块存储设备合计读写速率。每点为实际采样区间的平均速率。"
        }
    }

    let metric: Metric
    let readings: TransferReadings
    @Environment(\.theme) private var theme

    var body: some View {
        let state = readings.snapshot.state
        let rates = readings.snapshot.value
        PerformanceOverview {
            HStack {
                Text(metric == .network ? "网口吞吐" : "设备读写")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .help(metric.help)
                Spacer()
                MetricStatusBadge(state: state)
            }
            HStack(spacing: 12) {
                rateReading(metric.incomingLabel, rate: rates?.incoming, color: theme.accent, dashed: false)
                Rectangle()
                    .fill(theme.cardBorder.opacity(0.65))
                    .frame(width: 1, height: 34)
                    .accessibilityHidden(true)
                rateReading(metric.outgoingLabel, rate: rates?.outgoing, color: theme.orange, dashed: true)
            }
            TimeSeriesChart(
                series: [
                    .init(label: metric.incomingLabel, color: theme.accent, points: readings.history.trend(\.incoming), fill: true),
                    .init(label: metric.outgoingLabel, color: theme.orange, points: readings.history.trend(\.outgoing), dashed: true),
                ],
                maxY: readings.maxY,
                scaleLabel: Formatters.rate(readings.maxY, expanded: true),
                accessibilityLabel: "最近 \(StatsTrend.windowMinutes) 分钟\(metric.trendLabel)",
                emptyMessage: state.title,
                formatValue: { Formatters.rate($0, expanded: true) },
            )
            .help("移动指针可查看实际采样值。断线处没有有效样本。")
            if metric == .network {
                Divider().overlay(theme.cardBorder.opacity(0.65))
                networkTotals
            }
        }
    }

    @State private var showsInterfaceTotals = false

    private var networkTotals: some View {
        let bytes = showsInterfaceTotals
            ? readings.counters.map { TransferCounters.Bytes(incoming: $0.incoming, outgoing: $0.outgoing) }
            : readings.sessionBytes
        let explanation = showsInterfaceTotals
            ? "当前 Wi-Fi 和有线网口累计计数之和；接口变化可能改变总量。"
            : "AuraBar 本次运行期间只累计有效采样区间；没有采样、睡眠或计数重置的区间不计入。"
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("流量累计", systemImage: "sum")
                    .font(.caption.weight(.medium))
                    .help(explanation)
                Spacer()
                Picker("统计范围", selection: $showsInterfaceTotals) {
                    Text("本次运行").tag(false)
                    Text("当前网口").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .fixedSize()
            }
            HStack {
                PerformanceDetail(title: "累计接收", value: bytes.map { Formatters.bytes($0.incoming, expanded: true) } ?? "—")
                Spacer(minLength: 8)
                PerformanceDetail(title: "累计发送", value: bytes.map { Formatters.bytes($0.outgoing, expanded: true) } ?? "—", alignment: .trailing)
            }
            .help(explanation)
        }
    }

    private func rateReading(_ title: String, rate: Double?, color: Color, dashed: Bool) -> some View {
        let amount = rate.map(Formatters.rateAmount)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Canvas { context, size in
                    let line = Path { path in
                        path.move(to: CGPoint(x: 1, y: size.height / 2))
                        path.addLine(to: CGPoint(x: size.width - 1, y: size.height / 2))
                    }
                    context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: dashed ? [3, 3] : []))
                }
                .frame(width: 14, height: 8)
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(theme.statsSecondary)
            }
            PerformanceReading(value: amount?.number, suffix: amount?.unit ?? "", size: 28, state: readings.snapshot.state)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)速率")
        .accessibilityValue(readings.snapshot.state.describe(amount.map { "\($0.number) \($0.unit)" }))
    }
}

struct PerformanceDetail: View {
    let title: String
    let value: String
    var alignment: HorizontalAlignment = .leading
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: alignment, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(theme.statsSecondary)
            Text(value)
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                .monospacedDigit()
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value == "—" ? "暂无读数" : value)
    }
}

extension MetricState {
    var title: String {
        switch self {
        case .collecting: "采样中"
        case .live: "实时"
        case .stale: "上次读数"
        case .unavailable: "暂不可用"
        }
    }

    func describe(_ value: String?) -> String {
        guard let value else { return title }
        return self == .live ? value : "\(title)，\(value)"
    }
}

struct MetricStatusBadge: View {
    let state: MetricState
    var liveTitle = "实时"
    @Environment(\.theme) private var theme

    var body: some View {
        let (symbol, color) = switch state {
        case .collecting: ("ellipsis.circle", theme.statsSecondary)
        case .live: ("circle.fill", theme.ok)
        case .stale: ("clock", theme.warning)
        case .unavailable: ("exclamationmark.circle", theme.statsSecondary)
        }
        PerformanceBadge(title: state == .live ? liveTitle : state.title, symbol: symbol, color: color)
            .fixedSize()
    }
}

struct PerformanceBadge: View {
    let title: String
    let symbol: String
    let color: Color

    var body: some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: symbol)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(color)
        }
        .font(.caption.weight(.semibold))
        .lineLimit(1)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.16), in: Capsule())
    }
}

struct PerformanceBar: View {
    let fraction: Double
    let color: Color
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            Capsule()
                .fill(color)
                .frame(width: geo.size.width * min(max(fraction, 0), 1))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.textPrimary.opacity(0.09), in: Capsule())
        }
        .frame(height: 8)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.24), value: fraction)
        .accessibilityHidden(true)
    }
}

struct ProcessRateLeaderboard<Accessory: View>: View {
    let title: String
    let reading: ProcessRateReading
    let emptyMessage: String
    let unavailableMessage: String
    let attributionHelp: String
    let formatRate: (Double) -> String
    @ViewBuilder let accessory: Accessory
    @Environment(\.theme) private var theme
    @ScaledMetric(relativeTo: .callout) private var rowHeight = ProcessLeaderboardRow.defaultHeight

    var body: some View {
        PerformanceOverview {
            HStack(spacing: 8) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .help(attributionHelp)
                Spacer(minLength: 0)
                accessory
            }
            VStack(spacing: 0) {
                switch reading {
                case .sampling:
                    placeholder("正在采样进程活动…", symbol: "waveform.path")
                case .unavailable:
                    placeholder(unavailableMessage, symbol: "exclamationmark.circle")
                case let .ready(rows):
                    if rows.isEmpty {
                        placeholder(emptyMessage, symbol: "minus.circle")
                    } else {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, process in
                            ProcessLeaderboardRow(
                                rank: index + 1,
                                name: process.name,
                                pid: process.pid,
                                value: formatRate(process.rate),
                                height: rowHeight,
                            )
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: listHeight, alignment: .top)
        }
    }

    private var listHeight: CGFloat {
        rowHeight * CGFloat(ProcessRateReading.limit)
    }

    private func placeholder(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.caption)
            .foregroundStyle(theme.statsSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: listHeight)
    }
}

private struct ProcessLeaderboardRow: View {
    static let defaultHeight: CGFloat = 22

    let rank: Int
    let name: String
    let pid: Int32
    let value: String
    let height: CGFloat
    @Environment(\.theme) private var theme
    @ScaledMetric(relativeTo: .caption2) private var rankWidth: CGFloat = 14

    var body: some View {
        HStack(spacing: 7) {
            Text("\(rank)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(theme.statsSecondary)
                .frame(width: rankWidth, alignment: .trailing)
            Text(name)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 7)
            Text(value)
                .font(.system(.callout, design: .rounded).weight(.medium))
                .monospacedDigit()
                .fixedSize()
        }
        .padding(.horizontal, 6)
        .frame(height: height)
        .background(theme.accent.opacity(rank == 1 ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .help("\(name) · PID \(pid)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("第 \(rank) 位，\(name)")
        .accessibilityValue(value)
    }
}

private struct ProcessLeaderboard: View {
    enum Metric {
        case cpu, memory

        var title: String {
            self == .cpu ? "CPU 占用最高的进程" : "内存占用最高的进程"
        }

        var help: String {
            self == .cpu
                ? "约每 4 秒更新。进程占满一个逻辑核心为 100%，占用多个核心可超过 100%。"
                : "约每 4 秒更新，按进程的物理内存占用排序。"
        }

        func value(for sample: ProcessSample) -> String {
            switch self {
            case .cpu: Formatters.percent(sample.cpuPercent)
            case .memory: Formatters.bytes(sample.memory, expanded: true)
            }
        }
    }

    let metric: Metric
    let ranking: ProcessRanking
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsMore = false
    @ScaledMetric(relativeTo: .callout) private var rowHeight = ProcessLeaderboardRow.defaultHeight
    private let previewCount = 5

    var body: some View {
        let processes: [ProcessSample] = if case let .ready(samples) = ranking {
            samples
        } else {
            []
        }
        let shown = Array(showsMore ? processes[...] : processes.prefix(previewCount))
        return PerformanceOverview {
            HStack(spacing: 8) {
                Text(metric.title)
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .help(metric.help)
                Spacer(minLength: 0)
                if processes.count > previewCount || showsMore {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.20)) { showsMore.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Text(showsMore ? "收起" : "更多")
                            Image(systemName: showsMore ? "chevron.up" : "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .accessibilityHidden(true)
                        }
                        .font(.caption)
                        .foregroundStyle(theme.statsSecondary)
                    }
                    .buttonStyle(.hoverablePlain)
                    .accessibilityLabel(showsMore ? "收起进程列表" : "显示更多进程")
                }
            }
            .frame(minHeight: 22)
            ScrollView {
                processRows(shown)
            }
            .scrollIndicators(showsMore ? .automatic : .hidden)
            .scrollBounceBehavior(.basedOnSize)
            .scrollDisabled(!showsMore)
            // Keep the first result and changing row counts from resizing the popover.
            .frame(height: rowHeight * CGFloat(showsMore ? 8 : previewCount))
            .accessibilityLabel(metric.title)
        }
    }

    private func processRows(_ processes: [ProcessSample]) -> some View {
        VStack(spacing: 0) {
            if processes.isEmpty {
                placeholder.frame(height: rowHeight * CGFloat(previewCount))
            } else {
                ForEach(Array(processes.enumerated()), id: \.element.id) { index, process in
                    ProcessLeaderboardRow(
                        rank: index + 1,
                        name: process.name,
                        pid: process.id.pid,
                        value: metric.value(for: process),
                        height: rowHeight,
                    )
                    .transition(.opacity)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: processes.map(\.id))
    }

    private var placeholder: some View {
        let (text, symbol) = switch ranking {
        case .sampling: ("正在采样进程…", "waveform.path")
        case .unavailable: ("暂时无法读取进程", "exclamationmark.circle")
        case .ready: (metric == .cpu ? "本次未测得进程 CPU 占用" : "本次未测得进程内存占用", "minus.circle")
        }
        return Label(text, systemImage: symbol)
            .font(.caption)
            .foregroundStyle(theme.statsSecondary)
            .frame(maxWidth: .infinity)
    }
}
