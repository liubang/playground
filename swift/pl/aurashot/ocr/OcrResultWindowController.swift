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

enum OcrPreviewZoomMode: Int, CaseIterable {
    case fitWindow
    case fitWidth
    case actualSize
    case custom

    var title: String {
        switch self {
        case .fitWindow: "适应窗口"
        case .fitWidth: "适应宽度"
        case .actualSize: "100%"
        case .custom: "自定义"
        }
    }
}

/// Scrollable original capture. The document is sized in view points while
/// OCR blocks stay in image pixels, so every zoom mode shares one transform.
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
        didSet {
            liveTextSelection = nil
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }

    var highlightedBlock: Int? {
        didSet { needsDisplay = true }
    }

    var liveTextSelection: OcrLiveTextSelection? {
        didSet { needsDisplay = true }
    }

    var mode: OcrPreviewZoomMode = .fitWindow
    private(set) var displayScale: CGFloat = 1
    var onSelectBlock: ((Int) -> Void)?
    var onZoomBlock: ((Int) -> Void)?
    var onLiveTextSelection: ((OcrLiveTextSelection) -> Void)?
    var onZoomChanged: (() -> Void)?

    private var renderedImage: NSImage?
    private var liveTextAnchor: CGPoint?
    private var liveTextAnchorBlock = 0
    private var liveTextDidDrag = false
    private var viewportSize = CGSize.zero
    private var customScale: CGFloat = 1

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.underPageBackgroundColor.cgColor
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private(set) var imageRect: CGRect = .null

    var contentSize: CGSize {
        frame.size
    }

    func updateViewport(_ size: CGSize) {
        viewportSize = size
        relayout()
    }

    func setMode(_ mode: OcrPreviewZoomMode) {
        if mode == .custom {
            customScale = displayScale
        }
        self.mode = mode
        relayout()
    }

    func magnify(by factor: CGFloat) {
        customScale = min(4, max(0.02, displayScale * factor))
        mode = .custom
        relayout()
        onZoomChanged?()
    }

    private func relayout() {
        guard let image, image.width > 0, image.height > 0 else {
            imageRect = .null
            frame.size = viewportSize
            return
        }
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        switch mode {
        case .fitWindow:
            displayScale = min(viewportSize.width / width, viewportSize.height / height)
        case .fitWidth:
            displayScale = viewportSize.width / width
        case .actualSize:
            displayScale = 1
        case .custom:
            displayScale = customScale
        }
        displayScale = min(4, max(0.02, displayScale))
        let scaled = CGSize(width: width * displayScale, height: height * displayScale)
        frame.size = CGSize(
            width: max(viewportSize.width, scaled.width),
            height: max(viewportSize.height, scaled.height),
        )
        imageRect = CGRect(
            x: (frame.width - scaled.width) / 2,
            y: (frame.height - scaled.height) / 2,
            width: scaled.width,
            height: scaled.height,
        )
        needsDisplay = true
    }

    func rectForBlock(_ index: Int) -> CGRect {
        guard let image, blocks.indices.contains(index), !imageRect.isNull else { return .null }
        let block = blocks[index]
        return CGRect(
            x: imageRect.minX + block.rect.minX / CGFloat(image.width) * imageRect.width,
            y: imageRect.maxY - block.rect.maxY / CGFloat(image.height) * imageRect.height,
            width: block.rect.width / CGFloat(image.width) * imageRect.width,
            height: block.rect.height / CGFloat(image.height) * imageRect.height,
        )
    }

    func revealBlock(_ index: Int, magnify: Bool = false) {
        if magnify {
            customScale = max(1, displayScale)
            mode = .custom
            relayout()
        }
        let rect = rectForBlock(index)
        guard !rect.isNull else { return }
        enclosingScrollView?.layoutSubtreeIfNeeded()
        scrollToVisible(rect.insetBy(dx: -24, dy: -24))
    }

    func scrollToBeginning() {
        guard let scrollView = enclosingScrollView else { return }
        let clipView = scrollView.contentView
        let origin = NSPoint(x: 0, y: max(0, frame.height - clipView.bounds.height))
        clipView.scroll(to: origin)
        scrollView.reflectScrolledClipView(clipView)
    }

    override func draw(_: NSRect) {
        super.draw(bounds)
        guard !imageRect.isNull, let renderedImage else { return }
        renderedImage.draw(in: imageRect)
        let liveBlocks = Dictionary(
            uniqueKeysWithValues: (liveTextSelection?.blocks ?? []).map { ($0.index, $0.range) },
        )
        for (index, _) in blocks.enumerated() {
            let color = NSColor.controlAccentColor
            if let liveRange = liveBlocks[index] {
                for rect in liveTextRects(index: index, range: liveRange) {
                    color.withAlphaComponent(0.32).setFill()
                    rect.fill()
                    color.withAlphaComponent(0.95).setStroke()
                    let path = NSBezierPath(rect: rect)
                    path.lineWidth = 1.5
                    path.stroke()
                }
                continue
            }
            let rect = rectForBlock(index)
            let selected = index == highlightedBlock
            color.withAlphaComponent(selected ? 0.24 : 0.08).setFill()
            rect.fill()
            color.withAlphaComponent(selected ? 1 : 0.45).setStroke()
            let path = NSBezierPath(rect: rect)
            path.lineWidth = selected ? 2.5 : 1
            path.stroke()
        }
    }

    private func liveTextRects(index: Int, range: NSRange) -> [CGRect] {
        guard blocks.indices.contains(index) else { return [] }
        let blockRect = rectForBlock(index)
        let lineRanges = OcrTextMapper.lineRanges(for: blocks[index].text)
        guard !blockRect.isNull, !lineRanges.isEmpty else { return [] }
        let lineHeight = blockRect.height / CGFloat(lineRanges.count)
        return lineRanges.enumerated().compactMap { lineIndex, lineRange in
            let start = max(range.location, lineRange.location)
            let end = min(NSMaxRange(range), NSMaxRange(lineRange))
            guard end > start, lineRange.length > 0 else { return nil }
            let startRatio = CGFloat(start - lineRange.location) / CGFloat(lineRange.length)
            let endRatio = CGFloat(end - lineRange.location) / CGFloat(lineRange.length)
            return CGRect(
                x: blockRect.minX + blockRect.width * startRatio,
                y: blockRect.maxY - CGFloat(lineIndex + 1) * lineHeight,
                width: max(1, blockRect.width * (endRatio - startRatio)),
                height: lineHeight,
            )
        }
    }

    private func imagePoint(for event: NSEvent) -> CGPoint? {
        guard let image, imageRect.width > 0, imageRect.height > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        return CGPoint(
            x: (point.x - imageRect.minX) / imageRect.width * CGFloat(image.width),
            y: (imageRect.maxY - point.y) / imageRect.height * CGFloat(image.height),
        )
    }

    override func mouseDown(with event: NSEvent) {
        guard let pixel = imagePoint(for: event),
              let index = OcrTextMapper.blockIndex(at: pixel, in: blocks)
        else { return }
        liveTextAnchor = nil
        liveTextDidDrag = false
        if event.clickCount == 2 {
            onZoomBlock?(index)
            return
        }
        liveTextAnchor = pixel
        liveTextAnchorBlock = index
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor = liveTextAnchor, imagePoint(for: event) != nil else { return }
        autoscroll(with: event)
        guard let scrolledPixel = imagePoint(for: event) else { return }
        let distance = hypot(scrolledPixel.x - anchor.x, scrolledPixel.y - anchor.y) * displayScale
        if !liveTextDidDrag, distance < 2 {
            return
        }
        liveTextDidDrag = true
        updateLiveText(from: anchor, to: scrolledPixel)
    }

    override func mouseUp(with event: NSEvent) {
        guard let anchor = liveTextAnchor else { return }
        if liveTextDidDrag, let pixel = imagePoint(for: event) {
            updateLiveText(from: anchor, to: pixel)
        } else {
            onSelectBlock?(liveTextAnchorBlock)
        }
        liveTextAnchor = nil
        liveTextDidDrag = false
    }

    private func updateLiveText(from start: CGPoint, to end: CGPoint) {
        let ranges = OcrTextMapper.layout(for: blocks).ranges
        guard let selection = OcrTextMapper.liveTextSelection(
            blocks: blocks, ranges: ranges, start: start, end: end,
        ) else { return }
        liveTextSelection = selection
        onLiveTextSelection?(selection)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        for index in blocks.indices {
            let rect = rectForBlock(index)
            if !rect.isNull {
                addCursorRect(rect, cursor: .iBeam)
            }
        }
    }

    override func magnify(with event: NSEvent) {
        magnify(by: 1 + event.magnification)
    }
}

