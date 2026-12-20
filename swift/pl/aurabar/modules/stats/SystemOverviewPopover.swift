import SwiftUI

/// The overview and standalone items host the same detail views. Only the
/// selected page is mounted, so each route has one header, footer and scroll view.
struct SystemOverviewPopover: View {
    @ObservedObject var route: OverviewRoute
    let stats: SystemStatsStore
    let gpu: GPUStore
    let disk: DiskStore
    let battery: BatteryStore
    let audio: AudioOutputStore

    var body: some View {
        if let module = route.detail {
            detail(for: module)
                .environment(\.overviewRoute, route)
        } else {
            LiveSystemOverview(stats: stats, gpu: gpu, disk: disk, battery: battery, audio: audio, select: route.showDetail)
        }
    }

    @ViewBuilder
    private func detail(for module: MenuBarModule) -> some View {
        switch module {
        case .cpu: CPUPopover(store: stats)
        case .gpu: GPUPopover(store: gpu)
        case .memory: MemoryPopover(store: stats)
        case .network: NetworkPopover(store: stats)
        case .disk: DiskPopover(store: disk)
        case .battery: BatteryPopover(store: battery)
        case .calendar, .weather, .overview: EmptyView()
        }
    }
}

/// Only the live adapter observes hardware samples. The appearance preview
/// uses fixed readings and in-memory controls instead.
private struct LiveSystemOverview: View {
    @ObservedObject var stats: SystemStatsStore
    @ObservedObject var gpu: GPUStore
    @ObservedObject var disk: DiskStore
    @ObservedObject var battery: BatteryStore
    let audio: AudioOutputStore
    let select: (MenuBarModule) -> Void

    var body: some View {
        let cpu = stats.cpu.snapshot
        let cores = stats.cpu.perCore.count
        let device = gpu.readings.busiest
        let memory = stats.memory
        let capacity = disk.capacity
        let volume = capacity.value
        let available = volume.map { Formatters.storageAmount($0.available) }
        SystemOverviewSummary(
            readings: SystemOverviewReadings(
                cpu: .init(fraction: cpu.value, caption: cores == 0 ? "整机负载" : "\(cores) 个逻辑核心", state: cpu.state),
                gpu: .init(fraction: device?.utilization, caption: device?.name ?? "图形负载", state: gpu.readings.state),
                memory: .init(
                    fraction: memory.value?.fraction,
                    caption: memory.value.map { "已用 \(Formatters.usagePair($0.used, $0.total))" } ?? "物理内存",
                    state: memory.state,
                ),
                memoryPressure: stats.memoryPressure,
                disk: .init(
                    fraction: volume.flatMap { $0.total > 0 ? Double($0.used) / Double($0.total) : nil },
                    caption: available.map { "可用 \($0.number) \($0.unit)" } ?? "启动卷空间",
                    state: capacity.state,
                ),
                network: stats.networkTransfer.snapshot,
                diskIO: disk.transfer.snapshot,
                battery: battery.presence == .present ? battery.charge : nil,
            ),
            select: select,
        ) {
            KeepAwakeRow(prevention: battery.sleepPrevention)
        } audioOutput: {
            AudioOutputCard(store: audio)
        }
    }
}

/// Exercise the same controls with in-memory state: no IOKit, HAL, or preferences.
struct SystemOverviewAppearancePreview: View {
    @StateObject private var power = BatterySleepPrevention(
        sessionState: .init(screenLocked: false, isActive: true),
        beginActivity: { _, _ in NSObject() },
        endActivity: { _ in },
    )
    @StateObject private var audio = AudioOutputStore(backend: PreviewAudioOutputBackend())

    var body: some View {
        SystemOverviewSummary(readings: Self.sample) {
            KeepAwakeRow(prevention: power)
        } audioOutput: {
            AudioOutputCard(store: audio)
        }
        .onAppear { audio.setActive(true) }
        .onDisappear {
            audio.setActive(false, finishPendingSelection: false)
            power.stopForTermination()
        }
    }

