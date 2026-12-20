import AppKit
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

/// The standalone settings window, styled after macOS System Settings:
/// an icon sidebar on the left, themed section cards with icon-badge
/// rows on the right. Replaces the cramped per-popover gear menus.
struct SettingsView: View {
    /// Content sizes used by SettingsWindowController, excluding the title bar.
    static let preferredSize = NSSize(width: 864, height: 620)
    static let minimumSize = NSSize(width: 600, height: 420)

    enum Tab: String, CaseIterable {
        case general
        case menuBar
        case calendar
        case weather
        case about

        var label: String {
            switch self {
            case .general: "通用"
            case .menuBar: "菜单栏"
            case .calendar: "日历"
            case .weather: "天气"
            case .about: "关于"
            }
        }

        var icon: String {
            switch self {
            case .general: "gearshape"
            case .menuBar: "menubar.rectangle"
            case .calendar: "calendar"
            case .weather: "cloud.sun"
            case .about: "info.circle"
            }
        }
    }

    @State private var selected: Tab = .general
    @State private var hoveredTab: Tab?

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(theme.rule).frame(width: 1).accessibilityHidden(true)
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.background)
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Tab.allCases, id: \.self) { tab in
                Button {
                    selected = tab
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: tab.icon)
                            .font(.callout)
                            .frame(width: 20)
                        Text(tab.label)
                            .font(.callout)
                    }
                    .foregroundStyle(selected == tab ? theme.textInk(theme.accent, on: theme.background) : theme.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(selected == tab ? theme.background : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .overlay {
                        if selected == tab || hoveredTab == tab {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(selected == tab ? theme.markInk(theme.accent, on: theme.background).opacity(0.55) : theme.textPrimary.opacity(0.30), lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    hoveredTab = hovering ? tab : nil
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hoveredTab)
                .accessibilityAddTraits(selected == tab ? .isSelected : [])
            }
            Spacer()
            Text("AuraBar · v\(appVersion())")
                .font(.caption2)
                .foregroundStyle(theme.textSecondary)
                .padding(.horizontal, 10)
        }
        .padding(10)
        .frame(width: 150)
        .background(theme.cardBackground)
    }

    // MARK: - Content

    private var content: some View {
        // The tab title stays pinned above the scroll area, like the
        // toolbar title in System Settings — scrolling content must
        // not take the page's identity with it.
        VStack(alignment: .leading, spacing: 0) {
            Text(selected.label)
                .font(PanelTypography.title)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 18)
                .padding(.top, 16)
                .padding(.bottom, 10)
            switch selected {
            case .general: GeneralTab()
            case .menuBar: MenuBarTab()
            case .calendar: SettingsScroll { CalendarTab() }
            case .weather:
                if let store = AppRegistry.weather {
                    SettingsScroll { WeatherTab(store: store) }
                }
            case .about: SettingsScroll { AboutTab() }
            }
        }
        .background(theme.background)
    }
}

/// The marketing version string for display ("0.2.0").
private func appVersion() -> String {
    Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
}

// MARK: - Shared components

private struct SettingsScroll<Content: View>: View {
    var horizontalInset: CGFloat = 18
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, horizontalInset)
                .padding(.bottom, 18)
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// A card grouping related rows, with a small caption above it.
private struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(theme.textSecondary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .padding(.horizontal, PanelMetrics.cardInset)
            .padding(.vertical, 4)
            .panelCardSurface()
        }
    }
}

/// One settings row: icon badge + label on the left, control on the right.
private struct SettingsRow<Control: View>: View {
    let icon: String
    let color: Color
    let label: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 10) {
            PanelSymbolBadge(symbol: icon, color: color, size: 22)
            Text(label)
                .font(PanelTypography.label)
            Spacer()
            control
        }
        .padding(.vertical, 7)
    }
}

/// Accent-color picker: theme default (empty string), curated presets,
/// then a free ColorPicker well. Persisted as #RRGGBB in UserDefaults;
/// ThemePreference.theme(for:) applies it to every popover.
private struct AccentSwatches: View {
    @AppStorage(AccentColor.key) private var accentHex = ""
    @AppStorage(ThemeKind.key) private var kind = ThemeKind.defaultKind
    @AppStorage(ThemePreference.key) private var preference = ThemePreference.defaultPreference
    @Environment(\.systemColorScheme) private var systemColorScheme
    @Environment(\.theme) private var theme

    private static let presets = [
        "#7FBBB3", "#0A84FF", "#7D7AFF", "#BF5AF2",
        "#FF6482", "#FF9F0A", "#FFD60A", "#A7C080",
    ]

    /// The palette's default ink, without the user's accent override.
    private var defaultAccent: Color {
        preference.theme(for: systemColorScheme, kind: kind, accentOverride: nil).accent
    }

