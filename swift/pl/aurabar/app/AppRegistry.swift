import Combine
import Foundation

/// The same identities drive placement, the preview, rendering, and routing.
enum MenuBarModule: String, CaseIterable, Identifiable, Codable {
    case calendar, weather, overview, cpu, gpu, memory, network, disk, battery

    static let utilities: [Self] = [.calendar, .weather]
    static let monitors: [Self] = [.cpu, .gpu, .memory, .network, .disk, .battery]

    var id: Self {
        self
    }

    var autosaveName: String {
        "AuraBar.\(rawValue)"
    }

    var canGroup: Bool {
        Self.monitors.contains(self)
    }

    var title: String {
        switch self {
        case .calendar: "日历"
        case .weather: "天气"
        case .overview: "系统概览"
        case .cpu: "CPU"
        case .gpu: "GPU"
        case .memory: "内存"
        case .network: "网络"
        case .disk: "磁盘"
        case .battery: "电池"
        }
    }

    var symbol: String {
        switch self {
        case .calendar: "calendar"
        case .weather: "cloud.sun"
        case .overview: "waveform.path"
        case .cpu: "cpu"
        case .gpu: "display"
        case .memory: "memorychip"
        case .network: "arrow.up.arrow.down"
        case .disk: "internaldrive"
        case .battery: "battery.100"
        }
    }

    var systemMetric: SystemStatsStore.Metric? {
        switch self {
        case .cpu: .cpu
        case .memory: .memory
        case .network: .network
        default: nil
        }
    }
}

enum MenuBarPlacement: String, CaseIterable, Codable {
    case standalone, grouped, hidden

    var title: String {
        switch self {
        case .standalone: "独立"
        case .grouped: "并入概览"
        case .hidden: "隐藏"
        }
    }
}

enum MenuBarStyle: String, CaseIterable, Codable {
    case readings, icons

    var title: String {
        self == .readings ? "图标与读数" : "仅图标"
    }
}

enum MenuBarPreset: String, CaseIterable {
    case compact, standalone, overviewOnly

    var title: String {
        switch self {
        case .compact: "紧凑组合"
        case .standalone: "独立监控"
        case .overviewOnly: "只看概览"
        }
    }

    func placement(for module: MenuBarModule) -> MenuBarPlacement {
        if module == .overview {
            return self == .standalone ? .hidden : .standalone
        }
        switch self {
        case .compact: return [.cpu, .memory, .network].contains(module) ? .grouped : .hidden
        case .standalone: return .standalone
        case .overviewOnly: return .hidden
        }
    }
}

struct MenuBarLayout: Codable, Equatable {
    static let key = "AuraBar.menuBar.layout"

    var placements: [MenuBarModule: MenuBarPlacement] = [:]
    var style: MenuBarStyle = .readings
    /// Optional for older layouts. Unknown IDs do not invalidate saved placements or style.
    private var groupedOrder: [String]?

    private var orderedMonitors: [MenuBarModule] {
        let saved = (groupedOrder ?? []).compactMap(MenuBarModule.init(rawValue:))
        var seen: Set<MenuBarModule> = []
        return (saved + MenuBarModule.monitors).filter { $0.canGroup && seen.insert($0).inserted }
    }

    func placement(for module: MenuBarModule) -> MenuBarPlacement {
        let fallback: MenuBarPlacement = MenuBarModule.utilities.contains(module) ? .standalone : MenuBarPreset.compact.placement(for: module)
        let placement = placements[module] ?? fallback
        return placement == .grouped && !module.canGroup ? .standalone : placement
    }

    mutating func apply(_ preset: MenuBarPreset) {
        for module in [.overview] + MenuBarModule.monitors {
            placements[module] = preset.placement(for: module)
        }
    }

    func matches(_ preset: MenuBarPreset, hasBattery: Bool) -> Bool {
        ([.overview] + MenuBarModule.monitors).allSatisfy { module in
            (module == .battery && !hasBattery) || placement(for: module) == preset.placement(for: module)
        }
    }