/// Editable, searchable OCR output beside the original capture. Results are
/// never copied implicitly: the user can verify and correct them first.
@MainActor
final class OcrResultWindowController: NSObject, NSWindowDelegate, NSSplitViewDelegate, NSTextViewDelegate {
    static let shared = OcrResultWindowController()

    private var window: OcrResultPanel?
    private var previewView: OcrPreviewView?
    private var previewScrollView: NSScrollView?
    private var textView: NSTextView?
    private var splitView: NSSplitView?
    private var statusLabel: NSTextField?
    private var statsLabel: NSTextField?
    private var providerPopup: NSPopUpButton?
    private var taskPopup: NSPopUpButton?
    private var zoomPopup: NSPopUpButton?
    private var spinner: NSProgressIndicator?
    private var copyButton: NSButton?
    private var searchField: NSSearchField?
    private var searchStatsLabel: NSTextField?
    private var topButton: NSButton?
    private var sourceImage: CGImage?
    private var currentTask: OcrTask = .automatic
    /// The concrete result kind in automatic mode; currentTask remains
    /// `.automatic` so the user's mode selection is not silently rewritten.
    private var resolvedTask: OcrTask = .text
    private var recognitionTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var blockRanges: [NSRange] = []
    private var mappedText = ""
    private var isNormalizingText = false
    private var isApplyingPreviewSelection = false
    private var searchMatches: [NSRange] = []
    private var currentMatchIndex: Int?
    private var adjustingSplit = false