    private var isCustom: Bool {
        !accentHex.isEmpty && !Self.presets.contains {
            $0.caseInsensitiveCompare(accentHex) == .orderedSame
        }
    }

    private var customColor: Binding<Color> {
        Binding(
            get: { Color(hexString: accentHex) ?? .gray },
            set: {
                if let hex = Color.hexString(of: $0) {
                    accentHex = hex
                }
            },
        )
    }

    var body: some View {
        HStack(spacing: 7) {
            swatchButton("主题默认强调色", color: defaultAccent, selected: accentHex.isEmpty) {
                accentHex = ""
            }
            ForEach(Self.presets, id: \.self) { hex in
                swatchButton(
                    "强调色 \(hex)",
                    color: Color(hexString: hex) ?? .gray,
                    selected: accentHex.caseInsensitiveCompare(hex) == .orderedSame,
                ) {
                    accentHex = hex
                }
            }
            // A conic-gradient dot reads as "custom color" at a glance;
            // the actual ColorPicker well sits on top, nearly invisible
            // but still hit-testable (opacity must stay > 0).
            ZStack {
                Circle()
                    .fill(
                        AngularGradient(
                            colors: isCustom
                                ? [customColor.wrappedValue, customColor.wrappedValue]
                                : [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .red],
                            center: .center,
                        ),
                    )
                    .frame(width: 16, height: 16)
                    .overlay {
                        if isCustom {
                            selectionRing
                        }
                    }
                ColorPicker("自定义强调色", selection: customColor, supportsOpacity: false)
                    .labelsHidden()
                    .frame(width: 16, height: 16)
                    .clipped()
                    .opacity(0.011)
            }
            .help("自定义…")
        }
    }

    private func swatchButton(
        _ title: String,
        color: Color,
        selected: Bool,
        action: @escaping () -> Void,
    ) -> some View {
        Button(action: action) {
            Circle()
                .fill(color)
                .frame(width: 16, height: 16)
                .overlay {
                    if selected {
                        selectionRing
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(title)
    }

    private var selectionRing: some View {
        Circle()
            .stroke(theme.textPrimary, lineWidth: 1.5)
            .padding(-3)
    }
}

/// Show each theme in the appearance it will actually use when selected.
private struct ThemeSwatches: View {
    @AppStorage(ThemeKind.key) private var kind = ThemeKind.defaultKind
    @AppStorage(ThemePreference.key) private var preference = ThemePreference.defaultPreference
    @Environment(\.theme) private var theme
    @Environment(\.systemColorScheme) private var systemColorScheme

    private func palette(for candidate: ThemeKind) -> Theme {
        preference.theme(for: systemColorScheme, kind: candidate, accentOverride: nil)
    }

    var body: some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 2),
            spacing: 8,
        ) {
            ForEach(ThemeKind.allCases, id: \.rawValue) { candidate in
                card(candidate)
            }
        }
        .padding(.vertical, 8)
    }