    private static let sample: SystemOverviewReadings = {
        let now = ContinuousClock.now
        var network = MetricSnapshot<TransferReadings.Rates>()
        network.record(.init(incoming: 1_572_864, outgoing: 131_072), at: now)
        var diskIO = MetricSnapshot<TransferReadings.Rates>()
        diskIO.record(.init(incoming: 5_242_880, outgoing: 524_288), at: now)
        var battery = MetricSnapshot<BatteryInfo>()
        battery.record(.init(percentage: 82, powerState: .batteryPower), at: now)
        return SystemOverviewReadings(
            cpu: .init(fraction: 0.28, caption: "12 个逻辑核心", state: .live),
            gpu: .init(fraction: 0.12, caption: "Apple GPU", state: .live),
            memory: .init(fraction: 0.66, caption: "已用 10.5 / 16 GiB", state: .live),
            memoryPressure: .level(.normal),
            disk: .init(fraction: 0.49, caption: "可用 512 GB", state: .live),
            network: network,
            diskIO: diskIO,
            battery: battery,
        )
    }()
}

private actor PreviewAudioOutputBackend: AudioOutputBackend {
    private static let devices: [AudioOutputDevice] = [
        .init(id: .init(object: 1, uid: "preview-speakers"), name: "MacBook 扬声器"),
        .init(id: .init(object: 2, uid: "preview-headphones"), name: "蓝牙耳机"),
    ]
    private var device = devices[0]
    private var volume = 0.62
    private var muted = false

    func select(_ id: AudioOutputDevice.ID, permit: AudioOutputSelectionPermit) async -> AudioOutputIssue? {
        guard let next = Self.devices.first(where: { $0.id == id }) else { return .deviceChanged }
        if permit.tryCommit() {
            device = next
        }
        return nil
    }

    func update(demand: AudioOutputDemand, command: AudioOutputCommand?) async -> AudioOutputUpdate {
        let target = AudioOutputControlTarget(device: device.id, dataSource: .unsupported, activationID: demand.id, revision: demand.routeRevision)
        switch command {
        case let .volume(request, value)? where request == target: volume = value
        case let .mute(request, value)? where request == target: muted = value
        default: break
        }
        return AudioOutputUpdate(
            snapshot: .init(
                devices: Self.devices, current: device, controlTarget: target,
                routeRevision: target.revision, canSwitch: true, volume: volume, muted: muted, liveUpdates: true,
            ),
            writeIssue: nil,
        )
    }

    func stop() async {}
}

struct SystemOverviewReadings {
    struct Resource {
        let fraction: Double?
        let caption: String
        let state: MetricState
    }

    let cpu: Resource
    let gpu: Resource
    let memory: Resource
    let memoryPressure: MemoryPressureReading
    let disk: Resource
    let network: MetricSnapshot<TransferReadings.Rates>
    let diskIO: MetricSnapshot<TransferReadings.Rates>
    let battery: MetricSnapshot<BatteryInfo>?
}

struct SystemOverviewSummary<PowerControl: View, AudioOutput: View>: View {
    let readings: SystemOverviewReadings
    var select: ((MenuBarModule) -> Void)?
    @ViewBuilder let powerControl: PowerControl
    @ViewBuilder let audioOutput: AudioOutput

    @Environment(\.theme) private var theme
    private let columns = Array(repeating: GridItem(.flexible(), spacing: PanelMetrics.gridGap, alignment: .top), count: 2)

    var body: some View {
        PopoverPanel {
            PanelHeader(title: MenuBarModule.overview.title, subtitle: "资源、传输与系统控制", symbol: MenuBarModule.overview.symbol)
        } content: {
            OverviewSection(title: "资源用量") {
                LazyVGrid(columns: columns, spacing: PanelMetrics.gridGap) {
                    resource(.cpu, reading: readings.cpu, style: .ring)
                    resource(.gpu, reading: readings.gpu, style: .ring)
                    memoryTile
                    resource(.disk, reading: readings.disk, style: .bar)
                }
            }
            OverviewSection(title: "传输速率") {
                LazyVGrid(columns: columns, spacing: PanelMetrics.gridGap) {
                    OverviewTransferTile(metric: .network, snapshot: readings.network, action: action(for: .network))
                    OverviewTransferTile(metric: .disk, snapshot: readings.diskIO, action: action(for: .disk))
                }
            }
            OverviewSection(title: "电源管理") {
                PanelCard {
                    if let charge = readings.battery {
                        batteryRow(charge)
                        PanelRule()
                    }
                    powerControl
                }
            }
            audioOutput
        } footer: {
            PanelFooter {
                let destination = PerformanceDestination.activityMonitor
                PanelFooterLink(title: destination.title, action: destination.open)
            }
        }
    }

