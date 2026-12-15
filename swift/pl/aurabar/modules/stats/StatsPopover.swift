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

/// The CPU popover: big percentage with a usage sparkline, and a
/// per-core bar breakdown.
struct CPUPopover: View, StatsPopoverContent {
    @ObservedObject var store: SystemStatsStore
    @AppStorage("themePreference") var themePreference = ThemePreference.system.rawValue
    @AppStorage(ThemeKind.key) var themeKind = ThemeKind.everforest.rawValue
    // Feeds the theme accent override; subscribing re-renders on change.
    @AppStorage(AccentColor.key) var accentHex = ""
    @Environment(\.colorScheme) var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            usageCard
            if !store.perCoreUsage.isEmpty {
                perCoreCard
            }
            topProcessesCard
            StatsFooter(cadenceLabel: "整机约 2s · 进程约 4s")
        }
        .padding(12)
        .frame(width: 316)
        .foregroundStyle(theme.textPrimary)
        .background(theme.background)
        .environment(\.theme, theme)
        .preferredColorScheme(pinnedColorScheme)
    }

    private var usageCard: some View {
        let value = store.cpuUsage.map { "\(Int(($0 * 100).rounded()))%" } ?? "--"
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("CPU", systemImage: "cpu")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                Spacer()
                Text(value)
                    .font(.system(.title3, design: .rounded).weight(.semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            TimeSeriesChart(
                series: [TimeSeriesChart.Series(color: theme.accent, values: store.cpuHistory, fill: true)],
                maxY: 1,
                yLabel: { "\(Int($0 * 100))" },
                xLabels: chartTimeLabels(count: store.cpuHistory.count),
                accessibilityLabel: "CPU 使用率趋势图",
                accessibilityValue: store.cpuUsage == nil ? "正在采样" : "当前 \(value)",
            )
        }
        .cardStyle()
    }

    private var perCoreCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("每核心")
                .font(.caption)
                .foregroundStyle(theme.textSecondary)
            HStack(alignment: .bottom, spacing: 4) {
                ForEach(Array(store.perCoreUsage.enumerated()), id: \.offset) { _, usage in
                    GeometryReader { geo in
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(theme.background)
                            RoundedRectangle(cornerRadius: 2)
                                .fill(theme.accent)
                                .frame(height: max(geo.size.height * usage, 2))
                        }
                    }
                    .frame(height: 36)
                }
            }
            .animation(.easeInOut(duration: 0.3), value: store.perCoreUsage)
        }
        .cardStyle()
    }

    private var topProcessesCard: some View {
        let processes = store.topCPU ?? []
        return TopProcessesCard(
            title: "CPU 占用 TOP 10",
            processes: processes,
            valueColor: theme.accent,
            valueText: { Formatters.percent($0.cpuPercent) },
            valueRatio: { $0.cpuPercent / (processes.first?.cpuPercent ?? 1) },
            emptyMessage: store.topCPU == nil ? "正在采样进程…" : "本次未测得进程 CPU 占用",
        )
    }
}