    private func card(_ candidate: ThemeKind) -> some View {
        let palette = palette(for: candidate)
        return Button {
            kind = candidate
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    let signature = [palette.accent, palette.aqua, palette.orange]
                    ForEach(Array(signature.enumerated()), id: \.offset) { _, color in
                        Circle().fill(color).frame(width: 10, height: 10)
                    }
                    Spacer()
                    Text("Aa")
                        .font(PanelTypography.chartLabel.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    LinearGradient(colors: [palette.panelHighlight, palette.background], startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 6),
                )
                Text(candidate.label)
                    .font(.caption)
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
            }
            .padding(6)
            .background(theme.cardBackground, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                if candidate == kind {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(theme.markInk(theme.accent, on: theme.cardBackground), lineWidth: 2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(candidate.label)
        .accessibilityAddTraits(candidate == kind ? .isSelected : [])
    }
}

/// Shared layout metrics for the settings rows.
private enum SettingsMetrics {
    /// Symbol badge width (22) + SettingsRow spacing (10): the indent
    /// aligning dividers and sub-content with the row's label.
    static let rowIndent: CGFloat = 32
}

/// Divider between rows inside a section card.
private struct RowDivider: View {
    var body: some View {
        PanelRule().padding(.leading, SettingsMetrics.rowIndent)
    }
}

// MARK: - 通用

private struct GeneralTab: View {
    @AppStorage(ThemePreference.key) private var themePreference = ThemePreference.defaultPreference
    @AppStorage(PanelSurface.key) private var surface = PanelSurface.material.rawValue

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var launchError: String?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 16) {
                SettingsScroll(horizontalInset: 0) { controls }
                    .frame(minWidth: 236, idealWidth: 240)
                PanelAppearancePreview(scrollable: true)
            }
            .padding(.horizontal, 18)
            SettingsScroll {
                appearance
                SettingsSection(title: "主题配色") { ThemeSwatches() }
                ViewThatFits(in: .horizontal) {
                    PanelAppearancePreview(scrollable: false)
                        .frame(maxWidth: .infinity)
                    ScrollView(.horizontal) {
                        PanelAppearancePreview(scrollable: false)
                    }
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                }
                system
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            appearance
            SettingsSection(title: "主题配色") { ThemeSwatches() }
            system
        }
    }

    private var appearance: some View {
        SettingsSection(title: "外观") {
            appearanceControl("深浅模式", symbol: "paintpalette", color: theme.accent) {
                ThemedSegmented(
                    options: ThemePreference.allCases,
                    label: { $0.label },
                    selection: $themePreference,
                )
                .accessibilityLabel("深浅模式")
            }
            PanelRule()
            appearanceControl("弹窗背景", symbol: "square.stack", color: theme.aqua) {
                ThemedSegmented(
                    options: PanelSurface.allCases,
                    label: { $0.title },
                    selection: Binding(
                        get: { PanelSurface(rawValue: surface) ?? .material },
                        set: { surface = $0.rawValue },
                    ),
                )
                .accessibilityLabel("弹窗背景")
                if reduceTransparency {
                    Text("系统已开启「减少透明度」，弹窗将以不透明方式显示。")
                        .font(PanelTypography.caption)
                        .foregroundStyle(theme.textSecondary)
                }
            }
            PanelRule()
            appearanceControl("强调色", symbol: "paintbrush.fill", color: theme.orange) { AccentSwatches() }
        }
    }

    private var system: some View {
        SettingsSection(title: "系统") {
            SettingsRow(icon: "power", color: theme.ok, label: "开机自启") {
                Toggle("开机自启", isOn: LaunchAtLogin.binding { launchError = $0 })
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
            if let launchError {
                Text(launchError)
                    .font(PanelTypography.caption)
                    .foregroundStyle(theme.textInk(theme.rest, on: theme.cardBackground))
                    .padding(.bottom, 6)
            }
            PanelRule()
            ShortcutSettingsRow(shortcut: .shared)
                .padding(.vertical, 7)
            if let battery = AppRegistry.battery {
                PanelRule()
                KeepAwakeRow(prevention: battery.sleepPrevention)
                    .padding(.vertical, 7)
            }
        }
    }

    private func appearanceControl(
        _ title: String, symbol: String, color: Color, @ViewBuilder control: () -> some View,
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                PanelSymbolBadge(symbol: symbol, color: color, size: 22)
                Text(title).font(PanelTypography.label)
            }
            control()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
    }
}

private struct ShortcutSettingsRow: View {
    @ObservedObject var shortcut: OverviewShortcutController
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                PanelSymbolBadge(symbol: "keyboard", color: theme.accent, size: 26)
                Text("概览快捷键").font(PanelTypography.label)
                Spacer(minLength: 0)
                Button(shortcut.isRecording ? "取消" : (shortcut.shortcut?.label ?? "录制…")) {
                    if shortcut.isRecording {
                        shortcut.cancelRecording()
                    } else {
                        shortcut.beginRecording()
                    }
                }
                .controlSize(.small)
                .accessibilityLabel(shortcut.isRecording ? "取消录制" : "录制概览快捷键")
                .accessibilityValue(shortcut.shortcut?.label ?? "未设置")
                if shortcut.shortcut != nil, !shortcut.isRecording {
                    Button(action: shortcut.clear) {
                        Image(systemName: "xmark.circle")
                    }
                    .buttonStyle(.hoverablePlain)
                    .help("移除快捷键")
                    .accessibilityLabel("移除快捷键")
                }
            }
            Text(shortcut.error ?? (shortcut.isRecording ? "按下组合键；Esc 取消，删除键清空。" : "在任意应用中打开或关闭系统概览。"))
                .font(PanelTypography.caption)
                .foregroundStyle(shortcut.error == nil ? theme.textSecondary : theme.textInk(theme.warning, on: theme.cardBackground))
                .fixedSize(horizontal: false, vertical: true)
        }
        .onDisappear { shortcut.cancelRecording() }
    }
}

private struct PanelAppearancePreview: View {
    let scrollable: Bool
    @Environment(\.theme) private var theme
    @State private var previewKeepAwake = false

