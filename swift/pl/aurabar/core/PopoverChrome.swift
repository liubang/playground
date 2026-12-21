import AppKit
import ServiceManagement
import SwiftUI

// MARK: - App Nap

/// Keeps App Nap away for the app's lifetime: as an LSUIElement app with
/// no visible windows, timers would otherwise be coalesced by minutes
/// whenever all popovers are closed. The "allowing idle system sleep"
/// variant is deliberate: plain `.userInitiated` also asserts against
/// idle system sleep, which would keep the machine awake for as long as
/// the app runs and make the battery module's 防休眠 toggle a no-op.
final class AppNapDisabler {
    static let shared = AppNapDisabler()

    private var activity: NSObjectProtocol?

    private init() {
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Menu bar updates",
        )
    }
}

// MARK: - Quit

/// terminate() is advisory in accessory apps; make sure we actually exit
/// even if something vetoes it.
func quitApp() {
    NSApplication.shared.terminate(nil)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        exit(0)
    }
}

// MARK: - Launch at login

enum LaunchAtLogin {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    /// Binding for a settings Toggle; errors surface through `onError`.
    static func binding(onError: @escaping (String?) -> Void) -> Binding<Bool> {
        Binding(
            get: { isEnabled },
            set: { enabled in
                do {
                    try setEnabled(enabled)
                    onError(nil)
                } catch {
                    onError("开机自启设置失败：\(error.localizedDescription)")
                }
            },
        )
    }
}

// MARK: - Themed settings field

/// Theme-aware text field with an explicit surface, border, caret and placeholder.
struct SettingsField: View {
    let prompt: String
    @Binding var text: String
    var onSubmit: () -> Void = {}

    @Environment(\.theme) private var theme

    var body: some View {
        TextField(text: $text, prompt: Text(prompt).foregroundStyle(theme.textSecondary)) {
            EmptyView()
        }
        .labelsHidden()
        .textFieldStyle(.plain)
        .font(.callout)
        .foregroundStyle(theme.textPrimary)
        .tint(theme.textPrimary)
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(theme.cardBackground, in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(theme.cardBorder, lineWidth: 1),
        )
        .onSubmit(onSubmit)
    }
}

// MARK: - Refresh button

/// Refresh control with a three-state feedback loop: spinning while
/// loading, a green checkmark flash on success, plain arrow otherwise.
struct RefreshButton: View {
    let isLoading: Bool
    let justRefreshed: Bool
    let action: () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            ZStack {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .transition(.opacity)
                } else if justRefreshed {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(theme.markInk(theme.ok))
                        .transition(.scale.combined(with: .opacity))
                } else {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(theme.textSecondary)
                        .transition(.opacity)
                }
            }
            .font(.callout)
            .frame(width: 18, height: 18)
            .scaleEffect(hover && !isLoading ? 1.15 : 1)
            .frame(width: 28, height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isLoading)
        .onHover { hover = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hover)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isLoading)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: justRefreshed)
        .accessibilityLabel("刷新")
        .help("刷新")
    }
}

// MARK: - Settings gear menu

/// The popover footer's shared gear menu: opens the settings window or
/// quits. Lives in core so every popover stays identical by
/// construction instead of by copy-paste.
struct SettingsGearMenu: View {
    @Environment(\.theme) private var theme
    @Environment(\.isPanelPreview) private var isPreview

    var body: some View {
        Menu {
            Button("设置…") {
                NotificationCenter.default.post(name: .statusItemPopoverCloseRequest, object: nil)
                SettingsWindowController.shared.show()
            }
            Divider()
            Button("退出 AuraBar", role: .destructive, action: quitApp)
        } label: {
            Image(nsImage: TintedSymbol.make("gearshape", color: theme.textSecondary))
                .frame(width: 18, height: 14)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .disabled(isPreview)
        .accessibilityLabel("设置")
        .help("设置")
    }
}

// MARK: - Hoverable plain button style

/// SwiftUI's .plain button style gives no hover feedback, but native
/// macOS popovers (Control Center, the calendar) highlight clickable
/// rows under the cursor. Give text and icon buttons a subtle outline
/// without changing the contrast of their contents.
struct HoverablePlainButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        PanelControlState(pressed: configuration.isPressed) {
            configuration.label
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
        }
    }
}

