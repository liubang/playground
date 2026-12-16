import AppKit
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
    private weak var statsStore: SystemStatsStore?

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
        onPopoverVisibilityChange: ((Bool) -> Void)? = nil,
    ) -> StatusItemController {
        let item = StatusItemController(
            autosaveName: autosaveName,
            visibilityKey: visibilityKey,
            content: content,
        )
        item.observeStatusItemVisibility { [weak store] visible in
            store?.statusItemVisibilityChanged(visible)
        }
        item.onPopoverVisibilityChange = onPopoverVisibilityChange ?? { [weak store] open in
            store?.popoverVisibilityChanged(open)
        }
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
            guard let button else { return }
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
            guard let button else { return }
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

        // Stats: one shared sampler feeding three status items — CPU
        // (donut gauge + CPU/percent label), memory (level gauge +
        // MEM/used label), network (up/down rate lines with arrows).
        // The label text is drawn into the item's image, Stats-widget style.
        let stats = SystemStatsStore()
        statsStore = stats

        let cpuItem = makeModule(
            autosaveName: ModuleVisibility.cpuAutosave,
            visibilityKey: ModuleVisibility.cpuKey,
            store: stats,
            content: CPUPopover(store: stats),
        )
        cpuItem.bindLabel(to: stats.$cpu.map(\.usage)) { button, usage in
            guard let button else { return }
            let value = usage.map { "\(Int(($0 * 100).rounded()))%" } ?? "--"
            button.image = StatsGlyphs.makeCPU(fraction: usage ?? 0, value: value)
            button.imagePosition = .imageOnly
            button.title = ""
            button.toolTip = "CPU：\(value)"
        }
        cpuController = cpuItem

        let memoryItem = makeModule(
            autosaveName: ModuleVisibility.memoryAutosave,
            visibilityKey: ModuleVisibility.memoryKey,
            store: stats,
            content: MemoryPopover(store: stats),
        )
        memoryItem.bindLabel(to: stats.$memory) { button, memory in
            guard let button else { return }
            button.image = StatsGlyphs.makeMemory(
                fraction: memory?.fraction ?? 0,
                value: memory.map { Formatters.bytes($0.used) } ?? "--",
            )
            button.imagePosition = .imageOnly
            button.title = ""
            button.toolTip = "内存：\(memory.map { Formatters.usagePair($0.used, $0.total) } ?? "--")"
        }
        memoryController = memoryItem

        let networkItem = makeModule(
            autosaveName: ModuleVisibility.networkAutosave,
            visibilityKey: ModuleVisibility.networkKey,
            store: stats,
            content: NetworkPopover(store: stats),
            onPopoverVisibilityChange: { [weak stats] in stats?.networkPopoverVisibilityChanged($0) },
        )
        networkItem.bindLabel(to: stats.$networkTransfer.map(\.rates)) { button, rates in
            guard let button else { return }
            button.image = StatsGlyphs.makeNetwork(rates: rates)
            button.imagePosition = .imageOnly
            button.title = ""
            button.toolTip = rates.map {
                "网卡下行 \(Formatters.rate($0.incoming, expanded: true)) · 上行 \(Formatters.rate($0.outgoing, expanded: true))"
            } ?? "暂无网络速率"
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
        gpuItem.bindLabel(to: gpu.$readings.map(\.busiest)) { button, device in
            guard let button else { return }
            let value = device.map { "\(Int(($0.utilization * 100).rounded()))%" }
            button.image = StatsGlyphs.makeGPU(fraction: device?.utilization ?? 0, value: value ?? "—")
            button.imagePosition = .imageOnly
            button.title = ""
            if let device, let value {
                button.toolTip = "GPU：\(value) · \(device.name)（负载最高设备）"
            } else {
                button.toolTip = "暂无 GPU 读数"
            }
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
            guard let button else { return }
            button.image = StatsGlyphs.makeDisk(rates: rates)
            button.imagePosition = .imageOnly
            button.title = ""
            button.toolTip = rates.map {
                "读取 \(Formatters.rate($0.incoming, expanded: true)) · 写入 \(Formatters.rate($0.outgoing, expanded: true))"
            } ?? "暂无磁盘读写速率"
        }
        diskController = diskItem

        // Battery: level glyph + percentage, event-driven via IOKit
        // power-source notifications (30s timer as fallback). The module
        // is skipped entirely on machines without an internal battery
        // (Mac mini, Mac Studio) instead of showing a meaningless "--".
        let battery = BatteryStore()
        AppRegistry.hasBattery = battery.info != nil
        if battery.info != nil {
            let batteryItem = makeModule(
                autosaveName: ModuleVisibility.batteryAutosave,
                visibilityKey: ModuleVisibility.batteryKey,
                store: battery,
                content: BatteryPopover(store: battery),
            )
            batteryItem.bindLabel(to: battery.$info) { button, info in
                guard let button else { return }
                button.image = StatsGlyphs.makeBattery(
                    fraction: Double(info?.percentage ?? 0) / 100,
                    charging: info?.isCharging ?? false,
                    value: info.map { "\($0.percentage)%" } ?? "--",
                )
                button.imagePosition = .imageOnly
                button.title = ""
                button.toolTip = info.map { "电池：\($0.percentage)%" }
            }
            batteryController = batteryItem
        }
    }
}