    private func action(for module: MenuBarModule) -> (() -> Void)? {
        select.map { select in { select(module) } }
    }

    private func resource(
        _ module: MenuBarModule,
        reading: SystemOverviewReadings.Resource,
        style: OverviewGaugeTile.Style,
        color: Color? = nil,
    ) -> some View {
        OverviewGaugeTile(module: module, reading: reading, color: color ?? module.panelColor(in: theme), style: style, action: action(for: module))
    }

    private var memoryTile: some View {
        let memory = readings.memory
        let (caption, color) = switch readings.memoryPressure {
        case .level(.warning): ("内存压力偏高", theme.warning)
        case .level(.critical): ("内存压力严重", theme.rest)
        default: (memory.caption, MenuBarModule.memory.panelColor(in: theme))
        }
        let reading = SystemOverviewReadings.Resource(fraction: memory.fraction, caption: caption, state: memory.state)
        return resource(.memory, reading: reading, style: .bar, color: color)
    }

    private func batteryRow(_ charge: MetricSnapshot<BatteryInfo>) -> some View {
        let value = charge.value.map { "\($0.percentage)%" }
        let status = charge.liveValue.map { info in
            switch info.powerState {
            case .charging: "充电中"
            case .charged: info.percentage == 100 ? "已充满" : "已充电"
            case .externalPower: "外接电源"
            case .batteryPower: info.percentage <= 20 ? "低电量" : "电池供电"
            }
        }
        let detail = status ?? charge.state.title
        let spokenValue = value.map { reading in status.map { "\(reading)，\($0)" } ?? reading }
        let isLow = charge.liveValue.map { $0.powerState == .batteryPower && $0.percentage <= 20 } == true
        let color = isLow ? theme.rest : MenuBarModule.battery.panelColor(in: theme)
        let action = action(for: .battery)
        let row = HStack(spacing: 8) {
            PanelSymbolBadge(
                symbol: charge.liveValue?.isCharging == true ? "battery.100.bolt" : MenuBarModule.battery.symbol,
                color: color, size: 26,
            )
            Text("电池").font(PanelTypography.label)
            Spacer(minLength: 6)
            Text(detail)
                .font(PanelTypography.caption)
                .foregroundStyle(theme.textSecondary)
            PerformanceBar(fraction: charge.value.map { Double($0.percentage) / 100 }, color: charge.state == .stale ? theme.warning : color, height: 5)
                .frame(width: 46)
            Text(value ?? "—").font(PanelTypography.rowValue)
            OverviewChevron(visible: action != nil)
        }
        return Group {
            if let action {
                Button(action: action) { row }.buttonStyle(.hoverablePlain)
                    .padding(.horizontal, -6)
            } else {
                row.padding(.vertical, 3).accessibilityElement(children: .ignore)
            }
        }
        .accessibilityLabel("电池")
        .accessibilityValue(charge.state.describe(spokenValue))
        .accessibilityHint(action == nil ? "" : "打开电池详情")
    }
}

private struct OverviewSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            PanelSectionTitle(title)
                .foregroundStyle(theme.textSecondary)
                .padding(.leading, 2)
            content
        }
    }
}

private struct OverviewTile<Content: View>: View {
    let action: (() -> Void)?
    @ViewBuilder let content: Content

    var body: some View {
        let label = content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(PanelMetrics.cardInset)
        if let action {
            Button(action: action) { label }.buttonStyle(.panelCard)
        } else {
            label.panelCardSurface().accessibilityElement(children: .ignore)
        }
    }
}

private struct OverviewGaugeTile: View {
    enum Style { case ring, bar }

    let module: MenuBarModule
    let reading: SystemOverviewReadings.Resource
    let color: Color
    let style: Style
    let action: (() -> Void)?

    @Environment(\.theme) private var theme