    var body: some View {
        let frame = RoundedRectangle(cornerRadius: 15)
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                PanelSectionTitle("弹窗实时预览")
                Spacer(minLength: 4)
                Text("原尺寸 · 示例")
                    .font(PanelTypography.caption)
                    .foregroundStyle(theme.textSecondary)
            }
            .padding(.horizontal, 4)
            Group {
                if scrollable {
                    ScrollView { panel(in: frame) }
                        .scrollContentBackground(.hidden)
                        .scrollBounceBehavior(.basedOnSize)
                } else {
                    panel(in: frame)
                }
            }
            .background {
                // A known backdrop makes the material/solid difference visible
                // without depending on the user's desktop wallpaper.
                LinearGradient(
                    colors: [theme.aqua, theme.background, theme.accent],
                    startPoint: .topLeading, endPoint: .bottomTrailing,
                )
                .opacity(0.55)
                .background(theme.insetSurface)
            }
            .clipShape(frame)
        }
        .frame(width: PanelMetrics.width + 18)
        .padding(.bottom, scrollable ? 18 : 0)
    }

    private func panel(in frame: RoundedRectangle) -> some View {
        SystemOverviewSummary(readings: Self.sample, embedded: true) {
            KeepAwakeControl(isOn: $previewKeepAwake, isPreview: true)
        } audioOutput: {
            EmptyView()
        }
        .clipShape(frame)
        .overlay { frame.strokeBorder(theme.cardBorder, lineWidth: 1).allowsHitTesting(false) }
        .padding(9)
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

// MARK: - 菜单栏

private struct MenuBarTab: View {
    @ObservedObject private var registry = AppRegistry.shared
    @Environment(\.theme) private var theme

    private var layout: MenuBarLayout {
        registry.layout
    }

    private var resolved: ResolvedMenuBarLayout {
        layout.resolve(hasBattery: registry.hasBattery)
    }

    var body: some View {
        VStack(spacing: 12) {
            MenuBarPreview(layout: resolved)
                .padding(.horizontal, 18)
            SettingsScroll { controls }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                PanelSectionTitle("监控布局预设")
                HStack(spacing: 8) {
                    ForEach(MenuBarPreset.allCases, id: \.self, content: presetButton)
                }
                note("预设只调整系统监控，不改变日历和天气入口。")
            }

            let grouped = resolved.grouped
            if grouped.count > 1 {
                GroupedMonitorOrder(modules: grouped, move: moveGroupedMonitor)
            }

            SettingsSection(title: "显示样式") {
                SettingsRow(icon: "textformat.123", color: theme.accent, label: "菜单栏样式") {
                    ThemedSegmented(
                        options: MenuBarStyle.allCases,
                        label: { $0.title },
                        selection: Binding(
                            get: { layout.style },
                            set: { style in registry.updateLayout { $0.style = style } },
                        ),
                    )
                    .frame(width: 220)
                    .accessibilityLabel("菜单栏样式")
                }
            }

            SettingsSection(title: "系统监控") {
                SettingsRow(icon: MenuBarModule.overview.symbol, color: theme.accent, label: MenuBarModule.overview.title) {
                    ThemedSegmented(
                        options: [MenuBarPlacement.standalone, .hidden],
                        label: { $0 == .standalone ? "始终显示" : "自动" },
                        selection: placement(.overview),
                        compact: true,
                    )
                    .accessibilityLabel("系统概览显示方式")
                }
                ForEach(resolved.availableMonitors) { module in
                    RowDivider()
                    SettingsRow(icon: module.symbol, color: theme.accent, label: module.title) {
                        ThemedSegmented(
                            options: MenuBarPlacement.allCases,
                            label: { $0.title },
                            selection: placement(module),
                            compact: true,
                        )
                        .accessibilityLabel("\(module.title)摆放方式")
                    }
                }
                note("「自动」会在有并入项时显示概览。隐藏的指标仍可通过系统概览查看。")
                    .padding(.leading, SettingsMetrics.rowIndent)
                    .padding(.vertical, 7)
            }

            SettingsSection(title: "日历与天气") {
                ForEach(MenuBarModule.utilities) { module in
                    if module != MenuBarModule.utilities.first {
                        RowDivider()
                    }
                    SettingsRow(icon: module.symbol, color: theme.aqua, label: module.title) {
                        Toggle("显示\(module.title)", isOn: Binding(
                            get: { layout.placement(for: module) == .standalone },
                            set: { placement(module).wrappedValue = $0 ? .standalone : .hidden },
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                    }
                }
            }
            note("按住 ⌘ 在系统菜单栏拖动，可调整各独立项目的位置。")
                .padding(.horizontal, 4)
        }
    }

    private func moveGroupedMonitor(_ source: MenuBarModule, to target: MenuBarModule) -> Bool {
        let previous = layout
        registry.updateLayout { $0.moveGroupedMonitor(source, to: target, hasBattery: registry.hasBattery) }
        return layout != previous
    }

    private func placement(_ module: MenuBarModule) -> Binding<MenuBarPlacement> {
        Binding(
            get: { layout.placement(for: module) },
            set: { placement in registry.updateLayout { $0.placements[module] = placement } },
        )
    }

    private func presetButton(_ preset: MenuBarPreset) -> some View {
        let (symbol, detail) = switch preset {
        case .compact: ("rectangle.split.3x1", "CPU、内存、网络合在一起")
        case .standalone: ("square.grid.2x2", "各项监控独立显示")
        case .overviewOnly: (MenuBarModule.overview.symbol, "只保留概览入口")
        }
        let selected = layout.matches(preset, hasBattery: registry.hasBattery)
        return Button {
            registry.updateLayout { $0.apply(preset) }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: symbol)
                        .foregroundStyle(theme.markInk(theme.accent, on: theme.cardBackground))
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(theme.markInk(theme.accent, on: theme.cardBackground))
                    }
                }
                .font(.callout)
                .accessibilityHidden(true)
                Text(preset.title)
                    .font(.callout.weight(.semibold))
                note(detail)
                    .lineLimit(2, reservesSpace: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: PanelMetrics.cardRadius)
                        .strokeBorder(theme.markInk(theme.accent, on: theme.cardBackground), lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
        }
        .buttonStyle(.panelCard)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(preset.title)
        .accessibilityHint(detail)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(theme.textSecondary)
    }
}