    var isVisible: Bool {
        window?.isVisible ?? false
    }

    var recognizedText: String {
        textView?.string ?? ""
    }

    var selectedRecognizedText: String {
        guard let textView else { return "" }
        return NSString(string: textView.string).substring(with: textView.selectedRange())
    }

    var visibleBlocks: [OcrBlock] = []
    var searchMatchCount: Int {
        searchMatches.count
    }

    var selectedBlockIndex: Int? {
        previewView?.highlightedBlock
    }

    var previewMode: OcrPreviewZoomMode {
        previewView?.mode ?? .fitWindow
    }

    var previewScale: CGFloat {
        previewView?.displayScale ?? 1
    }

    var previewContentSize: CGSize {
        previewView?.contentSize ?? .zero
    }

    var previewVisibleRect: CGRect {
        previewView?.visibleRect ?? .null
    }

    var previewDocumentView: NSView? {
        previewView
    }

    func previewRectForBlock(_ index: Int) -> CGRect {
        previewView?.rectForBlock(index) ?? .null
    }

    func setPreviewZoom(_ mode: OcrPreviewZoomMode) {
        previewView?.setMode(mode)
        zoomPopup?.selectItem(at: mode.rawValue)
    }

    func editRecognizedText(_ text: String) {
        textView?.string = text
        handleTextEdit()
    }

    func present(image: CGImage, scale _: CGFloat) {
        sourceImage = image
        currentTask = Settings.shared.ocrTask
        resolvedTask = currentTask
        if currentTask.requiresMllm, Settings.shared.ocrProvider != .mllm {
            Settings.shared.ocrProvider = .mllm
        }
        ensureWindow()
        guard let window else { return }
        previewView?.image = image
        previewView?.blocks = []
        previewView?.highlightedBlock = nil
        mappedText = ""
        providerPopup?.selectItem(at: OcrProvider.allCases.firstIndex(of: Settings.shared.ocrProvider) ?? 0)
        taskPopup?.selectItem(at: OcrTask.allCases.firstIndex(of: currentTask) ?? 0)
        copyButton?.title = "复制 \(currentTask.outputName)"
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
        window.layoutIfNeeded()
        if let previewScrollView {
            previewView?.updateViewport(previewScrollView.contentSize)
        }
        setPreviewZoom(image.height > image.width * 3 / 2 ? .fitWidth : .fitWindow)
        previewView?.scrollToBeginning()
        startRecognition(provider: Settings.shared.ocrProvider, task: currentTask)
    }

