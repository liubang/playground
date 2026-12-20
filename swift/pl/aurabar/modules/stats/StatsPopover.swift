import AppKit
import SwiftUI

struct CPUPopover: View {
    @ObservedObject var store: SystemStatsStore
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsCores = false

    var body: some View {
        PerformancePopover(module: .cpu, subtitle: "处理器负载") {
            PanelCard {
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
            .foregroundStyle(theme.textSecondary)
            .padding(.vertical, 1)
        }
        .buttonStyle(.hoverablePlain)
        .disabled(!showsCores && count == 0)
        .accessibilityValue(showsCores ? "已展开" : "已折叠")
    }

    private var coreGrid: some View {
        let usages = store.cpu.perCore
        let columns = 4
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns), spacing: 6) {
            ForEach(usages.indices, id: \.self) { index in
                coreTile(index: index, usage: usages[index])
            }
        }
    }

    private func coreTile(index: Int, usage: Double) -> some View {
        let value = "\(Int((usage * 100).rounded()))%"
        return VStack(spacing: 4) {
            HStack(spacing: 3) {
                Text("\(index + 1)")
                    .foregroundStyle(theme.textSecondary)
                Spacer(minLength: 0)
                Text(value).fontWeight(.medium)
            }
            .font(PanelTypography.chartLabel)
            PerformanceBar(fraction: usage, color: theme.accent, height: 3)
        }
        .padding(.horizontal, 6)
        .frame(minHeight: 32)
        .background(theme.insetSurface, in: RoundedRectangle(cornerRadius: PanelMetrics.insetRadius))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("逻辑核心 \(index + 1)")
        .accessibilityValue(value)
    }
}

struct MemoryPopover: View {
    @ObservedObject var store: SystemStatsStore
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        PerformancePopover(module: .memory, subtitle: "压力与内存组成") {
            PanelCard {
                pressureHeader
                usageReading
                memoryComposition
            }
            ProcessLeaderboard(metric: .memory, ranking: store.topMemory)
        }
    }

    private var pressureHeader: some View {
        let (status, symbol, color, explanation) = switch store.memoryPressure {
        case .level(.normal): ("正常", "checkmark.circle", theme.ok, "系统目前可以满足内存需求。")
        case .level(.warning): ("偏高", "exclamationmark.circle.fill", theme.warning, "内存吃紧，可查看下方占用较高的进程。")
        case .level(.critical): ("严重", "exclamationmark.triangle.fill", theme.rest, "内存严重吃紧，建议关闭不用的应用。")
        case .sampling: ("采样中", "waveform.path", theme.textSecondary, "正在读取 macOS 内存压力。")
        case .unavailable: ("不可用", "minus.circle", theme.textSecondary, "未读到 macOS 内存压力。")
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                PanelSectionTitle("内存压力")
                Spacer()
                PanelBadge(title: status, symbol: symbol, color: color)
            }
            Text(explanation)
                .font(.caption)
                .foregroundStyle(theme.textSecondary)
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
                    .foregroundStyle(theme.textSecondary)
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
                            .fill(theme.gaugeInk(segment.color))
                            .frame(width: geo.size.width * Double(segment.bytes ?? 0) / Double(memory?.total ?? 1))
                    }
                    Spacer(minLength: 0)
                }
                .background(theme.track)
                .clipShape(Capsule())
                .overlay {
                    if memory == nil {
                        Capsule().strokeBorder(theme.textSecondary.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    }
                }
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
                            Circle().fill(theme.gaugeInk(segment.color)).frame(width: 6, height: 6)
                            Text(segment.title)
                                .font(.caption2)
                                .foregroundStyle(theme.textSecondary)
                        }
                        Text(value)
                            .font(PanelTypography.rowValue)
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

struct NetworkPopover: View {
    @ObservedObject var store: SystemStatsStore
    @Environment(\.theme) private var theme
    @ScaledMetric(relativeTo: .callout) private var interfaceRowHeight: CGFloat = 42
    @State private var sortByUpload = false
    @State private var showsAllInterfaces = false
    private let visibleInterfaceCount = 3

