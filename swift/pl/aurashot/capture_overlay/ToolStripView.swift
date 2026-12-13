import AppKit

/// The floating toolbar shown below the selection once it is placed:
/// a white capsule with monoline gray glyphs, quiet separators and
/// a single blue confirmation button. Cancel turns red only on hover.
final class ToolStripView: NSView {
    enum Action {
        case tool(AnnotationTool)
        case undo
        case redo
        case clearAll
        case ocr
        case translate
        case scrolling
        case cancel
        case save
        case pin
        case done // copy + close
    }

    var onAction: ((Action) -> Void)?
    private(set) var activeTool: AnnotationTool?

    /// Same frame blue as the selection chrome.
    private static let selectionBlue = NSColor(red: 0.04, green: 0.52, blue: 1.0, alpha: 1)
    private static let iconTint = NSColor(srgbRed: 0.078, green: 0.098, blue: 0.137, alpha: 1)
    private static let secondaryIconTint = NSColor(srgbRed: 0.318, green: 0.357, blue: 0.427, alpha: 1)
    private static let primaryButtonWidth: CGFloat = 64
    private static let translatedPrimaryButtonWidth: CGFloat = 88

    private var currentPrimaryButtonWidth: CGFloat {
        translationReady ? Self.translatedPrimaryButtonWidth : Self.primaryButtonWidth
    }

    private enum Item {
        case button(symbol: String, tip: String, action: Action)
        case separator
    }

    private let items: [Item] = [
        .button(symbol: "square", tip: "矩形", action: .tool(.rectangle)),
        .button(symbol: "circle", tip: "椭圆", action: .tool(.ellipse)),
        .button(symbol: "line.diagonal", tip: "直线", action: .tool(.line)),
        .button(symbol: "arrow.up.right", tip: "箭头", action: .tool(.arrow)),
        .button(symbol: "pencil", tip: "手绘", action: .tool(.freehand)),
        .button(symbol: "checkerboard.rectangle", tip: "马赛克", action: .tool(.mosaic)),
        // NB: NOT SF Symbols' "character" — that glyph is locale
        // aware and renders as 字 on Chinese systems. "A" is special
        // cased in buildButtons() to a hand-drawn Latin letter.
        .button(symbol: "A", tip: "文字", action: .tool(.text)),
        .button(symbol: "1.circle", tip: "序号", action: .tool(.step)),
        .separator,
        .button(symbol: "arrow.uturn.backward", tip: "撤销 (⌘Z)", action: .undo),
        .button(symbol: "arrow.uturn.forward", tip: "重做 (⇧⌘Z)", action: .redo),
        .button(symbol: "trash", tip: "清空标注", action: .clearAll),
        .separator,
        .button(symbol: "xmark", tip: "取消 (Esc)", action: .cancel),
        .button(symbol: "rectangle.expand.vertical", tip: "滚动截图", action: .scrolling),
        .button(symbol: "translate", tip: "原位翻译 (Y) · 右键画面切换语言", action: .translate),
        .button(symbol: "text.viewfinder", tip: "高级文字校对 (OCR)", action: .ocr),
        .button(symbol: "square.and.arrow.down", tip: "保存到文件 (⌘S)", action: .save),
        .button(symbol: "pin", tip: "贴图 (⌘P)", action: .pin),
        .button(symbol: "checkmark", tip: "复制到剪贴板并关闭 (⏎)", action: .done),
    ]

    private let buttonSize = CGSize(width: 34, height: 34)
    private let spacing: CGFloat = 4
    private let padding: CGFloat = 12
    private let stripHeight: CGFloat = 46
    private var buttons: [Int: NSButton] = [:]
    private var hoveredButton: NSButton?
    private var scrollingConfirmation = false
    private var liveTextConfirmation = false
    private var translationActive = false
    private var translationReady = false