extension ButtonStyle where Self == HoverablePlainButtonStyle {
    static var hoverablePlain: HoverablePlainButtonStyle {
        HoverablePlainButtonStyle()
    }
}

// MARK: - Shared panel and surfaces

enum PanelSurface: String, CaseIterable {
    case material, solid

    static let key = "AuraBar.appearance.panelSurface"

    var title: String {
        self == .material ? "磨砂半透明" : "不透明"
    }

    func effective(reduceTransparency: Bool) -> Self {
        reduceTransparency ? .solid : self
    }

    func tintOpacity(isDark: Bool, backdrop: PanelBackdropStyle = .highlighted) -> Double {
        guard self == .material else { return 1 }
        // Keep the calendar's theme color recognizable against bright wallpaper,
        // without disabling the user's material setting.
        if backdrop == .paper {
            return isDark ? 0.97 : 0.93
        }
        return isDark ? 0.36 : 0.26
    }

    var cardOpacity: Double {
        self == .solid ? 1 : 0.58
    }
}

enum PanelBackdropStyle: CaseIterable {
    case highlighted, flat, paper

    func highlight(in theme: Theme) -> Color? {
        self == .highlighted ? theme.panelHighlight : nil
    }
}

enum PanelMetrics {
    static let width: CGFloat = 368
    static let inset: CGFloat = 16
    static let sectionGap: CGFloat = 13
    static let gridGap: CGFloat = 8
    static let cardInset: CGFloat = 12
    static let cardRadius: CGFloat = 14
    static let insetRadius: CGFloat = 8
    static let maximumHeight: CGFloat = 640

    static func heightBudget(anchorBottom: CGFloat, visibleBottom: CGFloat) -> CGFloat {
        min(maximumHeight, max(0, anchorBottom - visibleBottom - 20))
    }
}

enum PanelTypography {
    static let title = Font.system(.title2, design: .rounded).weight(.semibold)
    static let section = Font.subheadline.weight(.semibold)
    static let label = Font.callout.weight(.medium)
    static let caption = Font.caption
    static let badge = Font.caption.weight(.semibold)
    static let chartLabel = Font.caption2.monospacedDigit()
    static let rowValue = Font.system(.callout, design: .rounded).weight(.semibold).monospacedDigit()

    static func number(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .rounded).monospacedDigit()
    }
}

extension EnvironmentValues {
    /// An unbounded settings sample can use the settings page's own scroller.
    @Entry var panelHeightBudget: CGFloat? = PanelMetrics.maximumHeight
    /// The space left for content after the header, footer and body insets.
    @Entry var panelContentHeightBudget: CGFloat? = nil
    @Entry var panelWidth: CGFloat = PanelMetrics.width
    @Entry var isPanelPreview = false
    @Entry var panelSurface: PanelSurface = .material
    @Entry var cardSurface: PanelSurface = .solid
    @Entry var overviewRoute: OverviewRoute? = nil
}

enum PanelOverflow: Sendable {
    case paging, native, scrollOnly
}

/// Identifies the entire scroll body, including its bottom inset.
enum PanelScrollTarget: Hashable {
    case content
}

/// A single native scroll surface between a fixed header and footer. Short
/// content hugs its natural height without replacing the ScrollView on overflow.
struct PopoverPanel<Header: View, Content: View, Footer: View>: View {
    let overflow: PanelOverflow
    let backdrop: PanelBackdropStyle
    let header: Header
    let content: Content
    let footer: Footer

    @Environment(\.panelHeightBudget) private var heightBudget
    @Environment(\.panelWidth) private var width
    @Environment(\.panelSurface) private var surface
    @State private var headerHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0

