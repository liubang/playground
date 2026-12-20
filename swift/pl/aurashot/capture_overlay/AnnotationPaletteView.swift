import AppKit

/// The second panel under the toolbar while an annotation tool is
/// active. Design:
///
///   - The TOP row adapts to the active tool: stroke-width previews for
///     shapes/freehand, A-size presets for text, pixel-block previews
///     for mosaic; hidden entirely for step markers.
///   - The BOTTOM row is always the color row: generous swatches plus a
///     "+" that opens NSColorPanel for arbitrary colors.
///   - Every tool remembers its own style (color + variant) — switching
///     tools never clobbers another tool's look.
///
/// Pure custom drawing + hit-testing like the toolbar; hover and
/// selection states are drawn, not button-based.
final class AnnotationPaletteView: NSView {
    /// Per-tool style, persisted per tool while the panel lives.
    struct ToolStyle {
        var color: NSColor = .systemRed
        var lineWidth: CGFloat = AnnotationPaletteView.widths[1]
        var fontSize: CGFloat = AnnotationPaletteView.fontSizes[1]
        var mosaicLevel: Int = 1
        /// Font choice for the text tool (see `fonts` below).
        var fontFamily: String = "system"
        var fontBold: Bool = true
    }

    /// What changed in the palette: the container only reacts to some
    /// kinds (e.g. a mosaic re-bake is needed for an intensity change,
    /// not for dragging around the color wheel — and with the color
    /// panel's continuous updates that distinction is the difference
    /// between 60fps and a CIFilter render per tick).
    enum Change {
        case color
        case variant // stroke width / font size / mosaic intensity
        case font
    }

    var onChange: ((Change) -> Void)?

    static let widths: [CGFloat] = [2, 4, 7]
    static let fontSizes: [CGFloat] = [14, 20, 28]
    /// Mosaic block multipliers relative to the auto size.
    static let mosaicScales: [CGFloat] = [0.75, 1.0, 1.5]

    static let colors: [NSColor] = [
        .white, .black,
        .systemRed, .systemOrange, .systemYellow,
        .systemGreen, .systemBlue, .systemPurple,
    ]

    /// Text-tool font menu: curated families guaranteed on any macOS
    /// install. nil PostScript names mean "system font with weight".
    static let fonts: [(id: String, title: String, regular: String?, bold: String?)] = [
        ("system", "系统默认", nil, nil),
        ("pingfang", "苹方", "PingFangSC-Regular", "PingFangSC-Semibold"),
        ("helvetica", "Helvetica Neue", "HelveticaNeue", "HelveticaNeue-Bold"),
        ("times", "Times", "TimesNewRomanPSMT", "TimesNewRomanPS-BoldMT"),
        ("menlo", "Menlo", "Menlo-Regular", "Menlo-Bold"),
    ]

    private(set) var activeTool: AnnotationTool?
    private var styles: [AnnotationTool: ToolStyle] = [:]
    private var customColor: NSColor?
    private var hoverIndex: Int? // 0...2 variant; 100 and up for colors

    // Font pickers: real AppKit controls on the custom-drawn panel,
    // shown only while the text tool is armed.
    private let fontFamilyPopUp = NSPopUpButton()
    private let fontStylePopUp = NSPopUpButton()
    private let familyPopUpWidth: CGFloat = 104
    private let stylePopUpWidth: CGFloat = 72
    private let popUpHeight: CGFloat = 22

    // Layout metrics (points).
    private let rowHeight: CGFloat = 30
    private let cellWidth: CGFloat = 29
    private let padding: CGFloat = 10
    private let rowGap: CGFloat = 8
    private let labelWidth: CGFloat = 38

    private var controlsX: CGFloat {
        padding + labelWidth
    }

    // MARK: - Public API