private struct GroupedMonitorDrag: Codable, Transferable {
    let module: MenuBarModule

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "cc.liubang.aurabar.grouped-monitor", conformingTo: .data))
            .visibility(.ownProcess)
    }
}

private struct GroupedMonitorOrder: View {
    let modules: [MenuBarModule]
    let move: (MenuBarModule, MenuBarModule) -> Bool

    @State private var dropTarget: MenuBarModule?
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        SettingsSection(title: "组合内顺序") {
            HStack(spacing: 6) {
                ForEach(Array(modules.enumerated()), id: \.element) { index, module in
                    chip(module, at: index)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: modules)
            .padding(.vertical, 5)

            Text("拖动指标调整菜单栏从左到右的顺序；聚焦后也可用方向键。")
                .font(.caption)
                .foregroundStyle(theme.textSecondary)
                .padding(.bottom, 5)
        }
    }

    private func chip(_ module: MenuBarModule, at index: Int) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        let targeted = dropTarget == module
        return HStack(spacing: 5) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(theme.textSecondary)
            Text(module.title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .frame(minWidth: 48, minHeight: 28)
        .background(theme.insetSurface, in: shape)
        .overlay {
            shape.strokeBorder(
                targeted ? theme.markInk(theme.accent, on: theme.insetSurface) : theme.rule,
                lineWidth: targeted ? 1.5 : 1,
            )
            .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .contentShape(.dragPreview, shape)
        .draggable(GroupedMonitorDrag(module: module))
        .dropDestination(for: GroupedMonitorDrag.self) { items, _ in
            dropTarget = nil
            guard items.count == 1, let source = items.first?.module else { return false }
            return move(source, module)
        } isTargeted: { active in
            if active {
                dropTarget = module
            } else if dropTarget == module {
                dropTarget = nil
            }
        }
        .focusable()
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            move(module, by: press.key == .leftArrow ? -1 : 1) ? .handled : .ignored
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(module.title)
        .accessibilityValue("第 \(index + 1) 项，共 \(modules.count) 项")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .decrement: _ = move(module, by: -1)
            case .increment: _ = move(module, by: 1)
            @unknown default: break
            }
        }
        .help("拖动 \(module.title) 调整组合顺序")
    }

    private func move(_ module: MenuBarModule, by offset: Int) -> Bool {
        guard let index = modules.firstIndex(of: module), modules.indices.contains(index + offset) else { return false }
        return move(module, modules[index + offset])
    }
}

private struct MenuBarPreview: View {
    let layout: ResolvedMenuBarLayout

    @AppStorage(MenuBarClock.formatKey) private var clockFormat = ClockFormat.full.rawValue
    @AppStorage(MenuBarClock.secondTimeZoneKey) private var secondTimeZone = SecondTimeZone.off.rawValue
    @Environment(\.theme) private var theme

