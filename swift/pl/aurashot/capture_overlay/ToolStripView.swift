import AppKit

/// Capture tools, history, text utilities and output, in that order.
/// Groups wrap as a unit where possible on narrow displays.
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

    private struct Item {
        let symbol: String
        let tip: String
        let action: Action

        init(_ symbol: String, _ tip: String, _ action: Action) {
            self.symbol = symbol
            self.tip = tip
            self.action = action
        }
    }

    private let groups: [[Item]] = [
        [
            Item("square", "矩形", .tool(.rectangle)),
            Item("circle", "椭圆", .tool(.ellipse)),
            Item("line.diagonal", "直线", .tool(.line)),
            Item("arrow.up.right", "箭头", .tool(.arrow)),
            Item("pencil", "手绘", .tool(.freehand)),
            Item("checkerboard.rectangle", "马赛克", .tool(.mosaic)),
            Item("textformat", "文字", .tool(.text)),
            Item("1.circle", "序号", .tool(.step)),
        ],
        [
            Item("arrow.uturn.backward", "撤销 (⌘Z)", .undo),
            Item("arrow.uturn.forward", "重做 (⇧⌘Z)", .redo),
            Item("trash", "清空标注", .clearAll),
        ],
        [
            Item("rectangle.expand.vertical", "滚动截图", .scrolling),
            Item("translate", "原位翻译 (Y) · 右键画面切换语言", .translate),
            Item("text.viewfinder", "高级文字校对 (OCR)", .ocr),
        ],
        [
            Item("xmark", "取消 (Esc)", .cancel),
            Item("square.and.arrow.down", "保存到文件 (⌘S)", .save),
            Item("pin", "贴图 (⌘P)", .pin),
            Item("checkmark", "复制图片到剪贴板并关闭 (⏎)", .done),
        ],
    ]

    private let buttonSide: CGFloat = 32
    private let padding: CGFloat = 6
    private let spacing: CGFloat = 2
    private let dividerWidth: CGFloat = 10
    private let rowGap: CGFloat = 4
    private var controls: [(item: Item, button: NSButton)] = []
    private var dividers: [NSView] = []
    private var history: (undo: Bool, redo: Bool, clear: Bool)?
    private var hoveredButton: NSButton?
    private let primaryButton = ShotPrimaryButton(frame: .zero)
    private var scrollingConfirmation = false
    private var liveTextConfirmation = false
    private var translationActive = false
    private var translationReady = false

    private var primaryWidth: CGFloat {
        translationReady ? 92 : 66
    }

    override var intrinsicContentSize: NSSize {
        fittingSize(maxWidth: .infinity)
    }

    func fittingSize(maxWidth: CGFloat) -> NSSize {
        let rows = arrangedRows(maxWidth: maxWidth)
        return NSSize(
            width: (rows.map(\.width).max() ?? 0) + 2 * padding,
            height: CGFloat(rows.count) * (buttonSide + rowGap) - rowGap + 2 * padding,
        )
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        ShotTheme.configureOverlay(self)
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel("截图工具栏")
        buildButtons()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Scrolling capture and Live Text temporarily change what the primary
    /// button confirms. Leaving one mode must not erase the other.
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

    func setActiveTool(_ tool: AnnotationTool?) {
        activeTool = tool
        updateButtonStyles()
    }

    func updateHistory(canUndo: Bool, canRedo: Bool, hasAnnotations: Bool) {
        if let history, history == (canUndo, canRedo, hasAnnotations) {
            return
        }
        history = (canUndo, canRedo, hasAnnotations)
        for (item, button) in controls {
            switch item.action {
            case .undo: button.isEnabled = canUndo
            case .redo: button.isEnabled = canRedo
            case .clearAll: button.isEnabled = hasAnnotations
            default: break
            }
        }
        updateButtonStyles()
    }

    private func updatePrimaryButton() {
        let title: String
        let tip: String
        let symbol: String
        if translationReady {
            title = "复制译图"
            tip = "复制翻译图片并关闭 (⏎) · ⇧⏎ 复制译文文本"
            symbol = "checkmark"
        } else if liveTextConfirmation {
            title = "复制"
            tip = "复制所选文字并关闭 (⏎)"
            symbol = "checkmark"
        } else if scrollingConfirmation {
            title = "开始"
            tip = "开始滚动截图 (⏎)"
            symbol = "play"
        } else {
            title = "复制"
            tip = "复制图片到剪贴板并关闭 (⏎)"
            symbol = "checkmark"
        }
        primaryButton.frame.size.width = primaryWidth
        primaryButton.image = ShotTheme.symbol(symbol, label: tip, size: 12, weight: .semibold)
        primaryButton.setLabel(title)
        primaryButton.toolTip = tip
        primaryButton.setAccessibilityLabel(tip)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func buildButtons() {
        for (groupIndex, group) in groups.enumerated() {
            if groupIndex > 0 {
                let divider = ShotSurfaceView(fill: ShotTheme.Overlay.hairline)
                addSubview(divider)
                dividers.append(divider)
            }
            for item in group {
                let button: NSButton
                if case .done = item.action {
                    button = primaryButton
                    button.imagePosition = .imageLeading
                    button.imageHugsTitle = true
                    button.cell?.lineBreakMode = .byClipping
                } else {
                    button = NSButton(frame: .zero)
                    button.title = ""
                    button.isBordered = false
                    button.setButtonType(.momentaryChange)
                    button.imagePosition = .imageOnly
                    button.wantsLayer = true
                    button.layer?.cornerRadius = ShotTheme.controlRadius
                    button.layer?.cornerCurve = .continuous
                    let image = ShotTheme.symbol(item.symbol, label: item.tip, size: 16)
                    button.image = image ?? ShotTheme.symbol("character.bubble", label: item.tip, size: 16)
                    switch item.action {
                    case .tool, .translate: button.setAccessibilityRole(.checkBox)
                    default: break
                    }
                    let area = NSTrackingArea(
                        rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
                        owner: self, userInfo: ["index": controls.count],
                    )
                    button.addTrackingArea(area)
                }
                button.toolTip = item.tip
                button.setAccessibilityLabel(item.tip)
                button.target = self
                button.action = #selector(buttonClicked(_:))
                button.tag = controls.count
                addSubview(button)
                controls.append((item, button))
            }
        }
        updatePrimaryButton()
        updateHistory(canUndo: false, canRedo: false, hasAnnotations: false)
    }

    private enum Slot {
        case button(Int)
        case divider(Int)
    }

    private struct Row {
        var slots: [Slot] = []
        var width: CGFloat = 0

        mutating func append(_ slot: Slot, width: CGFloat, spacing: CGFloat) {
            self.width += (slots.isEmpty ? 0 : spacing) + width
            slots.append(slot)
        }
    }

    private func width(for slot: Slot) -> CGFloat {
        switch slot {
        case let .button(index): controls[index].button === primaryButton ? primaryWidth : buttonSide
        case .divider: dividerWidth
        }
    }

    private func arrangedRows(maxWidth: CGFloat) -> [Row] {
        let available = max(maxWidth - 2 * padding, primaryWidth)
        var rows: [Row] = []
        var row = Row()
        var index = 0
        for (groupIndex, group) in groups.enumerated() {
            let slots = group.indices.map { Slot.button(index + $0) }
            index += group.count
            let groupWidth = slots.map(width(for:)).reduce(0, +) + CGFloat(slots.count - 1) * spacing
            if !row.slots.isEmpty {
                if row.width + dividerWidth + 2 * spacing + groupWidth > available {
                    rows.append(row)
                    row = Row()
                } else {
                    row.append(.divider(groupIndex - 1), width: dividerWidth, spacing: spacing)
                }
            }
            for slot in slots {
                let width = width(for: slot)
                if !row.slots.isEmpty, row.width + spacing + width > available {
                    rows.append(row)
                    row = Row()
                }
                row.append(slot, width: width, spacing: spacing)
            }
        }
        rows.append(row)
        return rows
    }

    override func layout() {
        super.layout()
        let rows = arrangedRows(maxWidth: bounds.width > 0 ? bounds.width : .infinity)
        dividers.forEach { $0.isHidden = true }
        for (rowIndex, row) in rows.enumerated() {
            var x = padding
            let y = CGFloat(rows.count - rowIndex - 1) * (buttonSide + rowGap) + padding
            for slot in row.slots {
                let width = width(for: slot)
                switch slot {
                case let .button(index):
                    controls[index].button.frame = NSRect(x: x, y: y, width: width, height: buttonSide)
                case let .divider(index):
                    let divider = dividers[index]
                    divider.frame = NSRect(x: x + (width - 1) / 2, y: y + 7, width: 1, height: buttonSide - 14)
                    divider.isHidden = false
                }
                x += width + spacing
            }
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func mouseEntered(with event: NSEvent) {
        guard let index = event.trackingArea?.userInfo?["index"] as? Int else { return }
        hoveredButton = controls[index].button
        updateButtonStyles()
    }

    override func mouseExited(with _: NSEvent) {
        hoveredButton = nil
        updateButtonStyles()
    }

    override func mouseDown(with _: NSEvent) {
        // A click between controls must not start a new selection.
    }

    @objc private func buttonClicked(_ sender: NSButton) {
        guard controls.indices.contains(sender.tag) else { return }
        let action = controls[sender.tag].item.action
        if case let .tool(tool) = action {
            setActiveTool(activeTool == tool ? nil : tool)
        }
        onAction?(action)
    }

    private func updateButtonStyles() {
        for (item, button) in controls where button !== primaryButton {
            let active: Bool = switch item.action {
            case let .tool(tool): tool == activeTool
            case .translate: translationActive
            default: false
            }
            switch item.action {
            case .tool, .translate: button.setAccessibilityValue(NSNumber(value: active))
            default: break
            }
            let hovered = button.isEnabled && hoveredButton === button
            let fill = if hovered {
                ShotTheme.Overlay.hover
            } else if active {
                ShotTheme.Overlay.selection
            } else {
                ShotTheme.Overlay.module
            }
            button.layer?.backgroundColor = fill.cgColor
            button.layer?.borderWidth = active ? 1 : 0
            button.layer?.borderColor = active ? ShotTheme.accent.cgColor : nil
            button.contentTintColor = if !button.isEnabled {
                ShotTheme.Overlay.disabled
            } else if active {
                ShotTheme.accent
            } else if case .cancel = item.action, !hovered {
                ShotTheme.Overlay.secondary
            } else {
                ShotTheme.Overlay.ink
            }
        }
    }
}