    private func startRecognition(provider: OcrProvider, task: OcrTask) {
        guard let image = sourceImage else { return }
        recognitionTask?.cancel()
        generation &+= 1
        let generation = generation
        setBusy(true, text: provider == .vision ? "正在使用 Apple Vision 离线识别…" : task.busyMessage)
        copyButton?.isEnabled = false
        recognitionTask = Task { [weak self] in
            do {
                let result: [OcrBlock] = if provider == .vision {
                    try await VisionOcrEngine().recognize(image)
                } else {
                    try await MllmOcrEngine().recognize(image, task: task)
                }
                try Task.checkCancellation()
                await MainActor.run { [weak self] in
                    guard let self, self.generation == generation else { return }
                    apply(result: result, provider: provider, task: task)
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

    private func apply(result: [OcrBlock], provider: OcrProvider, task: OcrTask) {
        let layout = OcrTextMapper.layout(for: result)
        let text = layout.text
        if task == .automatic {
            if result.count == 1 {
                switch result[0].kind {
                case .table: resolvedTask = .table
                case .formula: resolvedTask = .formula
                case .text, .title, .figure: resolvedTask = .text
                }
            } else {
                resolvedTask = .text
            }
        } else {
            resolvedTask = task
        }
        let taskDescription = task == .automatic
            ? "\(task.displayName) · \(resolvedTask.displayName)"
            : task.displayName
        mappedText = text
        textView?.string = text
        visibleBlocks = result
        previewView?.blocks = result
        rebuildBlockRanges()
        setBusy(false, text: text.isEmpty
            ? "\(provider.displayName) · 未识别到内容"
            : "\(provider.displayName) · \(taskDescription) · \(result.count) 个内容块")
        copyButton?.isEnabled = !text.isEmpty
        copyButton?.title = "复制 \(resolvedTask.outputName)"
        updateStats()
        updateSearch(selectFirst: false)
        if Settings.shared.ocrSplitRatio == nil, text.count > 4000 {
            setSplitRatio(0.42)
        }
        textView?.scrollToBeginningOfDocument(nil)
        if !result.isEmpty {
            previewView?.revealBlock(0)
        }
    }

    private func rebuildBlockRanges() {
        blockRanges = OcrTextMapper.layout(for: visibleBlocks).ranges
    }

    func selectTextBlock(_ index: Int, magnifyPreview: Bool = false) {
        guard blockRanges.indices.contains(index), let textView else { return }
        previewView?.liveTextSelection = nil
        previewView?.highlightedBlock = index
        isApplyingPreviewSelection = true
        textView.setSelectedRange(blockRanges[index])
        isApplyingPreviewSelection = false
        textView.scrollRangeToVisible(blockRanges[index])
        previewView?.revealBlock(index, magnify: magnifyPreview)
        if magnifyPreview {
            zoomPopup?.selectItem(at: OcrPreviewZoomMode.custom.rawValue)
        }
    }

    private func selectLiveText(_ selection: OcrLiveTextSelection) {
        guard let textView, visibleBlocks.count == blockRanges.count,
              selection.textRange.location >= 0,
              NSMaxRange(selection.textRange) <= (textView.string as NSString).length
        else { return }
        isApplyingPreviewSelection = true
        textView.setSelectedRange(selection.textRange)
        isApplyingPreviewSelection = false
        textView.scrollRangeToVisible(selection.textRange)
        previewView?.highlightedBlock = selection.blocks.first?.index
    }

    func textViewDidChangeSelection(_: Notification) {
        guard !isApplyingPreviewSelection, let textView, !blockRanges.isEmpty else { return }
        previewView?.liveTextSelection = nil
        let location = textView.selectedRange().location
        let index = blockRanges.firstIndex {
            NSLocationInRange(location, $0) || location == NSMaxRange($0)
        }
        previewView?.highlightedBlock = index
        if let index {
            previewView?.revealBlock(index)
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
        taskPopup?.isEnabled = !busy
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
        guard !isNormalizingText else { return }
        let rawText = textView?.string ?? ""
        let newText = OcrTextMapper.normalizeLineEndings(rawText)
        if rawText != newText {
            isNormalizingText = true
            textView?.string = newText
            isNormalizingText = false
        }
        if !visibleBlocks.isEmpty, visibleBlocks.count == blockRanges.count {
            let mapping = OcrTextMapper.remap(
                blocks: visibleBlocks,
                ranges: blockRanges,
                oldText: mappedText,
                newText: newText,
            )
            visibleBlocks = mapping.blocks
            blockRanges = mapping.ranges
            previewView?.blocks = mapping.blocks
        } else {
            blockRanges = []
        }
        mappedText = newText
        updateStats()
        copyButton?.isEnabled = !newText.isEmpty
        previewView?.highlightedBlock = nil
        previewView?.liveTextSelection = nil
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
        mappedText = ""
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
        if provider == .vision, currentTask.requiresMllm {
            currentTask = .text
            resolvedTask = .text
            Settings.shared.ocrTask = .text
            taskPopup?.selectItem(at: OcrTask.allCases.firstIndex(of: .text) ?? 0)
        }
        Settings.shared.ocrProvider = provider
        startRecognition(provider: provider, task: currentTask)
    }

    @objc private func taskChanged(_ sender: NSPopUpButton) {
        guard OcrTask.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
        currentTask = OcrTask.allCases[sender.indexOfSelectedItem]
        resolvedTask = currentTask
        Settings.shared.ocrTask = currentTask
        if currentTask.requiresMllm {
            Settings.shared.ocrProvider = .mllm
            providerPopup?.selectItem(at: OcrProvider.allCases.firstIndex(of: .mllm) ?? 0)
        }
        startRecognition(provider: Settings.shared.ocrProvider, task: currentTask)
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
        statusLabel?.stringValue = "已复制\(range.length > 0 ? "选中内容" : resolvedTask.outputName)（\(text.count) 字）"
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

        let taskMenu = NSPopUpButton(title: "", target: self, action: #selector(taskChanged(_:)))
        taskMenu.addItems(withTitles: OcrTask.allCases.map(\.displayName))
        taskMenu.toolTip = "自动判断普通文本、表格和公式；也可以手动指定类型"
        taskPopup = taskMenu
        let popup = NSPopUpButton(title: "", target: self, action: #selector(providerChanged(_:)))
        popup.addItems(withTitles: OcrProvider.allCases.map(\.displayName))
        providerPopup = popup
        let zoom = NSPopUpButton(title: "", target: self, action: #selector(zoomChanged(_:)))
        zoom.addItems(withTitles: OcrPreviewZoomMode.allCases.map(\.title))
        zoom.toolTip = "原图缩放；双击文本框可放大"
        zoomPopup = zoom
        let top = NSButton(checkboxWithTitle: "置顶", target: self, action: #selector(topChanged(_:)))
        top.font = .systemFont(ofSize: 12)
        topButton = top
        let topLine = NSStackView(views: [title, status, spinner, NSView(), zoom, top, taskMenu, popup])
        topLine.orientation = .horizontal
        topLine.alignment = .centerY
        topLine.distribution = .fill
        topLine.spacing = 10
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let preview = OcrPreviewView()
        preview.onSelectBlock = { [weak self] index in self?.selectTextBlock(index) }
        preview.onZoomBlock = { [weak self] index in self?.selectTextBlock(index, magnifyPreview: true) }
        preview.onLiveTextSelection = { [weak self] selection in self?.selectLiveText(selection) }
        preview.onZoomChanged = { [weak self] in
            self?.zoomPopup?.selectItem(at: OcrPreviewZoomMode.custom.rawValue)
        }
        previewView = preview
        let imageScroll = NSScrollView()
        imageScroll.hasVerticalScroller = true
        imageScroll.hasHorizontalScroller = true
        imageScroll.autohidesScrollers = true
        imageScroll.borderType = .noBorder
        imageScroll.drawsBackground = true
        imageScroll.backgroundColor = .underPageBackgroundColor
        imageScroll.contentView.postsBoundsChangedNotifications = true
        imageScroll.documentView = preview
        previewScrollView = imageScroll
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(previewViewportChanged(_:)),
            name: NSView.boundsDidChangeNotification,
            object: imageScroll.contentView,
        )
        let imagePane = labeledPane(title: "原图（划选文字 · 点击定位 · 双击放大 · 双指缩放）", body: imageScroll)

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
        let textPane = labeledPane(title: "可编辑结果（文本 / Markdown / LaTeX）", body: scroll)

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
        let copy = NSButton(title: "复制 \(currentTask.outputName)", target: self, action: #selector(copyText))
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
        preview.updateViewport(imageScroll.contentSize)
    }

    @objc private func zoomChanged(_ sender: NSPopUpButton) {
        guard let mode = OcrPreviewZoomMode(rawValue: sender.indexOfSelectedItem) else { return }
        previewView?.setMode(mode)
    }

    @objc private func previewViewportChanged(_: Notification) {
        guard let previewScrollView else { return }
        previewView?.updateViewport(previewScrollView.contentSize)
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