    var body: some View {
        PanelCard {
            HStack {
                PanelSectionTitle("菜单栏预览")
                Spacer(minLength: 4)
                Text("原尺寸图标 · 示例数据")
                    .font(PanelTypography.caption)
                    .foregroundStyle(theme.textSecondary)
            }
            let strip = previewStrip
            ViewThatFits(in: .horizontal) {
                strip
                ScrollView(.horizontal) { strip }
                    .defaultScrollAnchor(.trailing)
                    .scrollBounceBehavior(.basedOnSize)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 4)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(theme.rule, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            Text(previewNote)
                .font(.caption)
                .foregroundStyle(layout.usesFallback ? theme.textInk(theme.accent, on: theme.cardBackground) : theme.textSecondary)
        }
    }

    private var previewStrip: some View {
        let values = sampleValues
        return HStack(spacing: 0) {
            // Items are inserted from the right. The system can remember
            // a different order when the user moves them in the menu bar.
            ForEach(layout.entries.reversed()) { module in
                let reading = module == .overview
                    ? StatsGlyphs.composite(layout: layout, values: values)
                    : StatsGlyphs.reading(for: module, value: values[module], style: layout.style)
                Image(nsImage: reading.image)
                    .renderingMode(.template)
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .frame(width: reading.image.size.width, height: reading.image.size.height)
                    .padding(.horizontal, 6)
                    .help(reading.description)
                    .accessibilityLabel(reading.description)
            }
        }
        .frame(height: NSStatusBar.system.thickness)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var previewNote: String {
        if layout.usesFallback {
            return "所有项目已隐藏，系统概览保留为设置入口。"
        }
        if !layout.grouped.isEmpty {
            return "点击组合中的任意位置打开系统概览；再点概览卡片查看详情。"
        }
        return "用固定样本预览图标与读数，不启动监控采样。"
    }

    private var sampleValues: [MenuBarModule: MenuBarValue] {
        let gibibyte: UInt64 = 1024 * 1024 * 1024
        let clock = ClockLabelFormatter(format: ClockFormat(rawValue: clockFormat) ?? .full)
        let clockLabel = clock.text(at: Self.sampleDate, secondTimeZone: SecondTimeZone(rawValue: secondTimeZone) ?? .off)
        return [
            .calendar: .clock(clockLabel),
            .weather: .weather(symbol: "cloud.sun", temperature: "23°", summary: "北京 · 多云 23°"),
            .cpu: .load(28, .live),
            .gpu: .load(12, .live),
            .memory: .memory(.init(used: 10 * gibibyte + gibibyte / 2, total: 16 * gibibyte), .live),
            .network: .transfer(.init(incoming: 1_572_864, outgoing: 131_072), .live),
            .disk: .transfer(.init(incoming: 5_242_880, outgoing: 524_288), .live),
            .battery: .charge(82, .live, charging: false),
        ]
    }

    private static let sampleDate = CalendarModel.calendar.date(from: DateComponents(
        year: 2026, month: 8, day: 23, hour: 14, minute: 32, second: 5,
    )) ?? Date(timeIntervalSince1970: 0)
}

// MARK: - 日历

private struct CalendarTab: View {
    @AppStorage("AuraBar.calendar.weekStart") private var weekStartRaw = WeekStart.monday.rawValue
    @AppStorage("AuraBar.calendar.showLunar") private var showLunar = true

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsSection(title: "菜单栏时钟") {
                SettingsRow(icon: "clock", color: theme.accent, label: "时钟格式") {
                    Picker("时钟格式", selection: clockFormat) {
                        ForEach(ClockFormat.allCases, id: \.rawValue) { format in
                            Text(format.label).tag(format.rawValue)
                        }
                    }
                    .labelsHidden()
                    .tint(theme.markInk(theme.accent, on: theme.cardBackground))
                }
                RowDivider()
                SettingsRow(icon: "globe", color: theme.aqua, label: "第二时区") {
                    Picker("第二时区", selection: secondTimeZone) {
                        ForEach(SecondTimeZone.allCases, id: \.rawValue) { zone in
                            Text(zone.label).tag(zone.rawValue)
                        }
                    }
                    .labelsHidden()
                    .tint(theme.markInk(theme.accent, on: theme.cardBackground))
                }
            }
            SettingsSection(title: "日历") {
                SettingsRow(icon: "calendar", color: theme.orange, label: "每周第一天") {
                    Picker("每周第一天", selection: $weekStartRaw) {
                        ForEach(WeekStart.allCases, id: \.rawValue) { start in
                            Text(start.label).tag(start.rawValue)
                        }
                    }
                    .labelsHidden()
                    .tint(theme.markInk(theme.accent, on: theme.cardBackground))
                }
                RowDivider()
                SettingsRow(icon: "moon.stars", color: theme.accent, label: "显示农历与节气") {
                    Toggle("显示农历与节气", isOn: $showLunar)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(theme.markInk(theme.accent, on: theme.cardBackground))
                }
            }
            if let holidaySync = AppRegistry.holidaySync {
                SettingsSection(title: "节假日数据") {
                    HolidaySyncSettings(sync: holidaySync)
                }
            }
        }
    }

    private var clockFormat: Binding<String> {
        Binding(
            get: { AppRegistry.clock?.format.rawValue ?? ClockFormat.full.rawValue },
            set: { AppRegistry.clock?.format = ClockFormat(rawValue: $0) ?? .full },
        )
    }

    private var secondTimeZone: Binding<String> {
        Binding(
            get: { AppRegistry.clock?.secondTimeZone.rawValue ?? "" },
            set: { AppRegistry.clock?.secondTimeZone = SecondTimeZone(rawValue: $0) ?? .off },
        )
    }
}

// MARK: - 节假日同步