    init(
        overflow: PanelOverflow = .paging,
        backdrop: PanelBackdropStyle = .highlighted,
        @ViewBuilder header: () -> Header,
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer,
    ) {
        self.overflow = overflow
        self.backdrop = backdrop
        self.header = header()
        self.content = content()
        self.footer = footer()
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, PanelMetrics.inset)
                .padding(.top, PanelMetrics.inset)
                .padding(.bottom, 12)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { headerHeight = $0 }

            if let heightBudget {
                PanelScrollBody(heightBudget: max(0, heightBudget - headerHeight - footerHeight), overflow: overflow) { available in
                    sections(heightBudget: available)
                }
            } else {
                sections(heightBudget: nil)
            }

            VStack(spacing: 0) {
                PanelRule()
                footer
                    .frame(minHeight: 32)
                    .padding(.vertical, 3)
            }
            .padding(.horizontal, PanelMetrics.inset)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { footerHeight = $0 }
        }
        .frame(width: width)
        .background { PanelBackdrop(style: backdrop) }
        .environment(\.cardSurface, surface)
    }

    private func sections(heightBudget: CGFloat?) -> some View {
        let bottomInset: CGFloat = 10
        return VStack(alignment: .leading, spacing: PanelMetrics.sectionGap) { content }
            .environment(\.panelContentHeightBudget, heightBudget.map { max(0, $0 - bottomInset) })
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, PanelMetrics.inset)
            .padding(.bottom, bottomInset)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct PanelScrollExtent: Equatable, Sendable {
    enum Direction { case up, down }

    let contentHeight: CGFloat
    let visibleTop: CGFloat
    let visibleHeight: CGFloat

    func pageAnchor(_ direction: Direction) -> UnitPoint? {
        let travel = max(0, contentHeight - visibleHeight)
        let offset = min(travel, max(0, visibleTop))
        let distance = direction == .up ? offset : travel - offset
        guard visibleHeight > 0, distance > 0.5 else { return nil }
        // Leave a little overlap between pages. Aligning the same fractional
        // point of the content and viewport scrolls to that fraction of travel.
        let step = visibleHeight * (direction == .up ? -0.9 : 0.9)
        let next = min(travel, max(0, offset + step))
        return UnitPoint(x: 0, y: next / travel)
    }
}

private struct PanelScrollBody<Content: View>: View {
    let heightBudget: CGFloat
    let overflow: PanelOverflow
    @ViewBuilder let content: (CGFloat) -> Content
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var extent: PanelScrollExtent?

    private let controlsHeight: CGFloat = 20

    var body: some View {
        // Test against the full budget, not the already reduced viewport.
        let overflows = (extent?.contentHeight ?? 0) > heightBudget + 0.5
        let showsPaging = overflows && overflow == .paging && heightBudget >= controlsHeight * 2
        let available = heightBudget - (showsPaging ? controlsHeight : 0)
        let showsIndicator = overflows && !showsPaging && overflow != .scrollOnly
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                ScrollView {
                    content(available)
                        .id(PanelScrollTarget.content)
                        .onGeometryChange(for: PanelScrollExtent.self) { [overflow] geometry in
                            let visible = overflow == .paging ? geometry.bounds(of: .scrollView(axis: .vertical)) : nil
                            return PanelScrollExtent(
                                contentHeight: geometry.size.height,
                                visibleTop: visible?.minY ?? 0,
                                visibleHeight: visible?.height ?? 0,
                            )
                        } action: { extent = $0 }
                }
                .scrollContentBackground(.hidden)
                .scrollIndicators(showsIndicator ? .automatic : .never, axes: .vertical)
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: extent.map { min(ceil($0.contentHeight), available) })
                .frame(maxHeight: available)
                if showsPaging {
                    HStack(spacing: 6) {
                        pageButton(.up, using: proxy)
                        pageButton(.down, using: proxy)
                    }
                    .frame(height: controlsHeight)
                }
            }
        }
    }

    private func pageButton(_ direction: PanelScrollExtent.Direction, using proxy: ScrollViewProxy) -> some View {
        let title = direction == .up ? "向上翻页" : "向下翻页"
        let anchor = extent?.pageAnchor(direction)
        return Button {
            guard let anchor else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                proxy.scrollTo(PanelScrollTarget.content, anchor: anchor)
            }
        } label: {
            Image(systemName: direction == .up ? "chevron.up" : "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(theme.textSecondary)
                .opacity(anchor == nil ? 0.35 : 1)
                .frame(width: 22, height: 14)
        }
        .buttonStyle(.hoverablePlain)
        .disabled(anchor == nil)
        .accessibilityLabel(Text(title))
        .help(title)
    }
}

