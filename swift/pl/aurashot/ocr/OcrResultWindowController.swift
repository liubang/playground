import AppKit

private final class OcrResultPanel: NSPanel {
    var onCopy: (() -> Void)?
    var onSearch: (() -> Void)?

    override var canBecomeKey: Bool {
        true
    }

    override func cancelOperation(_: Any?) {
        close()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command, event.keyCode == 36 || event.keyCode == 76 {
            onCopy?()
            return true
        }
        if modifiers == .command, event.keyCode == 3 {
            onSearch?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Original capture with OCR boxes projected into its aspect-fit rectangle.
/// Pixel boxes use a top-left origin; AppKit drawing and hit-testing use a
/// bottom-left origin, so both conversions stay in this one view.
private final class OcrPreviewView: NSView {
    var image: CGImage? {
        didSet {
            renderedImage = image.map {
                NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height))
            }
            needsDisplay = true
        }
    }

    var blocks: [OcrBlock] = [] {
        didSet { needsDisplay = true }
    }

    var highlightedBlock: Int? {
        didSet { needsDisplay = true }
    }

    var onSelectBlock: ((Int) -> Void)?
    private var renderedImage: NSImage?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.underPageBackgroundColor.cgColor
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private var imageRect: CGRect {
        guard let image, image.width > 0, image.height > 0, bounds.width > 0, bounds.height > 0 else {
            return .null
        }
        let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
        let size = NSSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        return CGRect(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2,
            width: size.width,
            height: size.height,
        )
    }

    private func viewRect(for block: OcrBlock, in destination: CGRect) -> CGRect {
        guard let image else { return .null }
        return CGRect(
            x: destination.minX + block.rect.minX / CGFloat(image.width) * destination.width,
            y: destination.maxY - block.rect.maxY / CGFloat(image.height) * destination.height,
            width: block.rect.width / CGFloat(image.width) * destination.width,
            height: block.rect.height / CGFloat(image.height) * destination.height,
        )
    }

    override func draw(_: NSRect) {
        super.draw(bounds)
        let destination = imageRect
        guard !destination.isNull, let renderedImage else { return }
        renderedImage.draw(in: destination)
        for (index, block) in blocks.enumerated() {
            let rect = viewRect(for: block, in: destination)
            let selected = index == highlightedBlock
            let color = NSColor.controlAccentColor
            color.withAlphaComponent(selected ? 0.24 : 0.08).setFill()
            rect.fill()
            color.withAlphaComponent(selected ? 1 : 0.45).setStroke()
            let path = NSBezierPath(rect: rect)
            path.lineWidth = selected ? 2.5 : 1
            path.stroke()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let destination = imageRect
        guard let image, destination.contains(point) else { return }
        let pixel = CGPoint(
            x: (point.x - destination.minX) / destination.width * CGFloat(image.width),
            y: (destination.maxY - point.y) / destination.height * CGFloat(image.height),
        )
        if let index = blocks.indices.first(where: { blocks[$0].rect.contains(pixel) }) {
            onSelectBlock?(index)
        }
    }
}

/// Editable, searchable OCR output beside the original capture. Results are
/// never copied implicitly: the user can verify and correct them first.
@MainActor
final class OcrResultWindowController: NSObject, NSWindowDelegate, NSSplitViewDelegate, NSTextViewDelegate {
    static let shared = OcrResultWindowController()

    private var window: OcrResultPanel?
    private var previewView: OcrPreviewView?
    private var textView: NSTextView?
    private var splitView: NSSplitView?
    private var statusLabel: NSTextField?
    private var statsLabel: NSTextField?
    private var providerPopup: NSPopUpButton?
    private var spinner: NSProgressIndicator?
    private var copyButton: NSButton?
    private var searchField: NSSearchField?
    private var searchStatsLabel: NSTextField?
    private var topButton: NSButton?
    private var sourceImage: CGImage?
    private var recognitionTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var blockRanges: [NSRange] = []
    private var searchMatches: [NSRange] = []
    private var currentMatchIndex: Int?
    private var adjustingSplit = false

    var isVisible: Bool {
        window?.isVisible ?? false
    }

    var recognizedText: String {
        textView?.string ?? ""
    }

    var visibleBlocks: [OcrBlock] = []
    var searchMatchCount: Int {
        searchMatches.count
    }

    var selectedBlockIndex: Int? {
        previewView?.highlightedBlock
    }

    func editRecognizedText(_ text: String) {
        textView?.string = text
        handleTextEdit()
    }

    func present(image: CGImage, scale _: CGFloat) {
        sourceImage = image
        ensureWindow()
        guard let window else { return }
        previewView?.image = image
        previewView?.blocks = []
        previewView?.highlightedBlock = nil
        providerPopup?.selectItem(at: OcrProvider.allCases.firstIndex(of: Settings.shared.ocrProvider) ?? 0)
        textView?.string = ""
        blockRanges = []
        searchMatches = []
        currentMatchIndex = nil
        updateSearchStatus()
        visibleBlocks = []
        updateStats()
        restoreOrPosition(window)
        if Settings.shared.ocrSplitRatio == nil {
            let aspect = CGFloat(image.width) / max(1, CGFloat(image.height))
            setSplitRatio(aspect > 1.8 ? 0.58 : aspect < 0.55 ? 0.42 : 0.5)
        }
        applyWindowBehavior()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startRecognition(provider: Settings.shared.ocrProvider)
    }

    private func startRecognition(provider: OcrProvider) {
        guard let image = sourceImage else { return }
        recognitionTask?.cancel()
        generation &+= 1
        let generation = generation
        setBusy(true, text: provider == .vision ? "正在使用 Apple Vision 离线识别…" : "正在加载模型并识别（首次较慢）…")
        copyButton?.isEnabled = false
        recognitionTask = Task { [weak self] in
            do {
                let engine: any OcrEngine = provider == .vision ? VisionOcrEngine() : MllmOcrEngine()
                let result = try await engine.recognize(image)
                try Task.checkCancellation()
                await MainActor.run { [weak self] in
                    guard let self, self.generation == generation else { return }
                    apply(result: result, provider: provider)
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.generation == generation else { return }
                    setBusy(false, text: "识别失败：\(error.localizedDescription)", failed: true)
                    copyButton?.isEnabled = false
                }
            }
        }
    }

    private func apply(result: [OcrBlock], provider: OcrProvider) {
        let text = result.map(\.text).joined(separator: "\n")
        textView?.string = text
        visibleBlocks = result
        previewView?.blocks = result
        rebuildBlockRanges()
        setBusy(false, text: text.isEmpty
            ? "\(provider.displayName) · 未识别到文字"
            : "\(provider.displayName) · \(result.count) 个文本块")
        copyButton?.isEnabled = !text.isEmpty
        updateStats()
        updateSearch(selectFirst: false)
        if Settings.shared.ocrSplitRatio == nil, text.count > 4000 {
            setSplitRatio(0.42)
        }
        textView?.scrollToBeginningOfDocument(nil)
    }

    private func rebuildBlockRanges() {
        var location = 0
        blockRanges = visibleBlocks.indices.map { index in
            let length = (visibleBlocks[index].text as NSString).length
            let range = NSRange(location: location, length: length)
            location += length + (index == visibleBlocks.indices.last ? 0 : 1)
            return range
        }
    }

    func selectTextBlock(_ index: Int) {
        guard blockRanges.indices.contains(index), let textView else { return }
        previewView?.highlightedBlock = index
        textView.setSelectedRange(blockRanges[index])
        textView.scrollRangeToVisible(blockRanges[index])
    }

    func textViewDidChangeSelection(_: Notification) {
        guard let textView, !blockRanges.isEmpty else { return }
        let location = textView.selectedRange().location
        previewView?.highlightedBlock = blockRanges.firstIndex {
            NSLocationInRange(location, $0) || location == NSMaxRange($0)
        }
    }

    @discardableResult
    func search(_ query: String) -> Int {
        searchField?.stringValue = query
        updateSearch(selectFirst: true)
        return searchMatches.count
    }

    private func updateSearch(selectFirst: Bool) {
        guard let textView else { return }
        let query = searchField?.stringValue ?? ""
        searchMatches = []
        currentMatchIndex = nil
        if !query.isEmpty {
            let text = textView.string as NSString
            var location = 0
            while location < text.length {
                let range = text.range(
                    of: query,
                    options: [.caseInsensitive, .diacriticInsensitive],
                    range: NSRange(location: location, length: text.length - location),
                )
                guard range.location != NSNotFound else { break }
                searchMatches.append(range)
                location = NSMaxRange(range)
                if range.length == 0 {
                    location += 1
                }
            }
        }
        if selectFirst, !searchMatches.isEmpty {
            currentMatchIndex = 0
            revealCurrentMatch()
        } else {
            updateSearchStatus()
        }
    }

    private func revealCurrentMatch() {
        guard let currentMatchIndex, searchMatches.indices.contains(currentMatchIndex), let textView else { return }
        let range = searchMatches[currentMatchIndex]
        textView.setSelectedRange(range)
        textView.scrollRangeToVisible(range)
        updateSearchStatus()
    }

    private func updateSearchStatus() {
        if searchField?.stringValue.isEmpty ?? true {
            searchStatsLabel?.stringValue = ""
        } else if let currentMatchIndex {
            searchStatsLabel?.stringValue = "\(currentMatchIndex + 1)/\(searchMatches.count)"
        } else {
            searchStatsLabel?.stringValue = "0/\(searchMatches.count)"
        }
    }

    @objc private func searchChanged(_: NSSearchField) {
        updateSearch(selectFirst: true)
    }

    @objc private func nextMatch(_: NSButton) {
        guard !searchMatches.isEmpty else { return }
        currentMatchIndex = ((currentMatchIndex ?? -1) + 1) % searchMatches.count
        revealCurrentMatch()
    }

    @objc private func previousMatch(_: NSButton) {
        guard !searchMatches.isEmpty else { return }
        currentMatchIndex = ((currentMatchIndex ?? 0) - 1 + searchMatches.count) % searchMatches.count
        revealCurrentMatch()
    }

    private func setBusy(_ busy: Bool, text: String, failed: Bool = false) {
        statusLabel?.stringValue = text
        statusLabel?.textColor = failed ? .systemRed : .secondaryLabelColor
        statusLabel?.toolTip = text
        providerPopup?.isEnabled = !busy
        if busy {
            spinner?.startAnimation(nil)
        } else {
            spinner?.stopAnimation(nil)
        }
    }

    private func updateStats() {
        let text = textView?.string ?? ""
        let lines = text.isEmpty ? 0 : text.components(separatedBy: .newlines).count
        statsLabel?.stringValue = "\(lines) 行 · \(text.count) 字"
    }

    private func handleTextEdit() {
        updateStats()
        copyButton?.isEnabled = !(textView?.string.isEmpty ?? true)
        blockRanges = []
        previewView?.highlightedBlock = nil
        updateSearch(selectFirst: false)
    }

    func textDidChange(_: Notification) {
        handleTextEdit()
    }

    func windowWillClose(_: Notification) {
        persistWindowFrame()
        recognitionTask?.cancel()
        recognitionTask = nil
        generation &+= 1
        sourceImage = nil
        visibleBlocks = []
        blockRanges = []
        previewView?.image = nil
        previewView?.blocks = []
        textView?.string = ""
    }

    func windowDidMove(_: Notification) {
        persistWindowFrame()
    }

    func windowDidResize(_: Notification) {
        persistWindowFrame()
    }

    private func persistWindowFrame() {
        guard let window else { return }
        Settings.shared.ocrWindowFrame = NSStringFromRect(window.frame)
    }

    @objc private func providerChanged(_ sender: NSPopUpButton) {
        guard OcrProvider.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
        let provider = OcrProvider.allCases[sender.indexOfSelectedItem]
        Settings.shared.ocrProvider = provider
        startRecognition(provider: provider)
    }

    @objc private func topChanged(_ sender: NSButton) {
        Settings.shared.ocrAlwaysOnTop = sender.state == .on
        applyWindowBehavior()
        window?.orderFrontRegardless()
    }

    private func applyWindowBehavior() {
        guard let window else { return }
        let floating = Settings.shared.ocrAlwaysOnTop
        topButton?.state = floating ? .on : .off
        window.level = floating ? .floating : .normal
        window.collectionBehavior = floating ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.fullScreenAuxiliary]
    }

    @objc func copyText() {
        guard let textView, !textView.string.isEmpty else { return }
        let range = textView.selectedRange()
        let text = range.length > 0 ? (textView.string as NSString).substring(with: range) : textView.string
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        statusLabel?.stringValue = "已复制\(range.length > 0 ? "选中文本" : "全文")（\(text.count) 字）"
        statusLabel?.textColor = .systemGreen
    }

    private func ensureWindow() {
        guard window == nil else { return }
        let panel = OcrResultPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 640),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false,
        )
        panel.title = "截图识字"
        panel.backgroundColor = .windowBackgroundColor
        panel.minSize = NSSize(width: 800, height: 500)
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.onCopy = { [weak self] in self?.copyText() }
        panel.onSearch = { [weak self] in
            guard let self, let searchField else { return }
            window?.makeFirstResponder(searchField)
            searchField.selectText(nil)
        }