/// The memory popover: usage pair with a fill bar, and the app / wired /
/// compressed breakdown.
struct MemoryPopover: View, StatsPopoverContent {
    @ObservedObject var store: SystemStatsStore
    @AppStorage("themePreference") var themePreference = ThemePreference.system.rawValue
    @AppStorage(ThemeKind.key) var themeKind = ThemeKind.everforest.rawValue
    // Feeds the theme accent override; subscribing re-renders on change.
    @AppStorage(AccentColor.key) var accentHex = ""
    @Environment(\.colorScheme) var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            usageCard
            if let memory = store.memory {
                breakdownCard(memory)
            }
            if !store.topMemory.isEmpty {
                topProcessesCard
            }
            StatsFooter(cadenceLabel: "内存约 2s · 进程约 4s")
        }
        .padding(12)
        .frame(width: 316)
        .foregroundStyle(theme.textPrimary)
        .background(theme.background)
        .environment(\.theme, theme)
        .preferredColorScheme(pinnedColorScheme)
    }

    private var usageCard: some View {
        let memory = store.memory
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("内存", systemImage: "memorychip")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                Spacer()
                Text(memory.map { Formatters.usagePair($0.used, $0.total) } ?? "--")
                    .font(.system(.callout, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(theme.textPrimary)
            }
            if let memory {
                GeometryReader { geo in
                    let segments = [memory.app, memory.wired, memory.compressed]
                    let colors = [theme.aqua, theme.accent, theme.orange]
                    HStack(spacing: 0) {
                        ForEach(segments.indices, id: \.self) { index in
                            let fraction = Double(segments[index]) / Double(memory.total)
                            Rectangle()
                                .fill(colors[index])
                                .frame(width: geo.size.width * fraction)
                        }
                        Spacer(minLength: 0)
                    }
                    .background(theme.background)
                    .clipShape(Capsule())
                }
                .frame(height: 5)
                .animation(.easeInOut(duration: 0.3), value: memory.fraction)
            }
        }
        .cardStyle()
    }

    private func breakdownCard(_ memory: SystemSampler.MemoryBreakdown) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            breakdownRow("应用内存", value: memory.app, color: theme.aqua)
            breakdownRow("固定内存", value: memory.wired, color: theme.accent)
            breakdownRow("被压缩", value: memory.compressed, color: theme.orange)
        }
        .cardStyle()
    }

    private var topProcessesCard: some View {
        TopProcessesCard(
            title: "内存占用 TOP 10",
            processes: store.topMemory,
            valueColor: theme.orange,
            valueText: { Formatters.bytes($0.memory) },
            valueRatio: { Double($0.memory) / Double(max(store.topMemory.first?.memory ?? 1, 1)) },
        )
    }

    private func breakdownRow(_ name: String, value: UInt64, color: Color) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(name)
                .font(.callout)
                .foregroundStyle(theme.textSecondary)
            Spacer()
            Text(Formatters.bytes(value))
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(theme.textPrimary)
        }
    }
}

