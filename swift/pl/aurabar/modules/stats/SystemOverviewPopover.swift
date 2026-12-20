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
                .environment(\.panelWidth, OverviewMetrics.width)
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
            sleepPrevention: battery.sleepPrevention,
            audio: audio,
            select: select,
        )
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
        SystemOverviewSummary(readings: Self.sample, sleepPrevention: power, audio: audio)
            .onAppear { audio.setActive(true) }
            .onDisappear {
                audio.setActive(false, finishPendingSelection: false)
                power.stopForTermination()
            }
    }

    static let sample: SystemOverviewReadings = {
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

enum OverviewMetrics {
    static let width: CGFloat = 400
    static let controlHeight: CGFloat = 28
}

struct SystemOverviewSummary: View {
    let readings: SystemOverviewReadings
    let sleepPrevention: BatterySleepPrevention
    let audio: AudioOutputStore
    var select: ((MenuBarModule) -> Void)?

    @Environment(\.theme) private var theme
    private static let gridGap: CGFloat = 10
    private static let columns = Array(repeating: GridItem(.flexible(), spacing: gridGap, alignment: .top), count: 2)

    var body: some View {
        PopoverPanel(overflow: .native) {
            PanelHeader(title: MenuBarModule.overview.title, subtitle: "实时读数与设备控制", symbol: MenuBarModule.overview.symbol)
        } content: {
            quickControls
            systemStatus
        } footer: {
            PanelFooter {
                let destination = PerformanceDestination.activityMonitor
                PanelFooterLink(title: destination.title, action: destination.open)
            }
        }
        .environment(\.panelWidth, OverviewMetrics.width)
    }

    private var quickControls: some View {
        OverviewSection(title: "快捷控制") {
            VStack(spacing: 0) {
                OverviewAudioRow(store: audio).padding(.vertical, 4)
                PanelRule()
                KeepAwakeRow(prevention: sleepPrevention, compact: true).padding(.vertical, 4)
            }
            .padding(.horizontal, PanelMetrics.cardInset)
            .padding(.vertical, 2)
            .panelCardSurface()
        }
    }

    private var systemStatus: some View {
        OverviewSection(title: "系统状态") {
            LazyVGrid(columns: Self.columns, spacing: Self.gridGap) {
                resource(.cpu, reading: readings.cpu)
                resource(.gpu, reading: readings.gpu)
                memoryTile
                resource(.disk, reading: readings.disk)
                OverviewTransferTile(metric: .network, snapshot: readings.network, action: action(for: .network))
                OverviewTransferTile(metric: .disk, snapshot: readings.diskIO, action: action(for: .disk))
            }
            if let charge = readings.battery {
                batteryRow(charge)
            }
        }
    }

    private func action(for module: MenuBarModule) -> (() -> Void)? {
        select.map { select in { select(module) } }
    }

    private func resource(_ module: MenuBarModule, reading: SystemOverviewReadings.Resource, color: Color? = nil) -> some View {
        OverviewResourceTile(module: module, reading: reading, color: color ?? module.panelColor(in: theme), action: action(for: module))
    }

    private var memoryTile: some View {
        let memory = readings.memory
        let (caption, color) = switch readings.memoryPressure {
        case .level(.warning): ("内存压力偏高", theme.warning)
        case .level(.critical): ("内存压力严重", theme.rest)
        default: (memory.caption, MenuBarModule.memory.panelColor(in: theme))
        }
        let reading = SystemOverviewReadings.Resource(fraction: memory.fraction, caption: caption, state: memory.state)
        return resource(.memory, reading: reading, color: color)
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
        return OverviewTile(action: action) {
            HStack(spacing: 8) {
                PanelSymbolBadge(
                    symbol: charge.liveValue?.isCharging == true ? "battery.100.bolt" : MenuBarModule.battery.symbol,
                    color: color,
                )
                Text("电池").font(PanelTypography.label)
                Spacer(minLength: 6)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(isLow || charge.state == .stale ? theme.textInk(isLow ? theme.rest : theme.warning) : theme.textSecondary)
                Text(value ?? "—")
                    .font(PanelTypography.number(16))
                    .foregroundStyle(charge.state == .live ? theme.textPrimary : theme.textSecondary)
                OverviewChevron(visible: action != nil)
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
        VStack(alignment: .leading, spacing: 8) {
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
            .padding(.horizontal, PanelMetrics.cardInset)
            .padding(.vertical, 8)
        if let action {
            Button(action: action) { label }.buttonStyle(.panelCard)
        } else {
            label.panelCardSurface().accessibilityElement(children: .ignore)
        }
    }
}

private struct OverviewResourceTile: View {
    let module: MenuBarModule
    let reading: SystemOverviewReadings.Resource
    let color: Color
    let action: (() -> Void)?

    @Environment(\.theme) private var theme

    var body: some View {
        let fraction = reading.fraction.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
        let value = fraction.map { Formatters.percent($0 * 100) }
        let note = reading.state == .live ? reading.caption : reading.state.title
        let ink = reading.state == .stale ? theme.warning : color
        OverviewTile(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    OverviewMetricLabel(title: module.title, module: module, color: color)
                    Spacer(minLength: 2)
                    PerformanceReading(value: value.map { String($0.dropLast()) }, suffix: "%", size: 24, state: reading.state)
                        .fixedSize(horizontal: true, vertical: false)
                    OverviewChevron(visible: action != nil)
                }
                PerformanceBar(fraction: fraction, color: ink, height: 5)
                Text(note)
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(reading.state == .stale ? theme.textInk(ink) : theme.textSecondary)
                    .lineLimit(1)
            }
        }
        .help(reading.state == .live ? reading.caption : reading.state.describe(value))
        .accessibilityLabel(module.title)
        .accessibilityValue(reading.state.describe(value) + (reading.state == .live ? "，\(reading.caption)" : ""))
        .accessibilityHint(action == nil ? "" : "打开\(module.title)详情")
    }
}

private struct OverviewTransferTile: View {
    let metric: TransferOverview.Metric
    let snapshot: MetricSnapshot<TransferReadings.Rates>
    let action: (() -> Void)?

    @Environment(\.theme) private var theme

    var body: some View {
        let title = metric == .network ? "网络" : "磁盘读写"
        let color = metric.module.panelColor(in: theme)
        let amounts = snapshot.value.map { (
            incoming: Formatters.rateAmount($0.incoming),
            outgoing: Formatters.rateAmount($0.outgoing),
        ) }
        let summary = snapshot.state.describe(amounts.map { values in
            "\(metric.incomingLabel) \(values.incoming.number) \(values.incoming.unit)，\(metric.outgoingLabel) \(values.outgoing.number) \(values.outgoing.unit)"
        })
        OverviewTile(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    OverviewMetricLabel(title: title, module: metric.module, color: color)
                    Spacer(minLength: 0)
                    if snapshot.state != .live {
                        Text(snapshot.state.title)
                            .font(PanelTypography.caption)
                            .foregroundStyle(snapshot.state == .stale ? theme.textInk(theme.warning) : theme.textSecondary)
                            .lineLimit(1)
                    }
                    OverviewChevron(visible: action != nil)
                }
                // Keep both cards the same height, even when a rate gains digits or changes units.
                VStack(spacing: 2) {
                    rate(amounts?.incoming, incoming: true, color: color)
                    rate(amounts?.outgoing, incoming: false, color: theme.orange)
                }
            }
        }
        .help(summary)
        .accessibilityLabel(metric == .network ? "网络速率" : "磁盘读写速率")
        .accessibilityValue(summary)
        .accessibilityHint(action == nil ? "" : "打开\(metric.module.title)详情")
    }

    private func rate(_ amount: (number: String, unit: String)?, incoming: Bool, color: Color) -> some View {
        HStack(spacing: 4) {
            if metric == .network {
                Image(systemName: incoming ? "arrow.down" : "arrow.up")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.markInk(color))
            } else {
                Text(incoming ? "读" : "写")
                    .font(PanelTypography.badge)
                    .foregroundStyle(theme.textInk(color))
            }
            Spacer(minLength: 6)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(amount?.number ?? "—")
                    .font(PanelTypography.number(15))
                    .foregroundStyle(snapshot.state == .live ? theme.textPrimary : theme.textSecondary)
                if let amount {
                    Text(amount.unit)
                        .font(PanelTypography.caption)
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .lineLimit(1)
    }
}

private struct OverviewMetricLabel: View {
    let title: String
    let module: MenuBarModule
    let color: Color

    var body: some View {
        HStack(spacing: 7) {
            PanelSymbolBadge(symbol: module.symbol, color: color)
            Text(title)
                .font(PanelTypography.label)
                .lineLimit(1)
        }
    }
}

struct OverviewMenuLabel: View {
    let title: String
    var highlighted = false

    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(PanelTypography.label.monospacedDigit())
                .foregroundStyle(highlighted ? theme.textInk(theme.warning, on: theme.insetSurface) : theme.textPrimary)
                .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(theme.textSecondary)
                .fixedSize()
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 8)
        .frame(minHeight: OverviewMetrics.controlHeight)
        .background(theme.insetSurface, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }
}

private struct OverviewChevron: View {
    let visible: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        Image(systemName: "chevron.forward")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(theme.textSecondary)
            // Keep the same spacing in the preview, without implying navigation.
            .opacity(visible ? 1 : 0)
            .accessibilityHidden(true)
    }
}
