import AppKit
import Combine
import SwiftUI

/// Wires up the modules at launch: stores, status item controllers and
/// label bindings. Adding a module = one store + one `makeModule` call
/// + one label binding here.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var calendarController: StatusItemController?
    private var weatherController: StatusItemController?
    private var cpuController: StatusItemController?
    private var memoryController: StatusItemController?
    private var networkController: StatusItemController?
    private var gpuController: StatusItemController?
    private var diskController: StatusItemController?
    private var batteryController: StatusItemController?
    private var batteryStore: BatteryStore?
    private var batteryDiscovery: AnyCancellable?
    private weak var statsStore: SystemStatsStore?
    private var sleepObservers: [NSObjectProtocol] = []

    deinit {
        for observer in sleepObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    func applicationWillTerminate(_: Notification) {
        statsStore?.stopNetworkMonitorForTermination()
    }

    /// One visibility-driven module = one controller + both visibility
    /// feeds wired to its store. The label binding stays at the call
    /// site — it differs per module.
    private func makeModule(
        autosaveName: String,
        visibilityKey: String,
        store: some VisibilityDriven,
        content: some View,
    ) -> StatusItemController {
        makeModule(
            autosaveName: autosaveName,
            visibilityKey: visibilityKey,
            content: content,
            onItem: { [weak store] in store?.statusItemVisibilityChanged($0) },
            onPopover: { [weak store] in store?.popoverVisibilityChanged($0) },
        )
    }

    private func makeStatsModule(
        _ metric: SystemStatsStore.Metric,
        autosaveName: String,
        visibilityKey: String,
        store: SystemStatsStore,
        content: some View,
    ) -> StatusItemController {
        makeModule(
            autosaveName: autosaveName,
            visibilityKey: visibilityKey,
            content: content,
            onItem: { [weak store] in store?.statusItemVisibilityChanged($0, for: metric) },
            onPopover: { [weak store] in store?.popoverVisibilityChanged($0, for: metric) },
        )
    }

    private func makeModule(
        autosaveName: String,
        visibilityKey: String,
        content: some View,
        onItem: @escaping (Bool) -> Void,
        onPopover: @escaping (Bool) -> Void,
    ) -> StatusItemController {
        let item = StatusItemController(autosaveName: autosaveName, visibilityKey: visibilityKey, content: content)
        item.observeStatusItemVisibility(onItem)
        item.onPopoverVisibilityChange = onPopover
        return item
    }

    func applicationDidFinishLaunching(_: Notification) {
        _ = AppNapDisabler.shared

        // Calendar: glyph + clock text, ticking on the minute boundary.
        // EventStore feeds system-calendar events into the popover;
        // HolidaySync keeps the statutory-holiday table fresh remotely.
        let clock = MenuBarClock()
        AppRegistry.clock = clock
        let eventStore = EventStore()
        let holidaySync = HolidaySync()
        AppRegistry.holidaySync = holidaySync
        let calendar = StatusItemController(
            autosaveName: calendarModuleAutosaveName,
            visibilityKey: ModuleVisibility.calendarKey,
            content: CalendarPopover(clock: clock, eventStore: eventStore, holidaySync: holidaySync),
        )
        calendar.bindLabel(to: clock.$labelText) { button, text in
            if button.image == nil {
                button.image = MenuBarGlyph.make()
                button.imagePosition = .imageLeading
                button.font = .monospacedDigitSystemFont(
                    ofSize: NSFont.systemFontSize,
                    weight: .regular,
                )
            }
            button.title = text
            button.toolTip = Date.now.formatted(date: .complete, time: .omitted)
        }
        calendar.observeStatusItemVisibility { [weak clock] visible in
            clock?.setActive(visible)
        }
        calendar.onPopoverVisibilityChange = { [weak eventStore] open in
            eventStore?.popoverVisibilityChanged(open)
        }
        calendarController = calendar

        // Weather: condition symbol + temperature.
        let weather = WeatherStore()
        AppRegistry.weather = weather
        let weatherItem = makeModule(
            autosaveName: ModuleVisibility.weatherAutosave,
            visibilityKey: ModuleVisibility.weatherKey,
            store: weather,
            content: WeatherPopover(store: weather),
        )
        weatherItem.bindLabel(to: weather.$snapshot) { button, snapshot in
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(
                ofSize: NSFont.systemFontSize,
                weight: .regular,
            )
            // Rendered into the shared 16pt box + edge margin the stats
            // glyphs use, so it matches their optical size and spacing.
            button.image = StatsGlyphs.makeSymbol(
                snapshot?.current.condition.symbolName ?? "cloud",
            )
            button.title = snapshot?.displayTemperature ?? "--°"
            button.toolTip = snapshot.map {
                "\($0.location.name) · \($0.current.condition.label) \($0.displayTemperature)"
            }
        }
        weatherController = weatherItem

        // Stats share a sampler, but keep independent menu-bar entries.
        // Composite each glyph and its reading into a single template image.
        let stats = SystemStatsStore()
        statsStore = stats

        let cpuItem = makeStatsModule(
            .cpu,
            autosaveName: ModuleVisibility.cpuAutosave,
            visibilityKey: ModuleVisibility.cpuKey,
            store: stats,
            content: CPUPopover(store: stats),
        )
        let cpuPercent = stats.$cpu.map { $0.snapshot.liveValue.map { Int(($0 * 100).rounded()) } }
        cpuItem.bindLabel(to: cpuPercent) { button, percent in
            Self.showReading(
                on: button, image: StatsGlyphs.makeCPU(percent: percent), title: "CPU",
                detail: percent.map { "\($0)%" } ?? "暂无实时读数",
            )
        }
        cpuController = cpuItem

        let memoryItem = makeStatsModule(
            .memory,
            autosaveName: ModuleVisibility.memoryAutosave,
            visibilityKey: ModuleVisibility.memoryKey,
            store: stats,
            content: MemoryPopover(store: stats),
        )
        memoryItem.bindLabel(to: stats.$memory.map(\.liveValue)) { button, memory in
            Self.showReading(
                on: button, image: StatsGlyphs.makeMemory(memory), title: "内存",
                detail: memory.map { Formatters.usagePair($0.used, $0.total) } ?? "暂无实时读数",
            )
        }
        memoryController = memoryItem

        let networkItem = makeStatsModule(
            .network,
            autosaveName: ModuleVisibility.networkAutosave,
            visibilityKey: ModuleVisibility.networkKey,
            store: stats,
            content: NetworkPopover(store: stats),
        )
        networkItem.bindLabel(to: stats.$networkTransfer.map(\.rates)) { button, rates in
            let detail = rates.map {
                "上行 \(Formatters.rate($0.outgoing, expanded: true)) · 下行 \(Formatters.rate($0.incoming, expanded: true))"
            }
            Self.showReading(
                on: button, image: StatsGlyphs.makeNetwork(rates: rates), title: "网络",
                detail: detail ?? "暂无实时速率",
            )
        }
        networkController = networkItem

        // GPU: show the busiest driver-reported device in the menu bar.
        let gpu = GPUStore()
        let gpuItem = makeModule(
            autosaveName: ModuleVisibility.gpuAutosave,
            visibilityKey: ModuleVisibility.gpuKey,
            store: gpu,
            content: GPUPopover(store: gpu),
        )
        let gpuLabel = gpu.$readings.map { readings in
            readings.busiest.map { GPULabel(percent: Int(($0.utilization * 100).rounded()), name: $0.name) }
        }
        gpuItem.bindLabel(to: gpuLabel) { button, label in
            Self.showReading(
                on: button, image: StatsGlyphs.makeGPU(percent: label?.percent), title: "GPU",
                detail: label.map { "\($0.percent)% · \($0.name)（负载最高设备）" } ?? "暂无实时读数",
            )
        }
        gpuController = gpuItem

        // Disk: drive icon + write/read rate lines, diffed from the
        // block-storage drivers' cumulative byte counters.
        let disk = DiskStore()
        let diskItem = makeModule(
            autosaveName: ModuleVisibility.diskAutosave,
            visibilityKey: ModuleVisibility.diskKey,
            store: disk,
            content: DiskPopover(store: disk),
        )
        diskItem.bindLabel(to: disk.$transfer.map(\.rates)) { button, rates in
            let detail = rates.map {
                "写入 \(Formatters.rate($0.outgoing, expanded: true)) · 读取 \(Formatters.rate($0.incoming, expanded: true))"
            }
            Self.showReading(
                on: button, image: StatsGlyphs.makeDisk(rates: rates), title: "磁盘",
                detail: detail ?? "暂无实时速率",
            )
        }
        diskController = diskItem
        observeSystemSleep(stats: stats, disk: disk)

        let battery = BatteryStore()
        batteryStore = battery
        batteryDiscovery = battery.$presence
            .filter { $0 == .present }
            .first()
            .receive(on: RunLoop.main)
            .sink { [weak self, weak battery] _ in
                guard let battery else { return }
                self?.installBatteryModule(battery)
            }
    }

    private func observeSystemSleep(stats: SystemStatsStore, disk: DiskStore) {
        let center = NSWorkspace.shared.notificationCenter
        // Display-only sleep leaves the machine's sampling intervals intact.
        let sleep = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak stats, weak disk] _ in
            MainActor.assumeIsolated {
                stats?.systemWillSleep()
                disk?.systemWillSleep()
            }
        }
        let wake = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak stats, weak disk] _ in
            MainActor.assumeIsolated {
                stats?.systemDidWake()
                disk?.systemDidWake()
            }
        }
        sleepObservers = [sleep, wake]
    }

    private func installBatteryModule(_ battery: BatteryStore) {
        let item = makeModule(
            autosaveName: ModuleVisibility.batteryAutosave,
            visibilityKey: ModuleVisibility.batteryKey,
            store: battery,
            content: BatteryPopover(store: battery),
        )
        let batteryLabel = battery.$charge.map { snapshot in
            snapshot.liveValue.map { BatteryLabel(percentage: $0.percentage, charging: $0.isCharging) }
        }
        item.bindLabel(to: batteryLabel) { button, label in
            let detail = label.map { "\($0.percentage)%" + ($0.charging ? " · 充电中" : "") }
            Self.showReading(
                on: button, image: StatsGlyphs.makeBattery(percent: label?.percentage, charging: label?.charging ?? false),
                title: "电池", detail: detail ?? "暂无实时读数",
            )
        }
        batteryController = item
        AppRegistry.shared.hasBattery = true
    }

    private static func showReading(on button: NSStatusBarButton, image: NSImage, title: String, detail: String) {
        let description = "\(title)：\(detail)"
        button.image = image
        button.imagePosition = .imageOnly
        button.title = ""
        button.toolTip = description
        // The reading lives in the image, so it is not accessible as button text.
        button.setAccessibilityLabel(description)
    }

    private struct GPULabel: Equatable {
        let percent: Int
        let name: String
    }

    private struct BatteryLabel: Equatable {
        let percentage: Int
        let charging: Bool
    }
}