private struct PanelBackdrop: View {
    let style: PanelBackdropStyle
    @Environment(\.isPanelPreview) private var isPreview
    @Environment(\.theme) private var theme
    @Environment(\.panelSurface) private var surface

    var body: some View {
        ZStack {
            // Only the settings sample needs an in-window material. Live
            // popovers reveal AppKit's own behind-window blur and chrome.
            if isPreview, surface == .material {
                Rectangle().fill(.thinMaterial)
            }
            Group {
                if let highlight = style.highlight(in: theme) {
                    LinearGradient(colors: [highlight, theme.background], startPoint: .topLeading, endPoint: .bottomTrailing)
                } else {
                    theme.background
                }
            }
            .opacity(surface.tintOpacity(isDark: theme.isDark, backdrop: style))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct PanelHeader: View {
    let title: String
    let subtitle: String
    let symbol: String
    var color: Color?

    @Environment(\.theme) private var theme
    @Environment(\.overviewRoute) private var route

    var body: some View {
        HStack(spacing: 10) {
            if let route {
                Button {
                    route.showSummary()
                } label: {
                    Image(systemName: "chevron.backward")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.markInk(theme.accent))
                        .frame(width: 16, height: 28)
                }
                .buttonStyle(.hoverablePlain)
                .accessibilityLabel("返回系统概览")
                .help("返回系统概览")
            }
            PanelSymbolBadge(symbol: symbol, color: color ?? theme.accent, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(PanelTypography.title)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle)
                    .font(PanelTypography.caption)
                    .foregroundStyle(theme.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension MenuBarModule {
    func panelColor(in theme: Theme) -> Color {
        switch self {
        case .gpu: theme.aqua
        case .memory: theme.orange
        case .disk, .battery: theme.ok
        case .weather: theme.warning
        default: theme.accent
        }
    }
}

struct PanelSymbolBadge: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 24

    @Environment(\.theme) private var theme

    var body: some View {
        let fill = theme.badgeFill(color)
        let ink = theme.markInk(color, on: fill)
        let shape = RoundedRectangle(cornerRadius: size * 0.27)
        Image(systemName: symbol)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(ink)
            .frame(width: size, height: size)
            .background(fill, in: shape)
            .overlay { shape.strokeBorder(ink.opacity(0.22), lineWidth: 1).allowsHitTesting(false) }
            .accessibilityHidden(true)
    }
}

struct PanelBadge: View {
    let title: String
    var symbol: String?
    let color: Color

    @Environment(\.theme) private var theme

    var body: some View {
        let fill = theme.badgeFill(color)
        HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol).accessibilityHidden(true)
            }
            Text(title)
        }
        .font(PanelTypography.badge)
        .lineLimit(1)
        .foregroundStyle(theme.textInk(color, on: fill))
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(fill, in: Capsule())
    }
}

struct PanelFooter<Leading: View, Actions: View>: View {
    @ViewBuilder let leading: Leading
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: 8) {
            leading
            Spacer(minLength: 4)
            HStack(spacing: 4) {
                actions
                SettingsGearMenu()
            }
        }
    }
}

extension PanelFooter where Actions == EmptyView {
    init(@ViewBuilder leading: () -> Leading) {
        self.init(leading: leading) { EmptyView() }
    }
}