private struct HolidaySyncSettings: View {
    @ObservedObject var sync: HolidaySync
    @Environment(\.theme) private var theme
    /// Local state flips synchronously inside the button action, before
    /// the network task gets its first main-actor turn. This guarantees
    /// visible feedback even when a request completes very quickly.
    @State private var manualSyncInFlight = false
    @State private var showManualResult = false

    private var isSyncing: Bool {
        if manualSyncInFlight {
            return true
        }
        if case .syncing = sync.status {
            return true
        }
        return false
    }

    private var statusText: String {
        if isSyncing {
            return "正在同步今年及明年…"
        }
        return switch sync.status {
        case .idle: sync.remoteYears.isEmpty ? "尚未同步" : "已加载缓存"
        case .syncing: "正在同步今年及明年…"
        case .success: showManualResult ? "本次同步成功" : "同步成功"
        case .partialSuccess: showManualResult ? "本次部分同步成功" : "部分同步成功"
        case .failure: showManualResult ? "本次同步失败" : "同步失败"
        }
    }

    private var statusColor: Color {
        if isSyncing {
            return theme.accent
        }
        return switch sync.status {
        case .idle: theme.textSecondary
        case .syncing: theme.accent
        case .success: theme.ok
        case .partialSuccess: theme.warning
        case .failure: theme.rest
        }
    }

    private var errorMessage: String? {
        switch sync.status {
        case let .partialSuccess(message), let .failure(message): message
        default: nil
        }
    }

    private var errorColor: Color {
        if case .failure = sync.status {
            return theme.rest
        }
        return theme.warning
    }

    private var yearsText: String {
        sync.remoteYears.isEmpty
            ? "仅内置数据"
            : sync.remoteYears.map(String.init).joined(separator: "、")
    }

    var body: some View {
        SettingsRow(icon: "arrow.triangle.2.circlepath", color: theme.accent, label: "远程数据") {
            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    if isSyncing {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 10, height: 10)
                    } else {
                        Circle().fill(theme.markInk(statusColor, on: theme.cardBackground)).frame(width: 6, height: 6)
                    }
                    Text(statusText)
                }
                .font(.caption)
                .foregroundStyle(theme.textInk(statusColor, on: theme.cardBackground))
                Button(isSyncing ? "同步中…" : "立即同步", action: startManualSync)
                    .font(.callout)
                    .buttonStyle(.hoverablePlain)
                    .foregroundStyle(theme.textInk(theme.accent, on: theme.cardBackground))
                    .opacity(isSyncing ? 0.55 : 1)
                    .disabled(isSyncing)
            }
        }
        if isSyncing {
            Text("正在请求今年和明年的节假日数据，请稍候。")
                .font(.caption)
                .foregroundStyle(theme.textSecondary)
                .padding(.leading, SettingsMetrics.rowIndent)
                .padding(.bottom, 7)
        } else if let errorMessage {
            Text(errorMessage)
                .font(.caption)
                .foregroundStyle(theme.textInk(errorColor, on: theme.cardBackground))
                .textSelection(.enabled)
                .padding(.leading, SettingsMetrics.rowIndent)
                .padding(.bottom, 7)
        } else if showManualResult, sync.status == .success {
            Label("本次操作已完成，节假日数据已更新。", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(theme.textInk(theme.ok, on: theme.cardBackground))
                .padding(.leading, SettingsMetrics.rowIndent)
                .padding(.bottom, 7)
        }
        RowDivider()
        SettingsRow(icon: "link", color: theme.aqua, label: "数据源") {
            Link("NateScarlet/holiday-cn", destination: HolidaySync.sourceURL)
                .font(.callout)
                .foregroundStyle(theme.textInk(theme.accent, on: theme.cardBackground))
        }
        RowDivider()
        SettingsRow(icon: "calendar", color: theme.orange, label: "远程数据年份") {
            Text(yearsText)
                .font(.callout)
                .foregroundStyle(theme.textSecondary)
        }
        RowDivider()
        SettingsRow(icon: "clock", color: theme.ok, label: "最近同步") {
            Text(sync.lastSyncAt?.formatted(date: .abbreviated, time: .standard) ?? "尚未同步")
                .font(.callout)
                .foregroundStyle(theme.textSecondary)
        }
        Text("启动时自动同步今年及明年的数据；同步失败时继续使用缓存和内置数据。")
            .font(.caption)
            .foregroundStyle(theme.textSecondary)
            .padding(.leading, SettingsMetrics.rowIndent)
            .padding(.vertical, 7)
    }

    private func startManualSync() {
        guard !isSyncing else { return }
        manualSyncInFlight = true
        showManualResult = false
        Task {
            await sync.refreshNow()
            manualSyncInFlight = false
            showManualResult = true
        }
    }
}

// MARK: - 天气