    var body: some View {
        let fraction = reading.fraction.flatMap { $0.isFinite ? $0 : nil }
        let value = fraction.map { Formatters.percent($0 * 100) }
        let note = reading.state == .live ? reading.caption : reading.state.title
        let ink = reading.state == .stale ? theme.warning : color
        OverviewTile(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                OverviewCardHeader(title: module.title, symbol: module.symbol, color: color, opensDetail: action != nil)
                HStack(spacing: 6) {
                    PerformanceReading(value: value.map { String($0.dropLast()) }, suffix: "%", size: 28, state: reading.state)
                    if style == .ring {
                        Spacer(minLength: 0)
                        OverviewRing(fraction: fraction, color: ink)
                    }
                }
                .frame(minHeight: 32)
                if style == .bar {
                    PerformanceBar(fraction: fraction, color: ink, height: 5)
                }
                Text(note)
                    .font(PanelTypography.caption)
                    .monospacedDigit()
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
            }
        }
        .help(reading.state == .live ? reading.caption : reading.state.describe(value))
        .accessibilityLabel(module.title)
        .accessibilityValue(reading.state.describe(value) + (reading.state == .live ? "，\(reading.caption)" : ""))
        .accessibilityHint(action == nil ? "" : "打开\(module.title)详情")
    }
}

private struct OverviewRing: View {
    let fraction: Double?
    let color: Color

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let fraction {
                Circle().strokeBorder(theme.track, lineWidth: 3.5)
                if fraction > 0 {
                    Circle()
                        .inset(by: 1.75)
                        .trim(from: 0, to: min(fraction, 1))
                        .stroke(theme.gaugeInk(color), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            } else {
                Circle().strokeBorder(theme.textSecondary, style: StrokeStyle(lineWidth: 2, dash: [2, 3]))
            }
        }
        .frame(width: 32, height: 32)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: fraction)
        .accessibilityHidden(true)
    }
}

private struct OverviewTransferTile: View {
    let metric: TransferOverview.Metric
    let snapshot: MetricSnapshot<TransferReadings.Rates>
    let action: (() -> Void)?

    @Environment(\.theme) private var theme

    var body: some View {
        let title = metric == .network ? "网络" : "磁盘读写"
        let down = snapshot.value.map { Formatters.rate($0.incoming, expanded: true) }
        let up = snapshot.value.map { Formatters.rate($0.outgoing, expanded: true) }
        OverviewTile(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                OverviewCardHeader(
                    title: title, symbol: metric.module.symbol, color: metric.module.panelColor(in: theme),
                    opensDetail: action != nil, status: snapshot.state == .live ? nil : snapshot.state.title,
                )
                rate(metric.incomingLabel, value: snapshot.value?.incoming, symbol: "arrow.down", color: metric.module.panelColor(in: theme))
                rate(metric.outgoingLabel, value: snapshot.value?.outgoing, symbol: "arrow.up", color: theme.orange)
            }
        }
        .accessibilityLabel(metric == .network ? "网络速率" : "磁盘读写速率")
        .accessibilityValue(snapshot.state.describe(down.flatMap { down in up.map { "\(metric.incomingLabel) \(down)，\(metric.outgoingLabel) \($0)" } }))
        .accessibilityHint(action == nil ? "" : "打开\(metric.module.title)详情")
    }

    private func rate(_ title: String, value: Double?, symbol: String, color: Color) -> some View {
        let amount = value.map(Formatters.rateAmount)
        return HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(theme.markInk(color))
                .frame(width: 9)
            Text(title)
                .font(PanelTypography.caption)
                .foregroundStyle(theme.textSecondary)
                .fixedSize()
            Spacer(minLength: 2)
            PerformanceReading(value: amount?.number, suffix: amount?.unit ?? "", size: 16, state: snapshot.state)
        }
    }
}

private struct OverviewCardHeader: View {
    let title: String
    let symbol: String
    let color: Color
    let opensDetail: Bool
    var status: String?

    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 5) {
            PanelSymbolBadge(symbol: symbol, color: color, size: 22)
            Text(title)
                .font(PanelTypography.label)
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 0)
            if let status {
                Text(status)
                    .font(.caption2)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            OverviewChevron(visible: opensDetail)
        }
    }
}

private struct OverviewChevron: View {
    let visible: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        Image(systemName: "chevron.forward")
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(theme.textSecondary)
            // Keep the same spacing in the preview, without implying navigation.
            .opacity(visible ? 1 : 0)
            .accessibilityHidden(true)
    }
}
