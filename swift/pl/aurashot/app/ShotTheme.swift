import AppKit

/// Everforest Dark Hard for AuraShot's chrome, not for captured pixels or
/// user-selected annotation colors.
enum ShotTheme {
    private enum Everforest {
        // Upstream hard/dark palette: sainnhe/everforest.
        static let bgDim = color(0x1E2326)
        static let bg0 = color(0x272E33)
        static let bg1 = color(0x2E383C)
        static let bg2 = color(0x374145)
        static let bg3 = color(0x414B50)
        static let bg5 = color(0x4F5B58)
        static let bgGreen = color(0x3C4841)
        static let foreground = color(0xD3C6AA)
        static let grey0 = color(0x7A8478)
        static let grey2 = color(0x9DA9A0)
        static let blue = color(0x7FBBB3)
        static let green = color(0xA7C080)
        static let yellow = color(0xDBBC7F)
        static let red = color(0xE67E80)
    }

    enum Window {
        static let canvas = Everforest.bgDim
        // One shade below the canvas for sidebar and image wells.
        static let rail = color(0x191E21)
        static let surface = Everforest.bg0
        static let hover = Everforest.bg1
        static let selection = Everforest.bgGreen
        static let hairline = Everforest.bg2
        static let ink = Everforest.foreground
        static let secondary = Everforest.grey2
        static let success = Everforest.green
        static let warning = Everforest.yellow
        static let error = Everforest.red
    }

    enum Overlay {
        static let surface = Window.canvas
        static let module = Window.surface
        static let hover = Window.hover
        static let selection = Window.selection
        static let ink = Window.ink
        static let secondary = Window.secondary
        static let disabled = Everforest.grey0
        static let hairline = Window.hairline

        // Keep masks and outline backing neutral over arbitrary desktop colors.
        static let frame = NSColor.white.withAlphaComponent(0.65)
        static let underlay = NSColor.black.withAlphaComponent(0.70)
        static let veil = NSColor.black.withAlphaComponent(0.54)
        static let preparationVeil = NSColor.black.withAlphaComponent(0.46)
    }

    enum Preferences {
        static let canvas = Window.canvas
        static let rail = Window.rail
        static let surface = Window.surface
        static let hairline = Window.hairline
        static let ink = Window.ink
        static let secondary = Window.secondary
        static let hover = Window.hover
        static let selection = Window.selection
        static let selectionEdge = Everforest.bg5
        static let accent = ShotTheme.accent
        static let key = Everforest.bg1
        static let keyEdge = Everforest.bg3
        static let controlEdge = Everforest.grey0
        static let success = Window.success
        static let warning = Window.warning
        static let error = Window.error

        static let inset: CGFloat = 26
        static let rowInset: CGFloat = 16
        static let sidebarWidth: CGFloat = 166
        static let groupRadius: CGFloat = 11
        static let controlRadius: CGFloat = 7
        static let keyRadius: CGFloat = 4
        static let title = NSFont.systemFont(ofSize: 26, weight: .semibold)
        static let rowTitle = NSFont.systemFont(ofSize: 13, weight: .medium)
        static let value = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    }

    @MainActor static let appearance = NSAppearance(named: .darkAqua)

    static let accent = Everforest.blue
    static let accentHover = color(0x93C8C0)
    static let accentPressed = color(0x6AA39E)
    static let onAccent = Everforest.bgDim

    static let panelRadius: CGFloat = 14
    static let controlRadius: CGFloat = 8
    static let tagRadius: CGFloat = 5
    static let windowInset: CGFloat = 24
    static let controlHeight: CGFloat = 30
    static let title = NSFont.systemFont(ofSize: 23, weight: .bold)
    static let heading = NSFont.systemFont(ofSize: 14, weight: .semibold)
    static let label = NSFont.systemFont(ofSize: 13)
    static let action = NSFont.systemFont(ofSize: 13, weight: .semibold)
    static let caption = NSFont.systemFont(ofSize: 12)
    static let readout = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    static let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)

    static func symbol(_ name: String, label: String, size: CGFloat = 15,
                       weight: NSFont.Weight = .medium) -> NSImage?
    {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight))
        image?.isTemplate = true
        return image
    }

    @MainActor static func configureWindow(_ window: NSWindow) {
        window.appearance = appearance
        window.backgroundColor = Window.canvas
    }

    @MainActor static func configureOverlay(_ view: NSView) {
        view.appearance = appearance
        view.wantsLayer = true
        view.layer?.backgroundColor = Overlay.surface.cgColor
        view.layer?.cornerRadius = panelRadius
        view.layer?.cornerCurve = .continuous
        view.layer?.borderColor = Overlay.hairline.cgColor
        view.layer?.borderWidth = 1
    }

    private static func color(_ rgb: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1,
        )
    }
}

/// A layer-backed surface that re-resolves its CGColors on appearance changes.
final class ShotSurfaceView: NSView {
    private let fill: NSColor
    private let stroke: NSColor?

    init(fill: NSColor, radius: CGFloat = 0, stroke: NSColor? = nil, clips: Bool = false) {
        self.fill = fill
        self.stroke = stroke
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = stroke == nil ? 0 : 1
        layer?.masksToBounds = clips
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var wantsUpdateLayer: Bool {
        true
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = fill.cgColor
            layer?.borderColor = stroke?.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// The only filled action in a surface. Keep NSButton's activation, keyboard
/// focus and accessibility; paint the bezel ourselves for dark ink on teal.
final class ShotPrimaryButton: NSButton {
    private var hoverArea: NSTrackingArea?
    private var pointerInside = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .exterior
        setLabel("")
    }

    convenience init(label: String, target: AnyObject, action: Selector) {
        self.init(frame: .zero)
        self.target = target
        self.action = action
        setLabel(label)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isEnabled: Bool {
        didSet { setLabel(attributedTitle.string) }
    }

    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        return NSSize(width: size.width + 18, height: max(ShotTheme.controlHeight, size.height))
    }

    func setLabel(_ text: String) {
        let foreground = isEnabled ? ShotTheme.onAccent : ShotTheme.Window.secondary
        attributedTitle = NSAttributedString(string: text, attributes: [
            .font: ShotTheme.action,
            .foregroundColor: foreground,
        ])
        contentTintColor = foreground
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        let area = NSTrackingArea(
            rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
            owner: self, userInfo: nil,
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        pointerInside = true
        needsDisplay = true
    }

    override func mouseExited(with _: NSEvent) {
        pointerInside = false
        needsDisplay = true
    }

    override var focusRingMaskBounds: NSRect {
        bounds
    }

    override func drawFocusRingMask() {
        bezel.fill()
    }

    private var bezel: NSBezierPath {
        NSBezierPath(roundedRect: bounds, xRadius: ShotTheme.controlRadius, yRadius: ShotTheme.controlRadius)
    }

    override func draw(_ dirtyRect: NSRect) {
        let fill = if !isEnabled {
            ShotTheme.Window.hover
        } else if isHighlighted {
            ShotTheme.accentPressed
        } else if pointerInside {
            ShotTheme.accentHover
        } else {
            ShotTheme.accent
        }
        fill.setFill()
        bezel.fill()
        super.draw(dirtyRect)
    }
}