private struct WeatherTab: View {
    @ObservedObject var store: WeatherStore
    @Environment(\.theme) private var theme
    @State private var cityDraft = ""
    @State private var keyDraft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsSection(title: "数据源") {
                SettingsRow(icon: "cloud.sun", color: theme.warning, label: "数据源") {
                    ThemedSegmented(
                        options: WeatherProviderKind.allCases,
                        label: { $0.label },
                        selection: Binding(
                            get: { store.providerKind },
                            set: { store.providerKind = $0 },
                        ),
                    )
                    .frame(width: 280)
                }
                if store.providerKind == .apple {
                    Text("需 Apple Developer 账号为 App ID 开启 WeatherKit capability 并用开发者证书签名后生效。")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .padding(.leading, SettingsMetrics.rowIndent)
                        .padding(.vertical, 7)
                }
                if store.providerKind == .qweather {
                    RowDivider()
                    SettingsRow(icon: "key", color: theme.orange, label: "和风 Key") {
                        // Return and the button both commit — an
                        // explicit affordance, since a draft is
                        // otherwise lost silently on window close.
                        HStack(spacing: 6) {
                            SettingsField(prompt: "API Key", text: $keyDraft) {
                                store.qweatherKey = keyDraft
                            }
                            .frame(width: 150)
                            Button("保存") {
                                store.qweatherKey = keyDraft
                            }
                            .font(.callout)
                            .buttonStyle(.hoverablePlain)
                            .foregroundStyle(theme.textInk(theme.accent, on: theme.cardBackground))
                            .disabled(keyDraft == store.qweatherKey)
                        }
                    }
                }
            }
            SettingsSection(title: "位置") {
                SettingsRow(icon: "location", color: theme.accent, label: "自动定位") {
                    Toggle("自动定位", isOn: Binding(
                        get: { store.autoLocation },
                        set: { store.setAutoLocation($0) },
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(theme.markInk(theme.accent, on: theme.cardBackground))
                }
                if store.autoLocation {
                    RowDivider()
                    HStack(spacing: 6) {
                        Image(systemName: "location")
                        Text(store.location.map { "当前：\($0.name)" } ?? "待定位")
                        if let source = store.locationService.source {
                            Text(source == .coreLocation ? "· 系统定位" : "· IP 粗定位")
                                .foregroundStyle(
                                    source == .coreLocation ? theme.textSecondary : theme.textInk(theme.warning, on: theme.cardBackground),
                                )
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                    .padding(.leading, SettingsMetrics.rowIndent)
                    .padding(.vertical, 7)
                } else {
                    RowDivider()
                    SettingsRow(icon: "plus.circle", color: theme.ok, label: "添加城市") {
                        HStack(spacing: 6) {
                            SettingsField(prompt: "如 北京 / 上海", text: $cityDraft) {
                                addCity(store)
                            }
                            .frame(width: 120)
                            Button("添加") {
                                addCity(store)
                            }
                            .font(.callout)
                            .buttonStyle(.hoverablePlain)
                            .foregroundStyle(theme.textInk(theme.accent, on: theme.cardBackground))
                            .disabled(cityDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                    if !store.savedLocations.isEmpty {
                        RowDivider()
                        savedLocationList(store)
                            .padding(.leading, SettingsMetrics.rowIndent)
                            .padding(.vertical, 7)
                    }
                }
            }
        }
        .onAppear {
            keyDraft = store.qweatherKey
        }
    }

    private func addCity(_ store: WeatherStore) {
        Task {
            await store.setCity(cityDraft)
            cityDraft = ""
        }
    }

    private func savedLocationList(_ store: WeatherStore) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(store.savedLocations) { loc in
                HStack(spacing: 6) {
                    Button {
                        store.selectLocation(loc)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(theme.markInk(theme.accent, on: theme.cardBackground))
                                .opacity(loc == store.location && !store.autoLocation ? 1 : 0)
                            Text(loc.name)
                                .foregroundStyle(theme.textPrimary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.hoverablePlain)
                    Spacer()
                    Button {
                        store.removeLocation(loc)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8))
                            .foregroundStyle(theme.textSecondary)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .font(.caption)
            }
        }
    }
}

// MARK: - 关于

private struct AboutTab: View {
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
            Text("AuraBar")
                .font(.system(.title2, design: .rounded).weight(.semibold))
            Text("版本 \(appVersion())")
                .font(.callout)
                .foregroundStyle(theme.textSecondary)
            Text("轻量精致的 macOS 菜单栏工具 · 日历 / 天气 / 系统监控")
                .font(.caption)
                .foregroundStyle(theme.textSecondary)
            Spacer()
            Divider().overlay(theme.cardBorder)
            HStack {
                Spacer()
                Button("退出 AuraBar", role: .destructive, action: quitApp)
            }
        }
        .frame(maxWidth: .infinity)
    }
}
