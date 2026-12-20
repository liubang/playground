import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let registry = AppRegistry.shared
    private let route = OverviewRoute()
    private let shortcut = OverviewShortcutController.shared
    private lazy var stats = SystemStatsStore()
    private lazy var gpu = GPUStore()
    private lazy var disk = DiskStore()
    private lazy var battery = BatteryStore()
    private lazy var audio = AudioOutputStore()
    private lazy var clock = MenuBarClock()
    private lazy var eventStore = EventStore()
    private lazy var weather = WeatherStore()

    private var controllers: [MenuBarModule: StatusItemController] = [:]
    private var values: [MenuBarModule: MenuBarValue] = [:]
    private var layout: ResolvedMenuBarLayout?
    private var openItem: MenuBarModule?
    private var isSleeping = false
    private var closeDemandTask: Task<Void, Never>?
    private var renderGroupTask: Task<Void, Never>?
    private var subscriptions: Set<AnyCancellable> = []
    private var sleepObservers: [NSObjectProtocol] = []

    deinit {
        for observer in sleepObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    func applicationDidFinishLaunching(_: Notification) {
        _ = AppNapDisabler.shared
        let holidaySync = HolidaySync()
        AppRegistry.clock = clock
        AppRegistry.weather = weather
        AppRegistry.battery = battery
        AppRegistry.holidaySync = holidaySync

        add(.calendar, content: CalendarPopover(clock: clock, eventStore: eventStore, holidaySync: holidaySync))
        add(.weather, content: WeatherPopover(store: weather))
        add(.cpu, content: CPUPopover(store: stats))
        add(.gpu, content: GPUPopover(store: gpu))
        add(.memory, content: MemoryPopover(store: stats))
        add(.network, content: NetworkPopover(store: stats))
        add(.disk, content: DiskPopover(store: disk))
        add(.battery, content: BatteryPopover(store: battery))
        add(.overview, content: SystemOverviewPopover(route: route, stats: stats, gpu: gpu, disk: disk, battery: battery, audio: audio))
        controllers[.overview]?.onPopoverWillShow = { [route] in route.showSummary() }
        route.onChange = { [weak self] in
            guard let self, openItem == .overview else { return }
            updateMonitoringDemand()
        }

        bindReadings()
        battery.$presence.map { $0 == .present }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.registry.hasBattery = $0 }
            .store(in: &subscriptions)
        registry.$layout.combineLatest(registry.$hasBattery)
            .map { $0.resolve(hasBattery: $1) }
            .removeDuplicates()
            .sink { [weak self] in self?.applyLayout($0) }
            .store(in: &subscriptions)
        observeSystemSleep()
        shortcut.start { [weak self] in self?.controllers[.overview]?.toggleFromShortcut() }
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        audio.setActive(false, finishPendingSelection: false)
        return .terminateNow
    }

    func applicationWillTerminate(_: Notification) {
        audio.setActive(false, finishPendingSelection: false)
        shortcut.stop()
        battery.sleepPrevention.stopForTermination()
        stats.stopNetworkMonitorForTermination()
    }

    private func add(_ module: MenuBarModule, content: some View) {
        let item = StatusItemController(autosaveName: module.autosaveName, content: content)
        item.onPopoverVisibilityChange = { [weak self] in self?.popoverChanged($0, module: module) }
        item.makeContextMenu = { [weak self] in self?.makeContextMenu() ?? NSMenu() }
        controllers[module] = item
    }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        add("显示系统概览", #selector(showOverviewFromMenu))
        add("AuraBar 设置…", #selector(showSettingsFromMenu))
        add("活动监视器", #selector(openActivityMonitorFromMenu))
        menu.addItem(.separator())
        let prevention = battery.sleepPrevention
        prevention.expireIfNeeded()
        switch prevention.mode {
        case .timed: add("结束定时防休眠", #selector(stopTimedKeepAwake))
        case .continuous: menu.addItem(withTitle: "持续防休眠已开启", action: nil, keyEquivalent: "")
        case .off: add("防休眠 30 分钟", #selector(startTimedKeepAwake))
        }
        menu.addItem(.separator())
        add("退出 AuraBar", #selector(quitFromMenu))
        return menu
    }

    @objc private func showOverviewFromMenu() {
        // Let AppKit finish dismissing the menu before activating the popover.
        DispatchQueue.main.async { [weak self] in self?.controllers[.overview]?.showOverview() }
    }

    @objc private func showSettingsFromMenu() {
        SettingsWindowController.shared.show()
    }

    @objc private func openActivityMonitorFromMenu() {
        PerformanceDestination.activityMonitor.open()
    }

    @objc private func startTimedKeepAwake() {
        battery.sleepPrevention.startTimed(.halfHour, keepDisplayAwake: false)
    }

    @objc private func stopTimedKeepAwake() {
        if case .timed = battery.sleepPrevention.mode {
            battery.sleepPrevention.setEnabled(false)
        }
    }

    @objc private func quitFromMenu() {
        quitApp()
    }

    private func popoverChanged(_ open: Bool, module: MenuBarModule) {
        if open {
            closeDemandTask?.cancel()
            closeDemandTask = nil
            openItem = module
            updateDemand()
        } else if openItem == module {
            openItem = nil
            updateAudioDemand()
            updateUtilityDemand()
            guard module == .overview || module.canGroup else { return }
            // A different status item can first close this popover on mouse-down
            // and then open on mouse-up. Give that handoff a bounded grace period.
            closeDemandTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                closeDemandTask = nil
                updateMonitoringDemand()
            }
        }
    }

    private func applyLayout(_ next: ResolvedMenuBarLayout) {
        layout = next
        // The overview can be open on a shortcut anchor without a status item.
        if let openItem, openItem != .overview, !next.entries.contains(openItem) {
            self.openItem = nil
        }
        updateDemand()
        // Insert new entries before removing old ones. There is always a
        // way back to settings even when a preset replaces all visible monitors.
        renderOverview()
        for module in next.entries {
            render(module)
            controllers[module]?.setItemVisible(true)
        }
        for module in MenuBarModule.allCases where !next.entries.contains(module) {
            controllers[module]?.setItemVisible(false)
        }
    }

    private func updateDemand() {
        updateMonitoringDemand()
        updateUtilityDemand()
    }

    private func updateMonitoringDemand() {
        guard let layout else { return }
        updateAudioDemand()
        let detail = openItem == .overview ? route.detail : openItem
        stats.setDemand(
            menuBar: Set(MenuBarModule.monitors.filter(layout.samplesInMenuBar).compactMap(\.systemMetric)),
            overviewOpen: openItem == .overview && detail == nil,
            detail: detail?.systemMetric,
        )
        // Change the incoming consumer first so handing off a reading
        // between a detail page and its menu item doesn't pause the sampler.
        updateMonitor(.gpu, item: gpu.statusItemVisibilityChanged, panel: gpu.panelDemandChanged)
        updateMonitor(.disk, item: disk.statusItemVisibilityChanged, panel: disk.panelDemandChanged)
        updateMonitor(.battery, item: battery.statusItemVisibilityChanged, panel: battery.panelDemandChanged)
    }

    private func updateAudioDemand() {
        audio.setActive(!isSleeping && openItem == .overview && route.detail == nil, finishPendingSelection: !isSleeping)
    }

    private func updateUtilityDemand() {
        guard let layout else { return }
        let calendarOpen = openItem == .calendar
        clock.setActive(calendarOpen || (layout.style == .readings && layout.entries.contains(.calendar)))
        eventStore.popoverVisibilityChanged(calendarOpen)
        // The condition glyph remains a forecast even in icon-only mode.
        weather.statusItemVisibilityChanged(layout.entries.contains(.weather))
        weather.popoverVisibilityChanged(openItem == .weather)
    }

    private func updateMonitor(_ module: MenuBarModule, item: (Bool) -> Void, panel: (PanelDemand) -> Void) {
        guard let layout else { return }
        let visible = layout.samplesInMenuBar(module)
        let demand = layout.panelDemand(for: module, openItem: openItem, overviewDetail: route.detail)
        if visible {
            item(true)
            panel(demand)
        } else {
            panel(demand)
            item(false)
        }
    }

    private func bindReadings() {
        bind(.calendar, to: clock.$labelText.map(MenuBarValue.clock))
        bind(.weather, to: weather.$snapshot.combineLatest(weather.$isLoading, weather.$lastError).map { snapshot, loading, error in
            guard let snapshot else {
                return .weather(symbol: "cloud", temperature: nil, summary: loading ? "正在更新" : error ?? "待更新")
            }
            let summary = "\(snapshot.location.name) · \(snapshot.current.condition.label) \(snapshot.displayTemperature)"
            return .weather(
                symbol: snapshot.current.condition.symbolName,
                temperature: snapshot.displayTemperature,
                summary: error == nil ? summary : "上次天气 · \(summary)",
            )
        })
        bind(.cpu, to: stats.$cpu.map { cpu in
            .load(cpu.snapshot.liveValue.map { Int(($0 * 100).rounded()) }, cpu.snapshot.state)
        })
        bind(.gpu, to: gpu.$readings.map { readings in
            .load(readings.busiest.map { Int(($0.utilization * 100).rounded()) }, readings.state, device: readings.busiest?.name)
        })
        bind(.memory, to: stats.$memory.map { memory in
            .memory(memory.liveValue.map { .init(used: $0.used, total: $0.total) }, memory.state)
        })
        bind(.network, to: stats.$networkTransfer.map { .transfer($0.rates, $0.snapshot.state) })
        bind(.disk, to: disk.$transfer.map { .transfer($0.rates, $0.snapshot.state) })
        bind(.battery, to: battery.$charge.map { .charge($0.liveValue?.percentage, $0.state, charging: $0.liveValue?.isCharging == true) })
    }

    private func bind(_ module: MenuBarModule, to publisher: some Publisher<MenuBarValue, Never>) {
        publisher.removeDuplicates().sink { [weak self] value in
            guard let self else { return }
            values[module] = value
            guard let layout, module == .weather || layout.style == .readings else { return }
            if layout.entries.contains(module) {
                render(module)
            }
            if layout.grouped.contains(module) {
                scheduleGroupRender()
            }
        }
        .store(in: &subscriptions)
    }

    private func render(_ module: MenuBarModule) {
        guard let layout, module != .overview else { return }
        controllers[module]?.setReading(StatsGlyphs.reading(for: module, value: values[module], style: layout.style))
    }

    private func scheduleGroupRender() {
        // CPU, memory and network publish in the same sampling pass.
        guard renderGroupTask == nil else { return }
        renderGroupTask = Task { [weak self] in
            guard let self else { return }
            renderGroupTask = nil
            renderOverview()
        }
    }

    private func renderOverview() {
        guard let layout, layout.entries.contains(.overview) else { return }
        controllers[.overview]?.setReading(StatsGlyphs.composite(layout: layout, values: values))
    }

    private func observeSystemSleep() {
        let center = NSWorkspace.shared.notificationCenter
        // Display-only sleep does not invalidate hardware sampling intervals.
        // Revoke queued audio writes when willSleep is delivered, before any cleanup.
        let willSleep = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isSleeping = true
                self.updateAudioDemand()
                self.stats.systemWillSleep()
                self.disk.systemWillSleep()
                self.gpu.systemWillSleep()
                self.battery.systemWillSleep()
            }
        }
        let didWake = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isSleeping = false
                self.shortcut.systemDidWake()
                self.updateAudioDemand()
                self.stats.systemDidWake()
                self.disk.systemDidWake()
                self.gpu.systemDidWake()
                self.battery.systemDidWake()
            }
        }
        sleepObservers = [willSleep, didWake]
    }
}