/// The network popover: current up/down rates with a dual sparkline,
/// and cumulative totals since boot.
struct NetworkPopover: View, StatsPopoverContent {
    @ObservedObject var store: SystemStatsStore
    @AppStorage("themePreference") var themePreference = ThemePreference.system.rawValue
    @AppStorage(ThemeKind.key) var themeKind = ThemeKind.everforest.rawValue
    // Feeds the theme accent override; subscribing re-renders on change.
    @AppStorage(AccentColor.key) var accentHex = ""
    @Environment(\.colorScheme) var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            connectionCard
            ratesCard
            totalsCard
            StatsFooter()
        }
        .padding(12)
        .frame(width: 316)
        .foregroundStyle(theme.textPrimary)
        .background(theme.background)
        .environment(\.theme, theme)
        .preferredColorScheme(pinnedColorScheme)
    }

    /// The "connections" card: one row per active interface (Wi-Fi /
    /// ethernet / …), the default-route one marked and sorted first,
    /// plus Wi-Fi signal strength, local and public IP.
    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            if store.interfaces.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "network.slash")
                        .foregroundStyle(theme.textSecondary)
                    Text("未连接")
                        .font(.callout)
                        .foregroundStyle(theme.textSecondary)
                }
            } else {
                ForEach(Array(store.interfaces.enumerated()), id: \.offset) { index, info in
                    if index > 0 {
                        Divider().overlay(theme.cardBorder)
                    }
                    interfaceRow(info)
                }
            }
            if let publicIP = store.publicIP {
                HStack {
                    Spacer()
                    CopyableIPText(ip: publicIP, prefix: "公网", color: theme.textSecondary)
                }
            }
        }
        .cardStyle()
    }

    private func interfaceRow(_ info: SystemSampler.InterfaceInfo) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: info.kind == .wifi ? "wifi" : "cable.connector")
                    .foregroundStyle(theme.accent)
                Text(info.title)
                    .font(.callout)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    // SSIDs often share a prefix; the tail is what
                    // distinguishes them.
                    .truncationMode(.middle)
                if info.isPrimary {
                    Text("默认")
                        .font(.caption2)
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(theme.accent.opacity(0.15), in: Capsule())
                }
                Spacer()
                if let rssi = info.rssi {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(signalColor(rssi))
                            .frame(width: 6, height: 6)
                        Text("\(rssi) dBm · \(signalLabel(rssi))")
                    }
                    .font(.caption2)
                    .foregroundStyle(theme.textSecondary)
                }
            }
            Group {
                if let localIP = info.localIP {
                    CopyableIPText(ip: localIP, color: theme.textPrimary)
                } else {
                    Text("—")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(theme.textPrimary)
                }
            }
            .padding(.leading, 20)
        }
    }

    private func signalColor(_ rssi: Int) -> Color {
        if rssi >= -60 {
            return theme.ok
        }
        if rssi >= -70 {
            return theme.warning
        }
        return theme.rest
    }

    private func signalLabel(_ rssi: Int) -> String {
        if rssi >= -50 {
            return "极强"
        }
        if rssi >= -60 {
            return "良好"
        }
        if rssi >= -70 {
            return "一般"
        }
        return "较差"
    }

    private var ratesCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("网络", systemImage: "network")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                Spacer()
                HStack(spacing: 8) {
                    Text("↑\(Formatters.rate(store.upRate))")
                        .foregroundStyle(theme.orange)
                    Text("↓\(Formatters.rate(store.downRate))")
                        .foregroundStyle(theme.accent)
                }
                .font(.system(.callout, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
            }
            TimeSeriesChart(
                series: [
                    TimeSeriesChart.Series(color: theme.accent, values: store.downHistory, fill: true),
                    TimeSeriesChart.Series(color: theme.orange, values: store.upHistory),
                ],
                maxY: store.networkYMax,
                yLabel: { Formatters.rate($0) },
                xLabels: chartTimeLabels(count: store.downHistory.count),
                accessibilityLabel: "网络速率趋势图",
                accessibilityValue: "下行 \(Formatters.rate(store.downRate))每秒，上行 \(Formatters.rate(store.upRate))每秒",
            )
        }
        .cardStyle()
    }

    private var totalsCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            totalRow("累计下载", value: store.downTotal, color: theme.accent)
            // Dot colors mirror the chart series: down = accent, up = orange.
            totalRow("累计上传", value: store.upTotal, color: theme.orange)
        }
        .cardStyle()
    }

    private func totalRow(_ name: String, value: UInt64, color: Color) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(name)
                .font(.callout)
                .foregroundStyle(theme.textSecondary)
            Spacer()
            Text(Formatters.bytes(value))
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(theme.textPrimary)
        }
    }
}

// MARK: - Shared pieces

/// A copyable IP line in the network popover: single-click writes the
/// address to the pasteboard, turns the line success-green and reveals
/// a checkmark for a moment; hover tints the text with the accent
/// color; right-click offers a context menu as the discoverable
/// fallback. The row's only action is copying, so a mis-tap's worst
/// outcome is a changed pasteboard — hence the cheap single click over
/// a double click. The copied state and its reset are pure view state
/// — the store stays untouched. A generation token keeps a fast second
/// tap from being undone by the first tap's delayed reset.
private struct CopyableIPText: View {
    let ip: String
    /// Static prefix shown before the address ("公网 " on the public
    /// row, empty for interface rows).
    var prefix: String = ""
    /// Base text color, replaced by theme.ok while the confirmation
    /// flash is visible.
    var color: Color