    override var intrinsicContentSize: CGSize {
        var width = padding * 2
        for item in items {
            switch item {
            case let .button(_, _, action):
                if case .done = action {
                    width += currentPrimaryButtonWidth + spacing
                } else {
                    width += buttonSize.width + spacing
                }
            case .separator: width += 10 + spacing
            }
        }
        return CGSize(width: width - spacing, height: stripHeight)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // Stadium pill: fully rounded ends, no border, soft shadow.
        layer?.cornerRadius = stripHeight / 2
        layer?.backgroundColor = NSColor(white: 0.99, alpha: 0.98).cgColor
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.shadowBlurRadius = 12
        self.shadow = shadow
        buildButtons()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Scrolling capture and Live Text temporarily change what the primary
    /// button confirms. Both states share one renderer so leaving Live Text
    /// cannot accidentally erase the scrolling mode (or vice versa).
    func setScrollingConfirmation(_ scrolling: Bool) {
        scrollingConfirmation = scrolling
        updatePrimaryButton()
    }

    func setLiveTextConfirmation(_ liveText: Bool) {
        liveTextConfirmation = liveText
        updatePrimaryButton()
    }

    func setTranslation(active: Bool, ready: Bool = false) {
        translationActive = active
        translationReady = active && ready
        updatePrimaryButton()
        updateButtonStyles()
    }

    private func updatePrimaryButton() {
        for (index, item) in items.enumerated() {
            guard case .button(_, _, .done) = item,
                  let button = buttons[index] else { continue }
            let tip: String
            let title: String
            let symbol: String
            if translationReady {
                tip = "复制翻译图片并关闭 (⏎) · ⇧⏎ 复制译文文本"
                title = "复制译图"
                symbol = "checkmark"
            } else if liveTextConfirmation {
                tip = "复制所选文字并关闭 (⏎)"
                title = "复制"
                symbol = "checkmark"
            } else if scrollingConfirmation {
                tip = "开始滚动截图 (⏎)"
                title = "开始"
                symbol = "play"
            } else {
                tip = "复制图片到剪贴板并关闭 (⏎)"
                title = "复制"
                symbol = "checkmark"
            }
            button.frame.size.width = currentPrimaryButtonWidth
            button.image = Self.symbolImage(symbol, description: tip)
            button.attributedTitle = Self.primaryTitle(title)
            button.toolTip = tip
            button.setAccessibilityLabel(tip)
        }
        invalidateIntrinsicContentSize()
    }

    func updateHistory(canUndo: Bool, canRedo: Bool, hasAnnotations: Bool) {
        for (index, item) in items.enumerated() {
            guard let button = buttons[index], case let .button(_, _, action) = item else { continue }
            switch action {
            case .undo: button.isEnabled = canUndo
            case .redo: button.isEnabled = canRedo
            case .clearAll: button.isEnabled = hasAnnotations
            default: break
            }
        }
    }

    private func buildButtons() {
        var x = padding
        let y = (stripHeight - buttonSize.height) / 2
        for (index, item) in items.enumerated() {
            switch item {
            case let .button(symbol, tip, action):
                let isPrimary = if case .done = action {
                    true
                } else {
                    false
                }
                let width = isPrimary ? currentPrimaryButtonWidth : buttonSize.width
                let button = NSButton(frame: CGRect(
                    origin: CGPoint(x: x, y: y),
                    size: CGSize(width: width, height: buttonSize.height),
                ))
                button.isBordered = false
                button.wantsLayer = true
                button.layer?.cornerRadius = 7
                if symbol == "A" {
                    button.image = Self.letterImage(symbol)
                } else {
                    button.image = Self.symbolImage(symbol, description: tip)
                }
                if isPrimary {
                    button.attributedTitle = Self.primaryTitle("复制")
                    button.imagePosition = .imageLeading
                    button.imageHugsTitle = true
                    button.cell?.lineBreakMode = .byClipping
                }
                button.contentTintColor = Self.iconTint
                button.toolTip = tip
                button.setAccessibilityLabel(tip)
                button.target = self
                button.action = #selector(buttonClicked(_:))
                button.tag = index
                addSubview(button)
                buttons[index] = button
                x += width + spacing
            case .separator:
                // Quiet hairlines divide the groups without competing
                // with the glyphs or the blue confirmation button.
                let line = NSView(frame: CGRect(
                    x: x + (10 - 1) / 2, y: (stripHeight - 16) / 2,
                    width: 1, height: 16,
                ))
                line.wantsLayer = true
                line.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.12).cgColor
                line.layer?.cornerRadius = 0.5
                addSubview(line)
                x += 10 + spacing
            }
        }
        updateButtonStyles()
        updateHistory(canUndo: false, canRedo: false, hasAnnotations: false)
    }