    mutating func moveGroupedMonitor(_ source: MenuBarModule, to target: MenuBarModule, hasBattery: Bool) {
        guard source != target else { return }
        var order = orderedMonitors
        let slots = order.indices.filter { isGrouped(order[$0], hasBattery: hasBattery) }
        var visible = slots.map { order[$0] }
        guard let from = visible.firstIndex(of: source), let to = visible.firstIndex(of: target) else { return }
        visible.remove(at: from)
        visible.insert(source, at: to)
        // Only reorder the visible group: hidden or standalone monitors keep their slots.
        for (slot, module) in zip(slots, visible) {
            order[slot] = module
        }
        groupedOrder = order == MenuBarModule.monitors ? nil : order.map(\.rawValue)
    }

    private func isGrouped(_ module: MenuBarModule, hasBattery: Bool) -> Bool {
        (module != .battery || hasBattery) && placement(for: module) == .grouped
    }

    func resolve(hasBattery: Bool) -> ResolvedMenuBarLayout {
        let availableMonitors = orderedMonitors.filter { $0 != .battery || hasBattery }
        let grouped = availableMonitors.filter { placement(for: $0) == .grouped }
        let standalone = MenuBarModule.allCases.filter {
            ($0 != .battery || hasBattery) && placement(for: $0) == .standalone
        }
        let requested = Set(standalone).union(grouped.isEmpty ? [] : [.overview])
        return ResolvedMenuBarLayout(
            entries: requested.isEmpty ? [.overview] : MenuBarModule.allCases.filter { requested.contains($0) },
            availableMonitors: availableMonitors,
            grouped: grouped,
            style: style,
            usesFallback: requested.isEmpty,
            hasBattery: hasBattery,
        )
    }
}

struct ResolvedMenuBarLayout: Equatable {
    let entries: [MenuBarModule]
    /// Settings rows in saved order, including the fixed slots of non-grouped monitors.
    let availableMonitors: [MenuBarModule]
    let grouped: [MenuBarModule]
    let style: MenuBarStyle
    let usesFallback: Bool
    let hasBattery: Bool

    func samplesInMenuBar(_ module: MenuBarModule) -> Bool {
        style == .readings && (entries.contains(module) || grouped.contains(module))
    }

    func panelDemand(for module: MenuBarModule, openItem: MenuBarModule?, overviewDetail: MenuBarModule?) -> PanelDemand {
        guard module.canGroup, module != .battery || hasBattery else { return .none }
        if openItem == module || (openItem == .overview && overviewDetail == module) {
            return .detail
        }
        if openItem == .overview, overviewDetail == nil {
            return .summary
        }
        return .none
    }
}

/// Stores and settings shared between the delegate and the settings window.
@MainActor
final class AppRegistry: ObservableObject {
    static let shared = AppRegistry()
    static var clock: MenuBarClock?
    static var weather: WeatherStore?
    static var battery: BatteryStore?
    static var holidaySync: HolidaySync?

    /// A desktop (or discovery still in flight) never counts as a battery item.
    @Published var hasBattery = false
    @Published private(set) var layout: MenuBarLayout

    private init() {
        layout = UserDefaults.standard.data(forKey: MenuBarLayout.key)
            .flatMap { try? JSONDecoder().decode(MenuBarLayout.self, from: $0) } ?? MenuBarLayout()
    }

    func updateLayout(_ change: (inout MenuBarLayout) -> Void) {
        var next = layout
        change(&next)
        guard next != layout, let data = try? JSONEncoder().encode(next) else { return }
        UserDefaults.standard.set(data, forKey: MenuBarLayout.key)
        layout = next
    }
}

@MainActor
final class OverviewRoute: ObservableObject {
    @Published private(set) var detail: MenuBarModule?
    var onChange: (() -> Void)?

    func showSummary() {
        navigate(to: nil)
    }

    func showDetail(_ module: MenuBarModule) {
        guard module.canGroup else { return }
        navigate(to: module)
    }

    private func navigate(to next: MenuBarModule?) {
        guard detail != next else { return }
        detail = next
        onChange?()
    }
}