struct PanelFooterLink: View {
    let title: String
    var symbol = "arrow.up.right"
    let action: () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.isPanelPreview) private var isPreview

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                Image(systemName: symbol)
                    .font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .font(PanelTypography.caption.weight(.medium))
            .foregroundStyle(theme.textSecondary)
            .frame(minHeight: 22)
        }
        .buttonStyle(.hoverablePlain)
        .disabled(isPreview)
    }
}

struct PanelRule: View {
    @Environment(\.theme) private var theme

    var body: some View {
        Rectangle().fill(theme.rule).frame(height: 1)
            .accessibilityHidden(true)
    }
}

struct PanelSectionTitle: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(PanelTypography.section)
            .accessibilityAddTraits(.isHeader)
    }
}

struct PanelDisclosureButton: View {
    let title: String
    let expandedTitle: String
    @Binding var isExpanded: Bool
    var compact = true
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { isExpanded.toggle() }
        } label: {
            HStack(spacing: 5) {
                Text(isExpanded ? expandedTitle : title)
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: compact ? 8 : 10, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .font(compact ? .caption.weight(.medium) : PanelTypography.label)
            .foregroundStyle(theme.textSecondary)
            .frame(minHeight: compact ? nil : 22)
        }
        .buttonStyle(.hoverablePlain)
        .accessibilityValue(isExpanded ? "已展开" : "已折叠")
    }
}

struct ThemedSegmented<Option: Hashable>: View {
    let options: [Option]
    let label: (Option) -> String
    @Binding var selection: Option
    var compact = false

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                Button {
                    selection = option
                } label: {
                    Text(label(option))
                        .font(compact ? .caption.weight(.medium) : .callout.weight(.medium))
                        .foregroundStyle(selection == option ? theme.textInk(theme.accent, on: theme.cardBackground) : theme.textPrimary)
                        .padding(.horizontal, compact ? 7 : 10)
                        .padding(.vertical, compact ? 3 : 4)
                        .frame(maxWidth: compact ? nil : .infinity)
                        .background(selection == option ? theme.cardBackground : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .overlay {
                            if selection == option {
                                RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(theme.markInk(theme.accent, on: theme.cardBackground).opacity(0.55), lineWidth: 1)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == option ? .isSelected : [])
            }
        }
        .padding(2)
        .background(theme.background, in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7).strokeBorder(theme.rule, lineWidth: 1).allowsHitTesting(false)
        }
        .fixedSize(horizontal: compact, vertical: false)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: selection)
        .accessibilityElement(children: .contain)
    }
}

struct PanelCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(PanelMetrics.cardInset)
            .panelCardSurface()
    }
}

private struct PanelControlState<Content: View>: View {
    let pressed: Bool
    var card = false
    @ViewBuilder let content: Content

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: card ? PanelMetrics.cardRadius : 6)
        let highlight = enabled ? (pressed ? 0.82 : hovered ? 0.55 : 0) : 0
        Group {
            if card {
                content.panelCardSurface()
            } else {
                content
            }
        }
        // A wash over the whole card would reduce the contrast of its small labels.
        .overlay {
            if highlight > 0 {
                shape.strokeBorder(theme.markInk(theme.accent).opacity(highlight), lineWidth: pressed ? 1.5 : 1)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(shape)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
    }
}

struct PanelCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        PanelControlState(pressed: configuration.isPressed, card: true) {
            configuration.label
        }
    }
}

extension ButtonStyle where Self == PanelCardButtonStyle {
    static var panelCard: PanelCardButtonStyle {
        PanelCardButtonStyle()
    }
}

private struct CardSurfaceModifier: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.cardSurface) private var surface

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: PanelMetrics.cardRadius)
        content
            .background {
                shape.fill(LinearGradient(colors: [theme.cardHighlight, theme.cardBackground], startPoint: .top, endPoint: .bottom))
                    .opacity(surface.cardOpacity)
            }
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [theme.cardBorder, theme.rule], startPoint: .top, endPoint: .bottom), lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    func panelCardSurface() -> some View {
        modifier(CardSurfaceModifier())
    }
}