    @Environment(\.theme) private var theme
    /// Seconds the confirmation stays visible.
    private let feedbackLifetime = 1.2
    @State private var copied = false
    @State private var copiedGeneration = 0
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: copy) {
            HStack(spacing: 4) {
                if !prefix.isEmpty {
                    Text(prefix)
                        .font(.caption)
                        .foregroundStyle(textColor)
                }
                Text(ip)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(textColor)
                // The checkmark slot has a fixed size and only toggles
                // opacity — swapping the text for "✓ 已复制" would
                // change the row's width and visibly jump the card's
                // layout (worst on the right-aligned public-IP row).
                Image(systemName: "checkmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(theme.ok)
                    .opacity(copied ? 1 : 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { hovering = $0 }
        .overlay {
            // .plain suppresses the standard focus ring; draw a quiet
            // one so Tab navigation stays visible.
            if focused {
                RoundedRectangle(cornerRadius: 3)
                    .stroke(theme.accent.opacity(0.6), lineWidth: 1)
                    .padding(-2)
                    .allowsHitTesting(false)
            }
        }
        .contextMenu {
            Button("拷贝 IP", action: copy)
        }
        .help("点击拷贝 IP")
    }

    /// copied (success green) > hovered (accent) > resting color.
    private var textColor: Color {
        if copied {
            return theme.ok
        }
        return hovering ? theme.accent : color
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ip, forType: .string)
        copiedGeneration &+= 1
        let generation = copiedGeneration
        withAnimation(.easeInOut(duration: 0.15)) {
            copied = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(feedbackLifetime))
            guard copiedGeneration == generation else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                copied = false
            }
        }
    }
}

private let chartTimeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss"
    return formatter
}()

/// Bottom time labels matching TimeSeriesChart's even label spacing:
/// the i-th label describes the sample at index i·(count−1)/(ticks−1),
/// so every label sits exactly above the data it describes and the
/// rightmost label is the newest sample ("now"). Shared by the stats
/// and GPU popovers.
func chartTimeLabels(count: Int) -> [String] {
    guard count > 1 else { return [] }
    let ticks = 4
    return (0 ..< ticks).map { i in
        let index = i * (count - 1) / (ticks - 1)
        let date = Date().addingTimeInterval(-Double(count - 1 - index) * 2)
        return chartTimeFormatter.string(from: date)
    }
}

/// A top-10 process list card: process name on the left (middle-
/// truncated), a mini proportion bar and the colored value on the
/// right.
private struct TopProcessesCard: View {
    let title: String
    let processes: [ProcessSample]
    let valueColor: Color
    let valueText: (ProcessSample) -> String
    /// 0...1 fill ratio for the proportion bar.
    let valueRatio: (ProcessSample) -> Double
    var emptyMessage: String?

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption)
                .foregroundStyle(theme.textSecondary)
            if processes.isEmpty, let emptyMessage {
                Text(emptyMessage)
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
            }
            ForEach(processes) { process in
                HStack(spacing: 8) {
                    Text(process.name)
                        .font(.caption)
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    ratioBar(valueRatio(process))
                    Text(valueText(process))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(valueColor)
                        .frame(minWidth: 46, alignment: .trailing)
                }
            }
        }
        .cardStyle()
    }

    private func ratioBar(_ ratio: Double) -> some View {
        ZStack(alignment: .leading) {
            Capsule().fill(theme.background)
            Capsule()
                .fill(valueColor.opacity(0.75))
                .frame(width: 28 * min(max(ratio, 0), 1))
        }
        .frame(width: 28, height: 3)
    }
}

/// Footer shared by the stats popovers: a cadence note on the left,
/// settings menu on the right. Each module passes its own cadence
/// description — stats show the sampling/window format, battery shows
/// its event-driven refresh model.
struct StatsFooter: View, StatsPopoverContent {
    /// Bottom-left note describing how this module's data refreshes.
    var cadenceLabel = "2s 采样 · 2 分钟窗口"

    @AppStorage("themePreference") var themePreference = ThemePreference.system.rawValue
    @AppStorage(ThemeKind.key) var themeKind = ThemeKind.everforest.rawValue
    // Feeds the theme accent override; subscribing re-renders on change.
    @AppStorage(AccentColor.key) var accentHex = ""
    @Environment(\.colorScheme) var colorScheme

    var body: some View {
        HStack(spacing: 10) {
            Text(cadenceLabel)
                .font(.caption)
                .foregroundStyle(theme.textSecondary)
            Spacer()
            SettingsGearMenu()
        }
        .padding(.horizontal, 2)
    }
}
