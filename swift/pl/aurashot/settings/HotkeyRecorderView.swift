import AppKit

/// Click or press Space to record a modified shortcut. Esc cancels.
/// This is not a text field: it must receive keys before they reach the IME.
final class HotkeyRecorderView: NSView {
    private typealias Theme = ShotTheme.Preferences
    private var hoverArea: NSTrackingArea?
    private var isHovered = false {
        didSet { needsDisplay = true }
    }

    var combo: KeyCombo {
        didSet {
            updateAccessibilityValue()
            needsDisplay = true
        }
    }

    var onChange: ((KeyCombo) -> Void)?

    private var recording = false {
        didSet {
            updateAccessibilityValue()
            needsDisplay = true
        }
    }

    init(combo: KeyCombo) {
        self.combo = combo
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 144).isActive = true
        heightAnchor.constraint(equalToConstant: 32).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityHelp("点按或按空格开始录制，按下含修饰键的组合，或按 Esc 取消。")
        updateAccessibilityValue()
        focusRingType = .exterior
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var acceptsFirstResponder: Bool {
        true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            cancelRecording()
        }
    }

    private func updateAccessibilityValue() {
        setAccessibilityValue(recording ? "正在录制" : combo.display)
        toolTip = recording ? "按下含修饰键的组合，或按 Esc 取消" : "\(combo.display) · 点按修改"
    }

    override func mouseDown(with _: NSEvent) {
        _ = startRecording()
    }

    override func accessibilityPerformPress() -> Bool {
        startRecording()
    }

    private func startRecording() -> Bool {
        guard let window, window.makeFirstResponder(self) else { return false }
        guard !recording else { return true }
        recording = true
        // Otherwise the old global combo fires a screenshot instead of
        // being captured by the recorder.
        HotKeyManager.shared.suspend()
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard recording else {
            if event.charactersIgnoringModifiers == " " {
                _ = startRecording()
            } else {
                super.keyDown(with: event)
            }
            return
        }
        if event.keyCode == Carbon.KeyCode.escape {
            cancelRecording()
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let mask = KeyCombo.carbonModifiers(from: flags)
        guard mask != 0, let characters = event.charactersIgnoringModifiers, !characters.isEmpty else {
            NSSound.beep()
            return
        }
        var newCombo = KeyCombo(
            keyCode: UInt32(event.keyCode),
            carbonModifiers: mask,
            display: KeyCombo.displayString(carbonModifiers: mask, keyCharacter: characters),
        )
        newCombo.display = newCombo.display.trimmingCharacters(in: .whitespaces)
        // Resume before the change handler registers the new combination.
        cancelRecording()
        combo = newCombo
        onChange?(newCombo)
    }

    override func flagsChanged(with event: NSEvent) {
        if !recording {
            super.flagsChanged(with: event)
        }
    }

    func cancelRecording() {
        guard recording else { return }
        recording = false
        HotKeyManager.shared.resume()
    }

    override func resignFirstResponder() -> Bool {
        cancelRecording()
        return super.resignFirstResponder()
    }

    override var focusRingMaskBounds: NSRect {
        bounds
    }

    override func drawFocusRingMask() {
        bezel.fill()
    }

    private var bezel: NSBezierPath {
        let radius = Theme.controlRadius
        return NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
    }

    override func draw(_: NSRect) {
        let path = bezel
        let fill = if recording {
            Theme.selection
        } else if isHovered {
            Theme.hover
        } else {
            Theme.surface
        }
        fill.setFill()
        path.fill()
        (recording ? Theme.accent : Theme.controlEdge).setStroke()
        path.lineWidth = 1
        path.stroke()

        if recording {
            NSAttributedString(string: "按下新快捷键…", attributes: [
                .font: ShotTheme.caption, .foregroundColor: Theme.ink,
            ]).drawCentered(in: bounds)
        } else {
            drawKeycaps()
        }
    }

    private func drawKeycaps() {
        // Only split leading modifier glyphs. A persisted key label can
        // include multiple graphemes; keep that part together, not one cap per character.
        let modifiers = combo.display.prefix(while: { "⌃⌥⇧⌘".contains($0) })
        let key = String(combo.display.dropFirst(modifiers.count))
        let labels = key.isEmpty ? [combo.display.isEmpty ? "—" : combo.display] : modifiers.map(String.init) + [key]
        let caps = labels.map { label in
            NSAttributedString(string: label, attributes: [.font: ShotTheme.action, .foregroundColor: Theme.ink])
        }
        let gap: CGFloat = 3
        let widths = caps.map { max(19, ceil($0.size().width) + 6) }
        let available = bounds.insetBy(dx: 7, dy: 0)
        let total = widths.reduce(0, +) + gap * CGFloat(caps.count - 1)
        guard total <= available.width else {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byTruncatingMiddle
            NSAttributedString(string: combo.display, attributes: [
                .font: ShotTheme.caption, .foregroundColor: Theme.ink, .paragraphStyle: paragraph,
            ]).drawCentered(in: available)
            return
        }
        var x = round(bounds.midX - total / 2)
        for (cap, width) in zip(caps, widths) {
            let rect = CGRect(x: x, y: bounds.midY - 10, width: width, height: 20)
            let radius = Theme.keyRadius
            let fill = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
            Theme.key.setFill()
            fill.fill()
            Theme.keyEdge.setStroke()
            fill.lineWidth = 1
            fill.stroke()
            cap.drawCentered(in: rect)
            x += width + gap
        }
    }
}

private extension NSAttributedString {
    func drawCentered(in rect: CGRect) {
        let width = min(ceil(size().width), rect.width)
        let height = ceil(size().height)
        draw(in: CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height))
    }
}