    /// Shows the variant row appropriate for the tool; nil hides the
    /// panel entirely (handled by the container).
    func activate(_ tool: AnnotationTool?) {
        activeTool = tool
        hoverIndex = nil
        if let index = Self.fonts.firstIndex(where: { $0.id == style.fontFamily }) {
            fontFamilyPopUp.selectItem(at: index)
        }
        fontStylePopUp.selectItem(at: style.fontBold ? 1 : 0)
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    var currentColor: NSColor {
        style.color
    }

    var currentLineWidth: CGFloat {
        style.lineWidth
    }

    var currentFontSize: CGFloat {
        style.fontSize
    }

    var currentMosaicScale: CGFloat {
        Self.mosaicScales[style.mosaicLevel]
    }

    /// Resolves the text tool's family + weight choice into a font.
    /// Unknown family names fall back to the system font rather than
    /// a broken document.
    func currentFont(size: CGFloat? = nil) -> NSFont {
        let size = size ?? style.fontSize
        let family = Self.fonts.first { $0.id == style.fontFamily } ?? Self.fonts[0]
        let name = style.fontBold ? family.bold : family.regular
        if let name, let font = NSFont(name: name, size: size) {
            return font
        }
        return NSFont.systemFont(ofSize: size, weight: style.fontBold ? .bold : .regular)
    }

    private var style: ToolStyle {
        guard let activeTool else { return ToolStyle() }
        return styles[activeTool] ?? ToolStyle()
    }

    private func mutateStyle(_ body: (inout ToolStyle) -> Void) {
        guard let activeTool else { return }
        var value = styles[activeTool] ?? ToolStyle()
        body(&value)
        styles[activeTool] = value
    }

    // MARK: - Layout

    private var hasVariantRow: Bool {
        guard let activeTool else { return false }
        return activeTool != .step
    }

    private var colorCellCount: Int {
        Self.colors.count + 1
    } // +1 custom

    override var intrinsicContentSize: CGSize {
        let variantCells = hasVariantRow ? 3 : 0
        let rowCount = hasVariantRow ? 2 : 1
        var variantWidth = CGFloat(variantCells) * cellWidth
        if activeTool == .text {
            variantWidth += 8 + familyPopUpWidth + 6 + stylePopUpWidth
        }
        let width = max(
            variantWidth,
            CGFloat(colorCellCount) * cellWidth,
        ) + labelWidth + padding * 2
        let height = padding * 2 + CGFloat(rowCount) * rowHeight
            + (rowCount == 2 ? rowGap : 0)
        return CGSize(width: width, height: height)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        ShotTheme.configureOverlay(self)
        setAccessibilityRole(.group)
        setAccessibilityLabel("标注样式")
        buildFontPopUps()
    }

    private func buildFontPopUps() {
        for popUp in [fontFamilyPopUp, fontStylePopUp] {
            popUp.pullsDown = false
            popUp.controlSize = .small
            popUp.font = ShotTheme.caption
            popUp.isHidden = true
            addSubview(popUp)
        }
        for family in Self.fonts {
            fontFamilyPopUp.addItem(withTitle: family.title)
        }
        fontStylePopUp.addItems(withTitles: ["常规", "粗体"])
        fontFamilyPopUp.setAccessibilityLabel("字体")
        fontStylePopUp.setAccessibilityLabel("字重")
        fontFamilyPopUp.target = self
        fontFamilyPopUp.action = #selector(fontFamilyChanged(_:))
        fontStylePopUp.target = self
        fontStylePopUp.action = #selector(fontStyleChanged(_:))
    }

    @objc private func fontFamilyChanged(_ sender: NSPopUpButton) {
        let index = min(max(sender.indexOfSelectedItem, 0), Self.fonts.count - 1)
        mutateStyle { $0.fontFamily = Self.fonts[index].id }
        onChange?(.font)
        needsDisplay = true
    }

    @objc private func fontStyleChanged(_ sender: NSPopUpButton) {
        mutateStyle { $0.fontBold = (sender.indexOfSelectedItem == 1) }
        onChange?(.font)
        needsDisplay = true
    }

    /// The popups sit in the variant row, right of the size presets.
    override func layout() {
        super.layout()
        let show = (activeTool == .text)
        fontFamilyPopUp.isHidden = !show
        fontStylePopUp.isHidden = !show
        guard show else { return }
        let y = bounds.maxY - padding - rowHeight + (rowHeight - popUpHeight) / 2
        var x = controlsX + 3 * cellWidth + 8
        fontFamilyPopUp.frame = CGRect(x: x, y: y, width: familyPopUpWidth, height: popUpHeight)
        x += familyPopUpWidth + 6
        fontStylePopUp.frame = CGRect(x: x, y: y, width: stylePopUpWidth, height: popUpHeight)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - Geometry

    /// Top row sits at the top (maxY side); color row below it.
    private func variantCellCenter(_ index: Int) -> CGPoint {
        CGPoint(
            x: controlsX + cellWidth * (CGFloat(index) + 0.5),
            y: bounds.maxY - padding - rowHeight / 2,
        )
    }

    private func colorCellCenter(_ index: Int) -> CGPoint {
        CGPoint(
            x: controlsX + cellWidth * (CGFloat(index) + 0.5),
            y: bounds.minY + padding + rowHeight / 2,
        )
    }

    /// nil / variant row 0...2 / color row 100...108 (108 = custom "+").
    private func hitCell(at p: CGPoint) -> Int? {
        if hasVariantRow {
            for index in 0 ..< 3 {
                let c = variantCellCenter(index)
                if abs(p.x - c.x) < cellWidth / 2, abs(p.y - c.y) < rowHeight / 2 {
                    return index
                }
            }
        }
        for index in 0 ..< colorCellCount {
            let c = colorCellCenter(index)
            if abs(p.x - c.x) < cellWidth / 2, abs(p.y - c.y) < rowHeight / 2 {
                return 100 + index
            }
        }
        return nil
    }

    // MARK: - Interaction

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways],
            owner: self,
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        // We're a custom-drawn control surface, not crosshair country —
        // without this the selection view's cursor sticks.
        NSCursor.arrow.set()
        let p = convert(event.locationInWindow, from: nil)
        let hit = hitCell(at: p)
        if hit != hoverIndex {
            hoverIndex = hit
            needsDisplay = true
        }
    }

