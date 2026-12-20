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
final class OcrPreviewView: NSView {
    var image: CGImage? {
        didSet {
            renderedImage = image.map {
                NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height))
            }
            needsDisplay = true
        }
    }

    private var blocks: [OcrBlock] = []
    private var blockRanges: [NSRange] = []
    private var liveTextRange: NSRange?
    private var liveTextRangesByBlock: [Int: NSRange] = [:]

    var highlightedBlock: Int? {
        didSet {
            guard oldValue != highlightedBlock else { return }
            invalidateBlock(oldValue)
            invalidateBlock(highlightedBlock)
        }
    }

    private(set) var mode: OcrPreviewZoomMode = .fitWindow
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
    /// Include the antialiased edge of the widest (2.5 pt) outline.
    private static let outlineOutset: CGFloat = 2

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private(set) var imageRect: CGRect = .null

    var contentSize: CGSize {
        frame.size
    }

    func setBlocks(_ blocks: [OcrBlock], ranges: [NSRange]) {
        self.blocks = blocks
        blockRanges = ranges
        liveTextRange = nil
        liveTextRangesByBlock.removeAll()
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    func clearLiveTextSelection() {
        liveTextRange = nil
        for index in liveTextRangesByBlock.keys {
            invalidateBlock(index)
        }
        liveTextRangesByBlock.removeAll()
    }

    private func invalidateBlock(_ index: Int?) {
        guard let index else { return }
        let rect = rectForBlock(index)
        guard !rect.isNull else { return }
        setNeedsDisplay(rect.insetBy(dx: -Self.outlineOutset, dy: -Self.outlineOutset))
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
        guard let clipView = superview as? NSClipView else { return }

        // Resizing a clip view's frame does not post a bounds change notification.
        clipView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(viewportFrameChanged(_:)),
            name: NSView.frameDidChangeNotification,
            object: clipView,
        )
        updateViewport(clipView.frame.size)
    }

    @objc private func viewportFrameChanged(_ notification: Notification) {
        guard let clipView = notification.object as? NSClipView else { return }
        updateViewport(clipView.frame.size)
    }

    private func updateViewport(_ size: CGSize) {
        guard viewportSize != size else { return }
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
        let documentSize = CGSize(
            width: max(viewportSize.width, scaled.width),
            height: max(viewportSize.height, scaled.height),
        )
        let previousImageRect = imageRect
        imageRect = CGRect(
            x: (documentSize.width - scaled.width) / 2,
            y: (documentSize.height - scaled.height) / 2,
            width: scaled.width,
            height: scaled.height,
        )
        // Changing the document size can retile the scrollbars and resize the clip view again.
        if frame.size != documentSize {
            frame.size = documentSize
        }
        if previousImageRect != imageRect {
            needsDisplay = true
        }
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
        let target = rect.insetBy(dx: -24, dy: -24).intersection(bounds)
        guard !target.isEmpty, magnify || !visibleRect.contains(target) else { return }
        enclosingScrollView?.layoutSubtreeIfNeeded()
        scrollToVisible(target)
    }

    func scrollToBeginning() {
        guard let scrollView = enclosingScrollView else { return }
        let clipView = scrollView.contentView
        let origin = NSPoint(x: 0, y: max(0, frame.height - clipView.bounds.height))
        clipView.scroll(to: origin)
        scrollView.reflectScrolledClipView(clipView)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        ShotTheme.Window.rail.setFill()
        dirtyRect.fill()
        guard !imageRect.isNull, let renderedImage else { return }
        if imageRect.intersects(dirtyRect) {
            renderedImage.draw(in: imageRect)
        }
        let color = ShotTheme.accent
        for index in blocks.indices {
            let rect = rectForBlock(index)
            let outline = rect.insetBy(dx: -Self.outlineOutset, dy: -Self.outlineOutset)
            guard outline.intersects(dirtyRect), needsToDraw(outline) else { continue }
            if let liveRange = liveTextRangesByBlock[index] {
                for lineRect in liveTextRects(index: index, range: liveRange, blockRect: rect) {
                    let lineOutline = lineRect.insetBy(dx: -Self.outlineOutset, dy: -Self.outlineOutset)
                    guard lineOutline.intersects(dirtyRect), needsToDraw(lineOutline) else { continue }
                    color.withAlphaComponent(0.32).setFill()
                    lineRect.fill()
                    drawBlockOutline(lineRect, ink: color, width: 1.5)
                }
                continue
            }
            let selected = index == highlightedBlock
            if selected {
                color.withAlphaComponent(0.22).setFill()
                rect.fill()
            }
            drawBlockOutline(rect, ink: selected ? color : ShotTheme.Overlay.frame, width: selected ? 2 : 1)
        }
    }

    private func drawBlockOutline(_ rect: CGRect, ink: NSColor, width: CGFloat) {
        let path = NSBezierPath(rect: rect)
        ShotTheme.Overlay.underlay.setStroke()
        path.lineWidth = width + 1.5
        path.stroke()
        ink.setStroke()
        path.lineWidth = width
        path.stroke()
    }

    private func liveTextRects(index: Int, range: NSRange, blockRect: CGRect) -> [CGRect] {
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
        guard let selection = OcrTextMapper.liveTextSelection(
            blocks: blocks, ranges: blockRanges, start: start, end: end,
        ), selection.textRange != liveTextRange else { return }

        let updatedRanges = Dictionary(uniqueKeysWithValues: selection.blocks.map { ($0.index, $0.range) })
        for (index, range) in liveTextRangesByBlock where updatedRanges[index] != range {
            invalidateBlock(index)
        }
        for index in updatedRanges.keys where liveTextRangesByBlock[index] == nil {
            invalidateBlock(index)
        }
        liveTextRangesByBlock = updatedRanges
        liveTextRange = selection.textRange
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
    private var textView: NSTextView?
    private var splitView: NSSplitView?
    private var statusLabel: NSTextField?
    private var statsLabel: NSTextField?
    private var providerPopup: NSPopUpButton?
    private var taskPopup: NSPopUpButton?
    private var zoomPopup: NSPopUpButton?
    private var spinner: NSProgressIndicator?
    private var copyButton: ShotPrimaryButton?
    private var resultModeSegment: NSSegmentedControl?
    private var translationTargetPopup: NSPopUpButton?
    private var translateButton: NSButton?
    private var searchField: NSSearchField?
    private var searchStatsLabel: NSTextField?
    private var topButton: NSButton?
    private var sourceImage: CGImage?
    private var currentTask: OcrTask = .automatic
    /// The concrete result kind in automatic mode; currentTask remains
    /// `.automatic` so the user's mode selection is not silently rewritten.
    private var resolvedTask: OcrTask = .text
    private var recognitionTask: Task<Void, Never>?
    private var translationTask: Task<Void, Never>?
    private var translationGeneration: UInt64 = 0
    private var isTranslating = false
    private(set) var translationText = ""
    private(set) var showingTranslation = false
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
        mappedText
    }

    var displayedText: String {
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
        showOriginalText()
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
        previewView?.setBlocks([], ranges: [])
        previewView?.highlightedBlock = nil
        mappedText = ""
        providerPopup?.selectItem(at: OcrProvider.allCases.firstIndex(of: Settings.shared.ocrProvider) ?? 0)
        taskPopup?.selectItem(at: OcrTask.allCases.firstIndex(of: currentTask) ?? 0)
        updateCopyButtonTitle("复制 \(currentTask.outputName)")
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
        setPreviewZoom(image.height > image.width * 3 / 2 ? .fitWidth : .fitWindow)
        previewView?.scrollToBeginning()
        startRecognition(provider: Settings.shared.ocrProvider, task: currentTask)
    }

    private func startRecognition(provider: OcrProvider, task: OcrTask) {
        guard let image = sourceImage else { return }
        resetTranslation()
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
        blockRanges = layout.ranges
        previewView?.setBlocks(result, ranges: layout.ranges)
        setBusy(false, text: text.isEmpty
            ? "\(provider.displayName) · 未识别到内容"
            : "\(provider.displayName) · \(taskDescription) · \(result.count) 个内容块")
        copyButton?.isEnabled = !text.isEmpty
        updateCopyButtonTitle("复制 \(resolvedTask.outputName)")
        updateStats()
        updateSearch(selectFirst: false)
        if Settings.shared.ocrSplitRatio == nil, text.count > 4000 {
            setSplitRatio(0.42)
        }
        textView?.scrollToBeginningOfDocument(nil)
        if !result.isEmpty {
            previewView?.revealBlock(0)
        }
        if MllmTranslationEngine.shouldPrewarm(
            provider: Settings.shared.translationProvider,
            task: resolvedTask,
            text: text,
        ) {
            MllmTranslationEngine.shared.prewarm()
        }
    }

    private func resetTranslation() {
        translationTask?.cancel()
        translationTask = nil
        translationGeneration &+= 1
        isTranslating = false
        showOriginalText()
        translationText = ""
        resultModeSegment?.setEnabled(false, forSegment: 1)
        translateButton?.title = "翻译"
    }

    private func showOriginalText() {
        guard showingTranslation else { return }
        showingTranslation = false
        resultModeSegment?.selectedSegment = 0
        updateDisplayedText()
    }

    private func updateDisplayedText() {
        guard let textView else { return }
        isNormalizingText = true
        textView.string = showingTranslation ? translationText : mappedText
        textView.isEditable = !showingTranslation
        isNormalizingText = false
        if showingTranslation {
            blockRanges = []
            previewView?.clearLiveTextSelection()
            previewView?.highlightedBlock = nil
        } else {
            rebuildBlockRanges()
        }
        resultModeSegment?.selectedSegment = showingTranslation ? 1 : 0
        resultModeSegment?.setEnabled(!translationText.isEmpty, forSegment: 1)
        copyButton?.isEnabled = !textView.string.isEmpty
        updateCopyButtonTitle(showingTranslation ? "复制译文" : "复制 \(resolvedTask.outputName)")
        updateStats()
        updateSearch(selectFirst: false)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.scrollToBeginningOfDocument(nil)
    }

    @objc private func resultModeChanged(_ sender: NSSegmentedControl) {
        let showTranslation = sender.selectedSegment == 1 && !translationText.isEmpty
        showingTranslation = showTranslation
        updateDisplayedText()
    }

    @objc private func translationTargetChanged(_ sender: NSPopUpButton) {
        guard TranslationTarget.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
        Settings.shared.translationTarget = TranslationTarget.allCases[sender.indexOfSelectedItem]
        MllmTranslationEngine.shared.cancelPrewarm()
        translationTask?.cancel()
        translationGeneration &+= 1
        isTranslating = false
        translationText = ""
        showingTranslation = false
        updateDisplayedText()
        setBusy(false, text: "目标语言已更改，请重新翻译")
        copyButton?.isEnabled = !mappedText.isEmpty
    }

    @objc private func translateTapped() {
        if isTranslating {
            cancelTranslation()
            return
        }
        guard !mappedText.isEmpty, resolvedTask != .formula else { return }
        let provider = Settings.shared.translationProvider
        if provider == .openAICompatible, !Settings.shared.translationCloudConsent {
            requestCloudConsent()
            return
        }
        startTranslation(provider: provider)
    }

    private func requestCloudConsent() {
        let alert = NSAlert()
        alert.messageText = "允许使用云端 API 翻译？"
        alert.informativeText = "仅发送当前识别文本，不发送原始截图。API Key 保存在系统钥匙串中；你也可以在设置中改用本地离线翻译。"
        alert.addButton(withTitle: "继续翻译")
        alert.addButton(withTitle: "取消")
        let begin = {
            if Settings.shared.translationCloudConsent {
                self.startTranslation(provider: .openAICompatible)
            }
        }
        if let window {
            alert.beginSheetModal(for: window) { response in
                guard response == .alertFirstButtonReturn else { return }
                Settings.shared.translationCloudConsent = true
                begin()
            }
        } else if alert.runModal() == .alertFirstButtonReturn {
            Settings.shared.translationCloudConsent = true
            begin()
        }
    }

    private func startTranslation(provider: TranslationProvider) {
        let range = textView?.selectedRange() ?? NSRange(location: 0, length: 0)
        let original = mappedText as NSString
        let useSelection = !showingTranslation && range.length > 0 && NSMaxRange(range) <= original.length
        let source = useSelection ? original.substring(with: range) : mappedText
        let kind: TranslationContentKind = resolvedTask == .table && !useSelection ? .markdownTable : .plainText
        let target = Settings.shared.translationTarget
        let generation = generation
        translationGeneration &+= 1
        let requestGeneration = translationGeneration
        translationTask?.cancel()
        isTranslating = true
        copyButton?.isEnabled = false
        setBusy(true, text: provider == .local ? "正在加载本地模型并翻译（首次较慢）…" : "正在使用云端 API 翻译…")
        translationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let translated = try await TranslationService.translate(
                    source,
                    target: target,
                    kind: kind,
                    provider: provider,
                )
                try Task.checkCancellation()
                guard self.generation == generation, translationGeneration == requestGeneration else { return }
                translationText = translated
                isTranslating = false
                showingTranslation = true
                updateDisplayedText()
                setBusy(false, text: "\(provider.displayName) · \(target.displayName) · 翻译完成")
                copyButton?.isEnabled = !translated.isEmpty
                translationTask = nil
            } catch is CancellationError {
                return
            } catch {
                guard self.generation == generation, translationGeneration == requestGeneration else { return }
                isTranslating = false
                showingTranslation = false
                updateDisplayedText()
                setBusy(false, text: "翻译失败：\(error.localizedDescription)", failed: true)
                copyButton?.isEnabled = !mappedText.isEmpty
                translationTask = nil
            }
        }
    }

    private func cancelTranslation() {
        translationTask?.cancel()
        translationTask = nil
        translationGeneration &+= 1
        isTranslating = false
        setBusy(false, text: "已取消翻译")
        copyButton?.isEnabled = !displayedText.isEmpty
    }

    private func rebuildBlockRanges() {
        blockRanges = OcrTextMapper.layout(for: visibleBlocks).ranges
    }

    func selectTextBlock(_ index: Int, magnifyPreview: Bool = false) {
        showOriginalText()
        guard blockRanges.indices.contains(index), let textView else { return }
        previewView?.clearLiveTextSelection()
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
        isApplyingPreviewSelection = true
        defer { isApplyingPreviewSelection = false }
        showOriginalText()
        guard let textView, visibleBlocks.count == blockRanges.count,
              selection.textRange.location >= 0,
              NSMaxRange(selection.textRange) <= (textView.string as NSString).length
        else { return }
        textView.setSelectedRange(selection.textRange)
        textView.scrollRangeToVisible(selection.textRange)
        previewView?.highlightedBlock = selection.blocks.first?.index
    }

    func textViewDidChangeSelection(_: Notification) {
        guard !showingTranslation, !isApplyingPreviewSelection, let textView, !blockRanges.isEmpty else { return }
        previewView?.clearLiveTextSelection()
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
        statusLabel?.textColor = failed ? ShotTheme.Window.error : ShotTheme.Window.secondary
        statusLabel?.toolTip = text
        providerPopup?.isEnabled = !busy
        taskPopup?.isEnabled = !busy
        translationTargetPopup?.isEnabled = !busy
        resultModeSegment?.isEnabled = !busy
        translateButton?.title = isTranslating ? "取消" : "翻译"
        translateButton?.isEnabled = isTranslating
            || !busy && !mappedText.isEmpty && resolvedTask != .formula
        spinner?.isHidden = !busy
        if busy {
            spinner?.startAnimation(nil)
        } else {
            spinner?.stopAnimation(nil)
        }
    }

    private func updateCopyButtonTitle(_ title: String) {
        copyButton?.setLabel(title)
    }

    private func updateStats() {
        let text = textView?.string ?? ""
        let lines = text.isEmpty ? 0 : text.components(separatedBy: .newlines).count
        statsLabel?.stringValue = "\(lines) 行 · \(text.count) 字"
    }

    private func handleTextEdit() {
        guard !isNormalizingText, !showingTranslation else { return }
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
            previewView?.setBlocks(mapping.blocks, ranges: mapping.ranges)
        } else {
            blockRanges = []
        }
        mappedText = newText
        updateStats()
        copyButton?.isEnabled = !newText.isEmpty
        previewView?.highlightedBlock = nil
        previewView?.clearLiveTextSelection()
        updateSearch(selectFirst: false)
    }

    func textDidChange(_: Notification) {
        handleTextEdit()
    }

    func windowWillClose(_: Notification) {
        persistWindowFrame()
        recognitionTask?.cancel()
        recognitionTask = nil
        resetTranslation()
        generation &+= 1
        sourceImage = nil
        visibleBlocks = []
        blockRanges = []
        mappedText = ""
        previewView?.image = nil
        previewView?.setBlocks([], ranges: [])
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
        let outputName = showingTranslation ? "译文" : resolvedTask.outputName
        let message = "已复制\(range.length > 0 ? "选中内容" : outputName)（\(text.count) 字）"
        statusLabel?.stringValue = message
        statusLabel?.toolTip = message
        statusLabel?.textColor = ShotTheme.accent
    }

    private func ensureWindow() {
        guard window == nil else { return }
        let panel = OcrResultPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 680),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false,
        )
        ShotTheme.configureWindow(panel)
        panel.title = "截图识字"
        panel.minSize = NSSize(width: 860, height: 540)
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
        title.font = ShotTheme.title
        title.textColor = ShotTheme.Window.ink
        if #available(macOS 26.0, *) {
            title.setAccessibilityRole(.headingRole)
        }
        let status = NSTextField(labelWithString: "准备识别")
        status.font = ShotTheme.caption
        status.textColor = ShotTheme.Window.secondary
        status.lineBreakMode = .byTruncatingTail
        statusLabel = status
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isHidden = true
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
        let statusLine = NSStackView(views: [status, spinner])
        statusLine.alignment = .centerY
        statusLine.spacing = 6
        let heading = NSStackView(views: [title, statusLine])
        heading.orientation = .vertical
        heading.alignment = .leading
        heading.spacing = 4
        let topLine = NSStackView(views: [heading, NSView(), top, taskMenu, popup])
        topLine.orientation = .horizontal
        topLine.alignment = .centerY
        topLine.distribution = .fill
        topLine.spacing = 12
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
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
        imageScroll.backgroundColor = ShotTheme.Window.rail
        imageScroll.documentView = preview
        let imageTitle = NSTextField(labelWithString: "原始截图")
        imageTitle.font = ShotTheme.heading
        imageTitle.textColor = ShotTheme.Window.ink
        let imageHint = NSImageView()
        let instructions = "划选文字 · 点击定位 · 双击放大"
        imageHint.image = ShotTheme.symbol("info.circle", label: instructions, size: 13)
        imageHint.contentTintColor = ShotTheme.Window.secondary
        imageHint.toolTip = instructions
        let imageHeader = NSStackView(views: [imageTitle, imageHint, NSView(), zoom])
        imageHeader.orientation = .horizontal
        imageHeader.alignment = .centerY
        imageHeader.spacing = 8
        let imagePane = pane(header: imageHeader, body: imageScroll)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.wantsLayer = true
        scroll.drawsBackground = true
        scroll.backgroundColor = ShotTheme.Window.surface
        let text = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        text.minSize = NSSize(width: 0, height: 0)
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.textContainerInset = NSSize(width: 16, height: 16)
        let resultFont = NSFont.systemFont(ofSize: 14)
        text.font = resultFont
        text.textColor = ShotTheme.Window.ink
        text.insertionPointColor = ShotTheme.accent
        text.selectedTextAttributes = [
            .foregroundColor: ShotTheme.onAccent,
            .backgroundColor: ShotTheme.accent,
        ]
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        text.typingAttributes = [
            .font: resultFont,
            .foregroundColor: ShotTheme.Window.ink,
            .paragraphStyle: paragraph,
        ]
        text.isRichText = false
        text.drawsBackground = false
        text.allowsUndo = true
        text.delegate = self
        scroll.documentView = text
        textView = text
        let resultMode = NSSegmentedControl(
            labels: ["原文", "译文"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(resultModeChanged(_:)),
        )
        resultMode.selectedSegment = 0
        resultMode.setEnabled(false, forSegment: 1)
        resultModeSegment = resultMode
        let targetMenu = NSPopUpButton(title: "", target: self, action: #selector(translationTargetChanged(_:)))
        targetMenu.addItems(withTitles: TranslationTarget.allCases.map(\.displayName))
        targetMenu.selectItem(at: TranslationTarget.allCases.firstIndex(of: Settings.shared.translationTarget) ?? 0)
        targetMenu.toolTip = "目标语言；中英互译会按源文本自动选择中文或英文"
        translationTargetPopup = targetMenu
        let translate = NSButton(title: "翻译", target: self, action: #selector(translateTapped))
        translate.bezelStyle = .rounded
        translate.toolTip = "翻译选中文本；未选中时翻译全文。公式不翻译"
        translate.isEnabled = false
        translateButton = translate
        let resultHeader = NSStackView(views: [resultMode, NSView(), targetMenu, translate])
        resultHeader.orientation = .horizontal
        resultHeader.alignment = .centerY
        resultHeader.spacing = 8
        let textPane = pane(header: resultHeader, body: scroll)

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .paneSplitter
        split.delegate = self
        split.addSubview(imagePane)
        split.addSubview(textPane)
        splitView = split

        let stats = NSTextField(labelWithString: "0 行 · 0 字")
        stats.font = ShotTheme.readout
        stats.textColor = ShotTheme.Window.secondary
        statsLabel = stats
        let searchStats = NSTextField(labelWithString: "")
        searchStats.font = ShotTheme.readout
        searchStats.textColor = ShotTheme.Window.secondary
        searchStatsLabel = searchStats
        let search = NSSearchField()
        search.textColor = ShotTheme.Window.ink
        search.placeholderString = "搜索文本（⌘F）"
        search.target = self
        search.action = #selector(searchChanged(_:))
        search.translatesAutoresizingMaskIntoConstraints = false
        search.widthAnchor.constraint(equalToConstant: 220).isActive = true
        searchField = search
        let previous = NSButton(
            image: NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "上一个匹配")!,
            target: self,
            action: #selector(previousMatch(_:)),
        )
        previous.bezelStyle = .rounded
        previous.toolTip = "上一个匹配"
        let next = NSButton(
            image: NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "下一个匹配")!,
            target: self,
            action: #selector(nextMatch(_:)),
        )
        next.bezelStyle = .rounded
        next.toolTip = "下一个匹配"
        let copy = ShotPrimaryButton(label: "复制 \(currentTask.outputName)", target: self, action: #selector(copyText))
        copy.toolTip = "⌘↩ 复制 · Esc 关闭"
        copyButton = copy
        let bottom = NSStackView(views: [stats, NSView(), searchStats, search, previous, next, copy])
        bottom.orientation = .horizontal
        bottom.alignment = .centerY
        bottom.distribution = .fill
        bottom.spacing = 8

        let content = ShotSurfaceView(fill: ShotTheme.Window.canvas)
        for view in [topLine, split, bottom] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        let inset = ShotTheme.windowInset
        NSLayoutConstraint.activate([
            topLine.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            topLine.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            topLine.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset),
            topLine.heightAnchor.constraint(greaterThanOrEqualToConstant: 50),

            split.topAnchor.constraint(equalTo: topLine.bottomAnchor, constant: 16),
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset),
            split.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -12),

            bottom.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            bottom.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset),
            bottom.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            bottom.heightAnchor.constraint(equalToConstant: 32),
        ])
        panel.contentView = content
        window = panel
        applyWindowBehavior()
        content.layoutSubtreeIfNeeded()
        setSplitRatio(Settings.shared.ocrSplitRatio ?? 0.5)
    }

    @objc private func zoomChanged(_ sender: NSPopUpButton) {
        guard let mode = OcrPreviewZoomMode(rawValue: sender.indexOfSelectedItem) else { return }
        previewView?.setMode(mode)
    }

    private func pane(header: NSView, body: NSView) -> NSView {
        let container = ShotSurfaceView(
            fill: ShotTheme.Window.surface, radius: ShotTheme.panelRadius,
            stroke: ShotTheme.Window.hairline, clips: true,
        )
        let separator = ShotSurfaceView(fill: ShotTheme.Window.hairline)
        for view in [header, separator, body] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: container.topAnchor),
            header.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            header.heightAnchor.constraint(equalToConstant: 42),
            separator.topAnchor.constraint(equalTo: header.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 1),
            separator.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -1),
            separator.heightAnchor.constraint(equalToConstant: 1),
            body.topAnchor.constraint(equalTo: separator.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 1),
            body.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -1),
            body.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -1),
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
            if frame.width >= 860, frame.height >= 540,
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
            width: min(1120, screen.visibleFrame.width - 60),
            height: min(680, screen.visibleFrame.height - 60),
        )
        window.setFrame(NSRect(
            x: screen.visibleFrame.midX - size.width / 2,
            y: screen.visibleFrame.midY - size.height / 2,
            width: size.width,
            height: size.height,
        ), display: true)
    }
}