    /// SF Symbols have different amounts of ink at the same nominal
    /// point size. These small per-glyph corrections keep the row
    /// optically aligned instead of mechanically identical.
    private static func symbolImage(_ name: String, description: String) -> NSImage? {
        let (delta, weight): (CGFloat, NSFont.Weight) = switch name {
        case "pencil", "arrow.up.right": (1, .semibold)
        case "xmark": (-0.5, .semibold)
        case "checkmark", "play": (-3, .semibold)
        case "text.viewfinder": (1, .medium)
        case "checkerboard.rectangle", "pin", "square.and.arrow.down": (0.5, .medium)
        default: name.hasSuffix(".circle") ? (1, .medium) : (0, .medium)
        }
        return NSImage(
            systemSymbolName: name,
            accessibilityDescription: description,
        )?.withSymbolConfiguration(.init(pointSize: 18 + delta, weight: weight))
    }

    private static func primaryTitle(_ title: String) -> NSAttributedString {
        NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
        ])
    }

    /// A hand-drawn Latin "A" in the same optical size/weight as the
    /// SF Symbol glyphs around it. Rendered as a template image so the
    /// button's contentTintColor drives idle/hover/active coloring.
    private static func letterImage(_ text: String) -> NSImage {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 18.5, weight: .semibold),
            .foregroundColor: NSColor.black,
        ]
        let size = text.size(withAttributes: attrs)
        let image = NSImage(size: size, flipped: false) { rect in
            text.draw(at: rect.origin, withAttributes: attrs)
            return true
        }
        image.isTemplate = true
        return image
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for (_, button) in buttons {
            button.trackingAreas.forEach { button.removeTrackingArea($0) }
            button.addTrackingArea(NSTrackingArea(
                rect: button.bounds,
                options: [.mouseEnteredAndExited, .activeInKeyWindow],
                owner: self,
                userInfo: ["button": button],
            ))
        }
    }

    override func mouseEntered(with event: NSEvent) {
        hoveredButton = event.trackingArea?.userInfo?["button"] as? NSButton
        updateButtonStyles()
    }

    override func mouseExited(with _: NSEvent) {
        hoveredButton = nil
        updateButtonStyles()
    }

    @objc private func buttonClicked(_ sender: NSButton) {
        guard sender.tag < items.count, case let .button(_, _, action) = items[sender.tag] else { return }
        if case let .tool(tool) = action {
            setActiveTool(activeTool == tool ? nil : tool)
        }
        onAction?(action)
    }

    func setActiveTool(_ tool: AnnotationTool?) {
        activeTool = tool
        updateButtonStyles()
    }

    private func updateButtonStyles() {
        for (index, button) in buttons {
            guard case let .button(_, _, action) = items[index] else { continue }

            // The single filled button is the primary action. Keeping
            // every other action monoline makes the output hierarchy
            // readable without relying on tooltips.
            button.layer?.borderWidth = 0
            button.layer?.borderColor = nil
            if case .done = action {
                let background = button == hoveredButton
                    ? Self.selectionBlue.blended(withFraction: 0.12, of: .black)
                    : Self.selectionBlue
                button.layer?.backgroundColor = background?.cgColor
                button.contentTintColor = .white
                continue
            }

            var active = false
            if case let .tool(t) = action, t == activeTool {
                active = true
            } else if case .translate = action, translationActive {
                active = true
            }

            if active {
                button.layer?.backgroundColor = Self.selectionBlue.withAlphaComponent(0.13).cgColor
                button.layer?.borderWidth = 1
                button.layer?.borderColor = Self.selectionBlue.withAlphaComponent(0.35).cgColor
                button.contentTintColor = Self.selectionBlue
            } else if button == hoveredButton {
                if case .cancel = action {
                    button.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.09).cgColor
                    button.contentTintColor = .systemRed
                } else {
                    button.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.06).cgColor
                    button.contentTintColor = Self.iconTint
                }
            } else {
                button.layer?.backgroundColor = nil
                if case .cancel = action {
                    button.contentTintColor = Self.secondaryIconTint
                } else {
                    button.contentTintColor = Self.iconTint
                }
            }
        }
    }
}