    var body: some View {
        PerformancePopover(module: .network, subtitle: "吞吐与连接", destination: .network) {
            TransferOverview(metric: .network, readings: store.networkTransfer)
            connectionCard
            processLeaderboard
        }
        .onDisappear { store.setNetworkDiagnosticsExpanded(false) }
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
            ThemedSegmented(options: [false, true], label: { $0 ? "上行" : "下行" }, selection: $sortByUpload, compact: true)
                .accessibilityLabel("排序方向")
        }
    }

    private var connectionCard: some View {
        PanelCard {
            HStack {
                PanelSectionTitle("网络连接")
                Spacer()
                PanelDisclosureButton(
                    title: "连接诊断",
                    expandedTitle: "收起诊断",
                    isExpanded: Binding(
                        get: { store.showsNetworkDiagnostics },
                        set: { store.setNetworkDiagnosticsExpanded($0) },
                    ),
                )
            }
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
                    .foregroundStyle(theme.textSecondary)
                    .help("由外部服务探测；经 VPN 或代理时，可能显示其出口地址。")
                Spacer()
                if case let .ready(infos) = store.interfaces, !infos.isEmpty, let ip = store.publicIP {
                    CopyableIPText(ip: ip, label: "公网 IPv4")
                } else {
                    Text("—")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityLabel("暂无公网 IPv4")
                }
            }
            .frame(minHeight: 18)
            if store.showsNetworkDiagnostics {
                Divider().overlay(theme.cardBorder.opacity(0.65))
                connectionDiagnostics
            }
        }
    }

    @ViewBuilder
    private var connectionDiagnostics: some View {
        if let reading = store.networkDiagnostics.liveValue {
            VStack(alignment: .leading, spacing: 7) {
                if let wifi = reading.wifi {
                    let band = wifi.bandGHz.map { "\($0.formatted()) GHz" } ?? "频段未读到"
                    let channel = wifi.channel.map { number in
                        "信道 \(number)" + (wifi.channelWidthMHz.map { "（\($0) MHz）" } ?? "")
                    } ?? "信道未读到"
                    let rate = wifi.transmitMbps.map {
                        $0.formatted(.number.precision(.fractionLength(0 ... 1))) + " Mbps"
                    }
                    let link = wifi.interface.map { "Wi-Fi 链路（\($0)）" } ?? "Wi-Fi 链路"
                    diagnosticRow(link, "\(band) · \(channel)")
                    diagnosticRow("协商发送速率", rate ?? "未读到")
                        .help("CoreWLAN 报告的当前 Wi-Fi 发送链路速率，不是实测上传或下载吞吐。")
                } else {
                    diagnosticRow("Wi-Fi 链路", "未连接或系统未提供链路信息")
                        .help("系统版本、网卡或权限设置可能限制可读取的字段。")
                }

                diagnosticRow("IPv4 网关", gatewayText(reading.primary?.ipv4Gateway, sourceAvailable: reading.primary != nil))
                diagnosticRow("IPv6 网关", gatewayText(reading.primary?.ipv6Gateway, sourceAvailable: reading.primary != nil))
                diagnosticRow("DNS 服务器", diagnosticList(reading.primary?.dnsServers, empty: "主配置未报告", separator: "\n"))
                diagnosticNote("网关和 DNS 仅来自系统主配置，不代表实际路由或各域名使用的 DNS。")

                vpnRow
                diagnosticRow("活动隧道候选", diagnosticList(reading.tunnelCandidates, empty: "未发现"))
                diagnosticNote("隧道候选仅按接口和地址推断，不代表 VPN 已连接或流量经过该接口。")
                diagnosticRow("系统代理（主配置）", diagnosticList(reading.proxyModes?.map(\.rawValue), empty: "未见启用项"))
                    .help("只显示系统启用项，不执行 PAC，也不判断指定应用或目标是否经代理。")
            }
        } else {
            diagnosticNote(store.networkDiagnostics.state == .collecting ? "正在读取连接诊断…" : "暂时无法读取链路和主配置")
            vpnRow
        }
    }

    private var vpnRow: some View {
        let reading = store.vpnStatus
        let value = reading.state == .collecting ? "正在读取…" : diagnosticList(reading.liveValue, empty: "未发现", separator: "\n")
        return diagnosticRow("已连接的系统 VPN", value)
            .help("只列系统接口能确认已连接的服务；部分客户端可能不在此列。")
    }

    private func gatewayText(_ gateway: SystemSampler.PrimaryNetworkConfiguration.Gateway?, sourceAvailable: Bool) -> String {
        guard let gateway else { return sourceAvailable ? "主配置未报告" : "暂时无法读取" }
        return gateway.address + (gateway.interface.map { "（\($0)）" } ?? "")
    }

    private func diagnosticList(_ values: [String]?, empty: String, separator: String = "、") -> String {
        guard let values else { return "暂时无法读取" }
        return values.isEmpty ? empty : values.joined(separator: separator)
    }

    private func diagnosticRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .foregroundStyle(theme.textSecondary)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            Text(value)
                .foregroundStyle(theme.textPrimary)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }

    private func diagnosticNote(_ note: String) -> some View {
        Text(note)
            .font(.caption2)
            .foregroundStyle(theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func connectionMessage(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption)
            .foregroundStyle(theme.textSecondary)
            .frame(maxWidth: .infinity, minHeight: interfaceRowHeight)
    }

    private func interfaceList(_ infos: [SystemSampler.InterfaceInfo]) -> some View {
        VStack(spacing: 2) {
            ForEach(infos.prefix(showsAllInterfaces ? infos.count : visibleInterfaceCount)) { info in
                interfaceRow(info)
            }
            if infos.count > visibleInterfaceCount {
                PanelDisclosureButton(
                    title: "还有 \(infos.count - visibleInterfaceCount) 个接口",
                    expandedTitle: "收起其他接口",
                    isExpanded: $showsAllInterfaces,
                )
            }
        }
    }

    private func interfaceRow(_ info: SystemSampler.InterfaceInfo) -> some View {
        HStack(spacing: 8) {
            PanelSymbolBadge(symbol: info.kind == .wifi ? "wifi" : "cable.connector", color: theme.accent, size: 26)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(info.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(info.title)
                    Spacer(minLength: 0)
                    if info.isPrimary {
                        PanelBadge(title: "默认路由", color: theme.accent).fixedSize()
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
            Circle().fill(theme.markInk(color)).frame(width: 6, height: 6)
            Text("\(rssi) dBm · \(label)")
                .monospacedDigit()
        }
        .font(.caption2)
        .foregroundStyle(theme.textSecondary)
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
                    .foregroundStyle(hovering ? theme.textInk(theme.accent) : theme.textPrimary)
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(copied ? theme.markInk(theme.ok) : theme.textSecondary)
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
                    .stroke(theme.markInk(theme.accent).opacity(0.6), lineWidth: 1)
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
    let module: MenuBarModule
    let subtitle: String
    var destination: PerformanceDestination = .activityMonitor
    @ViewBuilder let content: Content
    @Environment(\.theme) private var theme

    var body: some View {
        PopoverPanel {
            PanelHeader(title: module.title, subtitle: subtitle, symbol: module.symbol, color: module.panelColor(in: theme))
        } content: {
            content
        } footer: {
            PanelFooter {
                PanelFooterLink(title: destination.title, action: destination.open)
                    .help("打开 macOS \(destination.title)")
            }
        }
    }
}

struct PerformanceReading: View {
    let value: String?
    let suffix: String
    var size: CGFloat = 38
    var state: MetricState = .live
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: size < 20 ? 2 : 4) {
            Text(value ?? "—")
                .font(PanelTypography.number(size))
                .minimumScaleFactor(0.75)
                .foregroundStyle(state == .live ? theme.textPrimary : theme.textSecondary)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: value)
            if value != nil, !suffix.isEmpty {
                Text(suffix)
                    .font(PanelTypography.number(max(10, size * 0.4), weight: .medium))
                    .minimumScaleFactor(0.85)
                    .foregroundStyle(theme.textSecondary)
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
                    .foregroundStyle(theme.textSecondary)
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

        var module: MenuBarModule {
            self == .network ? .network : .disk
        }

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
        let incomingColor = metric.module.panelColor(in: theme)
        PanelCard {
            HStack {
                PanelSectionTitle(metric == .network ? "网口吞吐" : "设备读写")
                    .help(metric.help)
                Spacer()
                MetricStatusBadge(state: state)
            }
            HStack(spacing: 12) {
                rateReading(metric.incomingLabel, rate: rates?.incoming, color: incomingColor, dashed: false)
                Rectangle()
                    .fill(theme.rule)
                    .frame(width: 1, height: 34)
                    .accessibilityHidden(true)
                rateReading(metric.outgoingLabel, rate: rates?.outgoing, color: theme.orange, dashed: true)
            }
            TimeSeriesChart(
                series: [
                    .init(label: metric.incomingLabel, color: incomingColor, points: readings.history.trend(\.incoming), fill: true),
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
                ThemedSegmented(options: [false, true], label: { $0 ? "当前网口" : "本次运行" }, selection: $showsInterfaceTotals, compact: true)
                    .accessibilityLabel("统计范围")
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
                    context.stroke(line, with: .color(theme.markInk(color)), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: dashed ? [3, 3] : []))
                }
                .frame(width: 14, height: 8)
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(theme.textSecondary)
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
                .foregroundStyle(theme.textSecondary)
            Text(value)
                .font(PanelTypography.rowValue)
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
    @Environment(\.theme) private var theme

    var body: some View {
        if state != .live {
            let (symbol, color) = switch state {
            case .collecting: ("ellipsis.circle", theme.textSecondary)
            case .stale: ("clock", theme.warning)
            case .live, .unavailable: ("exclamationmark.circle", theme.textSecondary)
            }
            PanelBadge(title: state.title, symbol: symbol, color: color)
                .fixedSize()
        }
    }
}

struct PerformanceBar: View {
    let fraction: Double?
    let color: Color
    var height: CGFloat = 7
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(theme.track)
                if let fraction, fraction.isFinite {
                    Capsule()
                        .fill(theme.gaugeInk(color))
                        .frame(width: geo.size.width * min(max(fraction, 0), 1))
                } else {
                    Capsule().strokeBorder(theme.gaugeInk(theme.textSecondary), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                }
            }
        }
        .frame(height: height)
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
        PanelCard {
            HStack(spacing: 8) {
                PanelSectionTitle(title).help(attributionHelp)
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
            .foregroundStyle(theme.textSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: listHeight)
    }
}

private struct ProcessLeaderboardRow: View {
    static let defaultHeight: CGFloat = 25

    let rank: Int
    let name: String
    let pid: Int32
    let value: String
    let height: CGFloat
    @Environment(\.theme) private var theme
    @ScaledMetric(relativeTo: .caption2) private var rankWidth: CGFloat = 14

    var body: some View {
        HStack(spacing: 8) {
            Text("\(rank)")
                .font(PanelTypography.chartLabel.weight(rank == 1 ? .semibold : .regular))
                .foregroundStyle(rank == 1 ? theme.textInk(theme.accent, on: theme.insetSurface) : theme.textSecondary)
                .frame(width: rankWidth, alignment: .trailing)
            Text(name)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 7)
            Text(value)
                .font(PanelTypography.rowValue)
                .fixedSize()
        }
        .padding(.horizontal, 6)
        .frame(height: height)
        .background(rank == 1 ? theme.insetSurface : .clear, in: RoundedRectangle(cornerRadius: PanelMetrics.insetRadius))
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
        return PanelCard {
            HStack(spacing: 8) {
                PanelSectionTitle(metric.title).help(metric.help)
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
                        .foregroundStyle(theme.textSecondary)
                    }
                    .buttonStyle(.hoverablePlain)
                    .accessibilityLabel(showsMore ? "收起进程列表" : "显示更多进程")
                }
            }
            .frame(minHeight: 22)
            processRows(shown)
                .frame(minHeight: rowHeight * CGFloat(previewCount), alignment: .top)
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
            .foregroundStyle(theme.textSecondary)
            .frame(maxWidth: .infinity)
    }
}