    override func mouseExited(with _: NSEvent) {
        hoverIndex = nil
        needsDisplay = true
    }

    /// Handle the click on mouse-DOWN (snappier, and swallows the
    /// event). Without an override here the press would propagate up
    /// to the SelectionView and be read as "click outside → new
    /// selection", wiping the annotations the user is styling.
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard let hit = hitCell(at: p) else { return }

        if hit < 100 {
            // Variant row.
            mutateStyle { style in
                switch activeTool {
                case .text: style.fontSize = Self.fontSizes[hit]
                case .mosaic: style.mosaicLevel = hit
                default: style.lineWidth = Self.widths[hit]
                }
            }
            onChange?(.variant)
        } else {
            let colorIndex = hit - 100
            if colorIndex == Self.colors.count {
                openColorPanel()
                return
            }
            mutateStyle { $0.color = Self.colors[colorIndex] }
            onChange?(.color)
        }
        needsDisplay = true
    }

    override func mouseUp(with _: NSEvent) {
        // Swallowed — see mouseDown.
    }

    // MARK: - Custom color

    /// NSColorPanel is a shared singleton that does NOT retain its
    /// target and exposes no target getter. The palette that opened the
    /// panel records itself here so deinit can detach the panel ONLY
    /// while it still owns it — after a session teardown the palette is
    /// freed, and a dangling panel target is a use-after-free the next
    /// time the user touches the color wheel.
    private weak static var colorPanelOwner: AnnotationPaletteView?

    private func openColorPanel() {
        let panel = NSColorPanel.shared
        panel.color = customColor ?? style.color
        panel.isContinuous = true
        panel.showsAlpha = false
        panel.setTarget(self)
        panel.setAction(#selector(colorPanelChanged(_:)))
        Self.colorPanelOwner = self
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    deinit {
        if Self.colorPanelOwner === self {
            Self.colorPanelOwner = nil
            let panel = NSColorPanel.shared
            panel.setTarget(nil)
            panel.setAction(nil)
            // The panel belonged to this capture session's annotation
            // flow; with nobody left to receive color changes, take it
            // off screen rather than leaving an inert window floating.
            panel.close()
        }
    }

    @objc private func colorPanelChanged(_ panel: NSColorPanel) {
        customColor = panel.color
        mutateStyle { $0.color = panel.color }
        onChange?(.color)
        needsDisplay = true
    }

    // MARK: - Drawing

    override func draw(_: NSRect) {
        if hasVariantRow {
            let label = switch activeTool {
            case .text: "字号"
            case .mosaic: "像素"
            default: "线宽"
            }
            drawRowLabel(label, at: variantCellCenter(0).y)
            ShotTheme.Overlay.hairline.setFill()
            NSRect(x: padding, y: padding + rowHeight + rowGap / 2,
                   width: bounds.width - 2 * padding, height: 1).fill()
            drawVariantRow()
        }
        drawRowLabel("颜色", at: colorCellCenter(0).y)
        drawColorRow()
    }

    private func drawRowLabel(_ label: String, at centerY: CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: ShotTheme.caption,
            .foregroundColor: ShotTheme.Overlay.secondary,
        ]
        label.draw(at: NSPoint(x: padding + 2, y: centerY - label.size(withAttributes: attrs).height / 2),
                   withAttributes: attrs)
    }

    private func drawVariantRow() {
        guard let activeTool else { return }
        for index in 0 ..< 3 {
            let center = variantCellCenter(index)
            let selected = isVariantSelected(index)
            if selected || hoverIndex == index {
                let chip = NSBezierPath(
                    roundedRect: NSRect(x: center.x - 13, y: center.y - 13, width: 26, height: 26),
                    xRadius: ShotTheme.tagRadius, yRadius: ShotTheme.tagRadius,
                )
                (selected ? ShotTheme.Overlay.selection : ShotTheme.Overlay.hover).setFill()
                chip.fill()
                (selected ? ShotTheme.accent : ShotTheme.Overlay.hairline).setStroke()
                chip.lineWidth = 1
                chip.stroke()
            }
            let ink = selected ? ShotTheme.accent : ShotTheme.Overlay.ink
            switch activeTool {
            case .text:
                let size = Self.fontSizes[index] * 0.82
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: currentFont(size: size),
                    .foregroundColor: ink,
                ]
                let glyph = "A"
                let glyphSize = glyph.size(withAttributes: attributes)
                glyph.draw(
                    at: CGPoint(x: center.x - glyphSize.width / 2,
                                y: center.y - glyphSize.height / 2),
                    withAttributes: attributes,
                )
            case .mosaic:
                drawMosaicPreview(at: center, level: index, ink: ink)
            default:
                // Keep the weight preview legible regardless of the output color.
                let line = NSBezierPath()
                line.lineWidth = Self.widths[index]
                line.lineCapStyle = .round
                line.move(to: CGPoint(x: center.x - 8, y: center.y))
                line.line(to: CGPoint(x: center.x + 8, y: center.y))
                ink.setStroke()
                line.stroke()
            }
        }
    }

    private func isVariantSelected(_ index: Int) -> Bool {
        switch activeTool {
        case .text: Self.fontSizes[index] == style.fontSize
        case .mosaic: index == style.mosaicLevel
        default: Self.widths[index] == style.lineWidth
        }
    }

    private func drawMosaicPreview(at center: CGPoint, level: Int, ink: NSColor) {
        // 3×3 checkerboard whose blocks grow with the level.
        let block: CGFloat = [3, 4.5, 6][level]
        let origin = CGPoint(x: center.x - block * 1.5, y: center.y - block * 1.5)
        ink.setFill()
        for row in 0 ..< 3 {
            for col in 0 ..< 3 where (row + col) % 2 == 0 {
                let rect = CGRect(
                    x: origin.x + CGFloat(col) * block,
                    y: origin.y + CGFloat(row) * block,
                    width: block, height: block,
                )
                rect.fill()
            }
        }
    }

    private func drawColorRow() {
        for (index, color) in Self.colors.enumerated() {
            drawSwatch(color, at: colorCellCenter(index), selected: color == style.color, index: 100 + index)
        }
        // Custom color "+" cell: shows the picked color once set.
        let center = colorCellCenter(Self.colors.count)
        if let customColor {
            drawSwatch(customColor, at: center, selected: customColor == style.color, index: 100 + Self.colors.count)
        } else {
            let ring = NSBezierPath(ovalIn: CGRect(
                x: center.x - 8, y: center.y - 8, width: 16, height: 16,
            ))
            ShotTheme.Overlay.secondary.setStroke()
            ring.lineWidth = 1
            ring.stroke()
            let plus = NSBezierPath()
            plus.lineWidth = 1.4
            plus.move(to: CGPoint(x: center.x - 4, y: center.y))
            plus.line(to: CGPoint(x: center.x + 4, y: center.y))
            plus.move(to: CGPoint(x: center.x, y: center.y - 4))
            plus.line(to: CGPoint(x: center.x, y: center.y + 4))
            plus.stroke()
            if hoverIndex == 100 + Self.colors.count {
                drawHoverRing(at: center, radius: 12)
            }
        }
    }

    private func drawSwatch(_ color: NSColor, at center: CGPoint, selected: Bool, index: Int) {
        let rect = CGRect(x: center.x - 8, y: center.y - 8, width: 16, height: 16)
        let dot = NSBezierPath(ovalIn: rect)
        color.setFill()
        dot.fill()
        // A neutral edge keeps black and white selectable against the panel.
        ShotTheme.Overlay.frame.setStroke()
        dot.lineWidth = 0.5
        dot.stroke()
        if selected {
            drawSelectionRing(at: center, radius: 12)
        } else if hoverIndex == index {
            drawHoverRing(at: center, radius: 12)
        }
    }

    private func drawSelectionRing(at center: CGPoint, radius: CGFloat) {
        let ring = NSBezierPath(ovalIn: CGRect(
            x: center.x - radius, y: center.y - radius,
            width: radius * 2, height: radius * 2,
        ))
        ShotTheme.accent.setStroke()
        ring.lineWidth = 1.5
        ring.stroke()
    }

    private func drawHoverRing(at center: CGPoint, radius: CGFloat) {
        let ring = NSBezierPath(ovalIn: CGRect(
            x: center.x - radius, y: center.y - radius,
            width: radius * 2, height: radius * 2,
        ))
        ShotTheme.Overlay.frame.setStroke()
        ring.lineWidth = 1
        ring.stroke()
    }
}