        let title = NSTextField(labelWithString: "识别结果")
        title.font = .boldSystemFont(ofSize: 15)
        let status = NSTextField(labelWithString: "")
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        statusLabel = status
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        self.spinner = spinner

        let popup = NSPopUpButton(title: "", target: self, action: #selector(providerChanged(_:)))
        popup.addItems(withTitles: OcrProvider.allCases.map(\.displayName))
        providerPopup = popup
        let top = NSButton(checkboxWithTitle: "置顶", target: self, action: #selector(topChanged(_:)))
        top.font = .systemFont(ofSize: 12)
        topButton = top
        let topLine = NSStackView(views: [title, status, spinner, NSView(), top, popup])
        topLine.orientation = .horizontal
        topLine.alignment = .centerY
        topLine.distribution = .fill
        topLine.spacing = 10
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let preview = OcrPreviewView()
        preview.onSelectBlock = { [weak self] index in self?.selectTextBlock(index) }
        previewView = preview
        let imagePane = labeledPane(title: "原图（点击文本框定位）", body: preview)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .lineBorder
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = NSColor.separatorColor.cgColor
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        let text = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        text.minSize = NSSize(width: 0, height: 0)
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.textContainerInset = NSSize(width: 8, height: 10)
        text.font = .systemFont(ofSize: 14)
        text.isRichText = false
        text.drawsBackground = false
        text.allowsUndo = true
        text.delegate = self
        scroll.documentView = text
        textView = text
        let textPane = labeledPane(title: "可编辑文本", body: scroll)

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.delegate = self
        split.addSubview(imagePane)
        split.addSubview(textPane)
        splitView = split

        let stats = NSTextField(labelWithString: "0 行 · 0 字")
        stats.font = .systemFont(ofSize: 11)
        stats.textColor = .secondaryLabelColor
        statsLabel = stats
        let searchStats = NSTextField(labelWithString: "")
        searchStats.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        searchStats.textColor = .secondaryLabelColor
        searchStatsLabel = searchStats
        let search = NSSearchField()
        search.placeholderString = "搜索文本（⌘F）"
        search.target = self
        search.action = #selector(searchChanged(_:))
        search.translatesAutoresizingMaskIntoConstraints = false
        search.widthAnchor.constraint(equalToConstant: 180).isActive = true
        searchField = search
        let previous = NSButton(title: "↑", target: self, action: #selector(previousMatch(_:)))
        previous.toolTip = "上一个匹配"
        let next = NSButton(title: "↓", target: self, action: #selector(nextMatch(_:)))
        next.toolTip = "下一个匹配"
        let copy = NSButton(title: "复制文本", target: self, action: #selector(copyText))
        copy.bezelStyle = .rounded
        copy.font = .systemFont(ofSize: 13, weight: .semibold)
        copy.toolTip = "⌘↩ 复制 · Esc 关闭"
        copyButton = copy
        let bottom = NSStackView(views: [stats, NSView(), searchStats, search, previous, next, copy])
        bottom.orientation = .horizontal
        bottom.alignment = .centerY
        bottom.distribution = .fill
        bottom.spacing = 8

        let content = NSView()
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        for view in [topLine, split, bottom] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            topLine.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            topLine.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            topLine.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            topLine.heightAnchor.constraint(equalToConstant: 28),

            split.topAnchor.constraint(equalTo: topLine.bottomAnchor, constant: 14),
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            split.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -14),

            bottom.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            bottom.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            bottom.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            bottom.heightAnchor.constraint(equalToConstant: 28),
        ])
        panel.contentView = content
        window = panel
        applyWindowBehavior()
        content.layoutSubtreeIfNeeded()
        setSplitRatio(Settings.shared.ocrSplitRatio ?? 0.5)
    }

    private func labeledPane(title: String, body: NSView) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        let container = NSView()
        for view in [label, body] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: container.topAnchor),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            body.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 6),
            body.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            body.heightAnchor.constraint(greaterThanOrEqualToConstant: 280),
        ])
        return container
    }

    private func setSplitRatio(_ ratio: Double) {
        guard let splitView else { return }
        adjustingSplit = true
        let available = splitView.bounds.width - splitView.dividerThickness
        splitView.setPosition(max(260, available * ratio), ofDividerAt: 0)
        adjustingSplit = false
    }

    func splitViewDidResizeSubviews(_: Notification) {
        guard !adjustingSplit, let splitView else { return }
        let available = splitView.bounds.width - splitView.dividerThickness
        guard available > 0, let left = splitView.subviews.first else { return }
        Settings.shared.ocrSplitRatio = min(0.8, max(0.2, left.frame.width / available))
    }

    func splitView(
        _: NSSplitView,
        constrainMinCoordinate proposedMinimum: CGFloat,
        ofSubviewAt _: Int,
    ) -> CGFloat {
        max(260, proposedMinimum)
    }

    func splitView(
        _ splitView: NSSplitView,
        constrainMaxCoordinate proposedMaximum: CGFloat,
        ofSubviewAt _: Int,
    ) -> CGFloat {
        min(splitView.bounds.width - 260 - splitView.dividerThickness, proposedMaximum)
    }

    private func restoreOrPosition(_ window: NSWindow) {
        if let saved = Settings.shared.ocrWindowFrame {
            let frame = NSRectFromString(saved)
            if frame.width >= 800, frame.height >= 500,
               NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) })
            {
                window.setFrame(frame, display: true)
                return
            }
        }
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) else {
            window.center()
            return
        }
        let size = NSSize(
            width: min(1080, screen.visibleFrame.width - 60),
            height: min(640, screen.visibleFrame.height - 60),
        )
        window.setFrame(NSRect(
            x: screen.visibleFrame.midX - size.width / 2,
            y: screen.visibleFrame.midY - size.height / 2,
            width: size.width,
            height: size.height,
        ), display: true)
    }
}
