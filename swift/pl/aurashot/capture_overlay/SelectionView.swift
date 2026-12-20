import AppKit

/// The interactive surface of an OverlayWindow (design doc §5, §6.3,
/// §6.5).
///
/// Phases and modes:
///   frozen — plain veil + hint label while SCScreenshotManager works.
///   live/idle — hover window preview, drag to create a selection.
///   live/editing — selection placed: 8 resize handles, drag-to-move,
///              annotation tools from the floating ToolStrip, ⌘Z undo.
///
/// Output never happens on mouse-up anymore; the user confirms via the
/// toolbar (✓ copies), ⏎, double-click inside the selection, ⌘C, or ⌘S.
///
/// All geometry here is view-local points (bottom-left origin). The
/// session controller routes GLOBAL mouse events (cross-screen drags
/// and sessions where another app owns focus) through handleGlobalMouse.
///
/// Rendering cost discipline: every interactive mutation funnels
/// through withDirtyTracking, which redraws ONLY the union of the
/// pre/post-mutation affected regions — a full-screen veil + snapshot
/// redraw per mouseMoved event doesn't scale on a 5K display.
final class SelectionView: NSView {
    // MARK: - Dependencies (set at arm time)

    private var canvas: Canvas?
    private var display: DisplayContext?
    private var snapPolicy = AutoSnapPolicy(roots: [])
    private var snapSources: [WindowCandidate] = []
    private var requestedHierarchyRoots: Set<Int> = []
    private var armGeneration = 0
    /// The snapshot wrapped once at arm time — draw() used to rebuild
    /// the NSImage on every single redraw.
    private var snapshotImage: NSImage?

    // MARK: - Interaction state

    private enum Phase { case frozen, live }
    private enum Mode { case idle, dragging, editing }

    private enum DragKind {
        case none
        case newSelection(anchor: CGPoint)
        /// baseAnnotations snapshots the annotation stack at gesture
        /// start; each drag tick re-derives transformed copies from it,
        /// so repeated affine mapping can't accumulate rounding drift.
        case resize(handle: Handle, original: CGRect, baseAnnotations: [Annotation])
        case move(offset: CGPoint, original: CGRect, baseAnnotations: [Annotation])
        case annotate(start: CGPoint)
        /// Fine-tuning an already-placed mosaic region: drag one of
        /// its 8 handles / drag the region itself. The patch is drawn
        /// stretched during the gesture and re-baked on mouse-up.
        case mosaicResize(handle: Handle, index: Int)
        case mosaicMove(index: Int, offset: CGPoint)
        case annotationMove(index: Int, origin: CGPoint, annotation: Annotation)
        case annotationResize(handle: Handle, index: Int, original: Annotation, originalRect: CGRect)
    }

    private enum Handle: CaseIterable {
        case topLeft, topCenter, topRight, midLeft, midRight, bottomLeft, bottomCenter, bottomRight
    }

    private var phase: Phase = .frozen
    private var mode: Mode = .idle
    private var dragKind: DragKind = .none
    private var suppressSuction = false

    private var selection: CGRect? {
        get { document.selection }
        set { document.selection = newValue }
    }

    private var cursor: CGPoint?
    private var hoverCandidate: (rect: CGRect, name: String, depth: Int)?
    private var pendingAnnotation: Annotation?

    private var document = AnnotationDocument()
    private var annotations: [Annotation] {
        document.annotations
    }

    private var activeTool: AnnotationTool?
    private var selectedAnnotationIndex: Int?
    private var editingTextIndex: Int?
    private var scrollingConfirmation = false

    /// Live Text stays in crop-pixel coordinates (top-left origin), just like
    /// Vision's OCR result. Only drawing and hit-testing cross into AppKit's
    /// bottom-left view coordinates. Keeping the source space intact lets the
    /// same UTF-16 mapper serve both this canvas and the proofreading window.
    private struct LiveTextState {
        let blocks: [OcrBlock]
        let ranges: [NSRange]
        let text: String
        let cropSize: CGSize
        var selection: OcrLiveTextSelection?
    }

    private var liveTextState: LiveTextState?
    private var liveTextMode = false
    private var liveTextLoading = false
    private var liveTextTask: Task<Void, Never>?
    private var liveTextGeneration = 0
    private var liveTextAnchor: Int?
    private var liveTextDragStart: CGPoint?
    private var liveTextDragging = false
    private var liveTextHighlightedBlock: Int?

    private struct InPlaceTranslationState {
        let baseImage: CGImage
        let blocks: [OcrBlock]
        let translatedText: String
    }

    private var inPlaceTranslationState: InPlaceTranslationState?
    private var inPlaceTranslationView: InPlaceTranslationOverlayView?
    private var inPlaceTranslationTask: Task<Void, Never>?
    private var inPlaceTranslationGeneration = 0
    private var inPlaceTranslationLoading = false

    /// Index of the still-editable mosaic region (dotted outline +
    /// 8 handles). Set when a mosaic drag commits; cleared when the
    /// user clicks elsewhere, switches tools or starts over.
    private var activeMosaicIndex: Int?

    /// Outlets for the window/controller layer.
    var onConfirm: (() -> Void)? // copy + close
    var onSave: (() -> Void)?
    var onOcr: (() -> Void)?
    var onScrolling: (() -> Void)?
    var onPin: (() -> Void)?
    var onCancel: (() -> Void)?

    var currentSelection: CGRect? {
        selection
    }

    var currentAnnotations: [Annotation] {
        annotations
    }

    /// Exposed for AppKit acceptance tests and diagnostics; interaction still
    /// goes through the same policy used by hover, wheel and click.
    var currentAutoSnapRect: CGRect? {
        hoverCandidate?.rect
    }

    var currentAutoSnapDepth: Int {
        snapPolicy.depth
    }

    var isLiveTextActive: Bool {
        liveTextMode
    }

    var isRecognizingLiveText: Bool {
        liveTextLoading
    }

    var currentLiveText: String? {
        liveTextState?.text
    }

    var currentLiveTextBlocks: [OcrBlock] {
        liveTextState?.blocks ?? []
    }

    var currentLiveTextCropSize: CGSize {
        liveTextState?.cropSize ?? .zero
    }

    var currentLiveTextSelection: OcrLiveTextSelection? {
        liveTextState?.selection
    }

    var isInPlaceTranslationActive: Bool {
        inPlaceTranslationView != nil
    }

    var isTranslatingInPlace: Bool {
        inPlaceTranslationLoading
    }

    var currentInPlaceTranslation: String? {
        inPlaceTranslationState?.translatedText
    }

    var currentTranslatedImage: CGImage? {
        inPlaceTranslationView?.translatedImage
    }

    var currentTranslationOverlay: InPlaceTranslationOverlayView? {
        inPlaceTranslationView
    }

    // MARK: - Subviews

    private let hint: NSTextField = {
        let label = NSTextField(labelWithString: "AuraShot · 正在捕获屏幕… · Esc 取消")
        label.alignment = .center
        label.textColor = ShotTheme.Overlay.ink
        label.font = ShotTheme.action
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    private let hintPanel = ShotSurfaceView(
        fill: ShotTheme.Overlay.module, radius: ShotTheme.controlRadius,
        stroke: ShotTheme.Overlay.hairline,
    )

    private let toolbar = ToolStripView()
    private let palette = AnnotationPaletteView()
    private var textEditor: NSTextField?
    private var nextStepNumber = 1

    // MARK: - Init

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        hintPanel.translatesAutoresizingMaskIntoConstraints = false
        hintPanel.addSubview(hint)
        addSubview(hintPanel)
        NSLayoutConstraint.activate([
            hintPanel.centerXAnchor.constraint(equalTo: centerXAnchor),
            hintPanel.topAnchor.constraint(equalTo: topAnchor, constant: 52),
            hintPanel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            hintPanel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            hint.topAnchor.constraint(equalTo: hintPanel.topAnchor, constant: 9),
            hint.leadingAnchor.constraint(equalTo: hintPanel.leadingAnchor, constant: 14),
            hint.trailingAnchor.constraint(equalTo: hintPanel.trailingAnchor, constant: -14),
            hint.bottomAnchor.constraint(equalTo: hintPanel.bottomAnchor, constant: -9),
        ])

        toolbar.isHidden = true
        toolbar.onAction = { [weak self] action in self?.handleToolbar(action) }
        addSubview(toolbar)

        palette.isHidden = true
        palette.onChange = { [weak self] change in
            guard let self else { return }
            // Live-update an open text editor; future strokes pick the
            // new attributes up at creation time.
            if let editor = textEditor {
                editor.textColor = palette.currentColor
                editor.font = palette.currentFont()
                var frame = editor.frame
                frame.size.height = palette.currentFontSize * 1.6
                editor.frame = frame
            }
            // Only the mosaic INTENSITY knob justifies a re-bake. With
            // the color panel in continuous mode, rebaking on color
            // changes would run a CIFilter render per drag tick.
            if change == .variant, activeTool == .mosaic {
                rebakeActiveMosaic()
            }
        }
        addSubview(palette)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        liveTextTask?.cancel()
        inPlaceTranslationTask?.cancel()
    }

    /// Switches from frozen to live: installs the captured background,
    /// the suction table and the cross-display canvas.
    func arm(canvas: Canvas, display: DisplayContext, scrollingConfirmation: Bool = false) {
        _ = exitLiveText()
        _ = exitInPlaceTranslation()
        self.scrollingConfirmation = scrollingConfirmation
        toolbar.setScrollingConfirmation(scrollingConfirmation)
        self.canvas = canvas
        self.display = display
        snapshotImage = NSImage(cgImage: display.snapshot.image, size: display.frameNS.size)
        armGeneration &+= 1
        requestedHierarchyRoots = []
        snapSources = []
        var roots: [AutoSnapNode] = []
        for candidate in canvas.windowCandidates {
            let ns = CoordinateSpace.rectToNS(candidate.frameCG)
            guard ns.intersects(display.frameNS) else { continue }
            roots.append(AutoSnapNode(
                rect: ns.offsetBy(dx: -display.frameNS.minX, dy: -display.frameNS.minY),
                name: candidate.ownerName,
            ))
            snapSources.append(candidate)
        }
        snapPolicy = AutoSnapPolicy(roots: roots)
        hoverCandidate = nil
        hintPanel.isHidden = true
        phase = .live
        needsDisplay = true
    }

    // MARK: - Dirty-rect tracking

    /// The region a redraw must cover for the CURRENT state: selection
    /// chrome (tick frame, readout, close button), the hover preview,
    /// the magnifier and every annotation. Invalidating the union of
    /// the pre- and post-mutation regions keeps redraws local; the
    /// veil/cutout fill is state-driven and clips correctly, so a
    /// partial redraw is exact.
    private func affectedRect() -> CGRect {
        var rect = CGRect.null
        if let selection, selection.width > 0, selection.height > 0 {
            rect = rect.union(selection.insetBy(dx: -4, dy: -4))
            rect = rect.union(dimensionBadge(for: selection).rect.insetBy(dx: -2, dy: -2))
            if mode == .editing {
                rect = rect.union(closeButtonRect(selection).insetBy(dx: -2, dy: -2))
            }
            if liveTextMode {
                rect = rect.union(liveTextBadge(for: selection).rect.insetBy(dx: -2, dy: -2))
            }
        }
        if let hoverCandidate, selection == nil {
            rect = rect.union(hoverCandidate.rect.insetBy(dx: -3, dy: -3))
            rect = rect.union(windowBadge(for: hoverCandidate).rect.insetBy(dx: -2, dy: -2))
        }
        if magnifierActive, let cursor {
            rect = rect.union(magnifierDirtyRect(at: cursor))
        }
        for annotation in annotations {
            rect = rect.union(dirtyBounds(of: annotation))
        }
        if let pending = pendingAnnotation {
            rect = rect.union(dirtyBounds(of: pending))
        }
        return rect.intersection(bounds)
    }

    /// An annotation's conservative drawing bounds: strokes/arrowheads
    /// get a generous margin; text is MEASURED because its glyph run
    /// extends far past the annotation's nominal rect.
    private func dirtyBounds(of annotation: Annotation) -> CGRect {
        if annotation.tool == .text {
            let font = annotation.fontName.flatMap { NSFont(name: $0, size: annotation.fontSize) }
                ?? NSFont.boldSystemFont(ofSize: annotation.fontSize)
            let size = (annotation.text as NSString).size(withAttributes: [.font: font])
            return CGRect(x: annotation.start.x, y: annotation.start.y,
                          width: size.width, height: size.height)
                .insetBy(dx: -8, dy: -8)
        }
        // 24pt covers line width, round caps, arrowheads and the
        // mosaic grip dots.
        return annotation.rect.insetBy(dx: -24, dy: -24)
    }

    /// Runs `body` and redraws only what the mutation could have
    /// touched (union of the affected regions before and after).
    private func withDirtyTracking(_ body: () -> Void) {
        let before = affectedRect()
        body()
        setNeedsDisplay(before.union(affectedRect()))
        toolbar.updateHistory(
            canUndo: document.canUndo,
            canRedo: document.canRedo,
            hasAnnotations: !document.isEmpty,
        )
    }

    private func mutateAnnotations(_ body: (inout [Annotation]) -> Void) {
        if document.isTransacting {
            document.updateTransaction(body)
        } else {
            document.perform(body)
        }
    }

    // MARK: - Public editing API (keyboard entry points)

    func undoAnnotation() {
        endTextEdit(commit: true)
        withDirtyTracking {
            if document.undo() {
                activeMosaicIndex = nil
                selectedAnnotationIndex = nil
                syncNextStepNumber()
            }
        }
        updateToolbarPlacement()
    }

    func redoAnnotation() {
        endTextEdit(commit: true)
        withDirtyTracking {
            if document.redo() {
                activeMosaicIndex = nil
                selectedAnnotationIndex = nil
                syncNextStepNumber()
            }
        }
        updateToolbarPlacement()
    }

    @discardableResult
    func deleteSelectedAnnotation() -> Bool {
        guard let selectedAnnotationIndex, annotations.indices.contains(selectedAnnotationIndex) else { return false }
        withDirtyTracking {
            document.perform { annotations in
                annotations.remove(at: selectedAnnotationIndex)
                var number = 1
                for index in annotations.indices where annotations[index].tool == .step {
                    annotations[index].number = number
                    number += 1
                }
            }
            self.selectedAnnotationIndex = nil
            activeMosaicIndex = nil
            syncNextStepNumber()
        }
        return true
    }

    @discardableResult
    func nudgeSelectedAnnotation(by delta: CGPoint) -> Bool {
        guard let selectedAnnotationIndex, annotations.indices.contains(selectedAnnotationIndex),
              let selection
        else { return false }
        let annotation = annotations[selectedAnnotationIndex]
        let rect = annotation.selectionRect
        let dx = min(max(delta.x, selection.minX - rect.minX), selection.maxX - rect.maxX)
        let dy = min(max(delta.y, selection.minY - rect.minY), selection.maxY - rect.maxY)
        guard dx != 0 || dy != 0 else { return false }
        withDirtyTracking {
            document.perform { annotations in
                annotations[selectedAnnotationIndex] = annotation.translated(by: CGPoint(x: dx, y: dy))
            }
        }
        return true
    }

    private func syncNextStepNumber() {
        nextStepNumber = (annotations.filter { $0.tool == .step }.map(\.number).max() ?? 0) + 1
    }

    // MARK: - Toolbar

    private func handleToolbar(_ action: ToolStripView.Action) {
        if case .done = action {
            // The primary action belongs to Live Text or in-place translation.
        } else {
            _ = exitLiveText()
        }
        switch action {
        case .done, .save, .pin, .translate:
            break
        default:
            _ = exitInPlaceTranslation()
        }
        switch action {
        case .tool:
            // The toolbar toggled itself already; mirror its state and
            // show the style palette while a tool is armed.
            setTool(toolbar.activeTool)
        case .undo:
            undoAnnotation()
        case .redo:
            redoAnnotation()
        case .clearAll:
            withDirtyTracking {
                document.clear()
                activeMosaicIndex = nil
                selectedAnnotationIndex = nil
                syncNextStepNumber()
            }
        case .ocr:
            if let selection, selection.width >= 3, selection.height >= 3 {
                onOcr?()
            }
        case .translate:
            toggleInPlaceTranslation()
        case .pin:
            if isInPlaceTranslationActive, currentTranslatedImage == nil {
                NSSound.beep()
            } else if let selection, selection.width >= 3, selection.height >= 3 {
                onPin?()
            }
        case .scrolling:
            if let selection, selection.width >= 3, selection.height >= 3 {
                onScrolling?()
            }
        case .cancel:
            onCancel?()
        case .save:
            if isInPlaceTranslationActive, currentTranslatedImage == nil {
                NSSound.beep()
            } else {
                onSave?()
            }
        case .done:
            performPrimaryAction()
        }
    }

    private func confirmSelection() {
        guard let selection, selection.width >= 3, selection.height >= 3 else { return }
        onConfirm?()
    }

    /// The toolbar checkmark, Return and ⌘C all share this entry point. In
    /// Live Text mode it copies text; everywhere else it keeps the original
    /// copy-image-and-close behavior.
    func performPrimaryAction() {
        if isInPlaceTranslationActive {
            if currentTranslatedImage != nil {
                confirmSelection()
            } else {
                NSSound.beep()
            }
        } else if liveTextMode {
            copyLiveTextSelection()
        } else {
            confirmSelection()
        }
    }

    /// Returns true when Escape was consumed to leave Live Text. A second
    /// Escape follows the OverlayWindow's normal session cancellation path.
    func exitLiveText() -> Bool {
        let wasActive = liveTextMode || liveTextLoading || liveTextTask != nil
        liveTextGeneration &+= 1
        liveTextTask?.cancel()
        liveTextTask = nil
        liveTextMode = false
        liveTextLoading = false
        liveTextState = nil
        liveTextAnchor = nil
        liveTextDragStart = nil
        liveTextDragging = false
        liveTextHighlightedBlock = nil
        toolbar.setLiveTextConfirmation(false)
        if phase == .live {
            hintPanel.isHidden = true
        }
        if wasActive {
            needsDisplay = true
            NSCursor.arrow.set()
        }
        return wasActive
    }

    // MARK: - In-place translation on the capture canvas

    func exitInPlaceTranslation() -> Bool {
        let wasActive = isInPlaceTranslationActive || inPlaceTranslationTask != nil
        inPlaceTranslationGeneration &+= 1
        inPlaceTranslationTask?.cancel()
        inPlaceTranslationTask = nil
        inPlaceTranslationLoading = false
        inPlaceTranslationState = nil
        inPlaceTranslationView?.removeFromSuperview()
        inPlaceTranslationView = nil
        toolbar.setTranslation(active: false)
        updateToolbarPlacement()
        if phase == .live {
            hintPanel.isHidden = true
        }
        return wasActive
    }

    func copyInPlaceTranslationAndFinish() -> Bool {
        copyInPlaceTranslationText(finish: true)
    }

    @discardableResult
    private func copyInPlaceTranslationText(finish: Bool) -> Bool {
        guard currentTranslatedImage != nil,
              let text = currentInPlaceTranslation?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else {
            NSSound.beep()
            return false
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        if finish {
            onCancel?()
        } else {
            hint.stringValue = "已复制译文文本 · 点击画面按住可对比原图"
            hintPanel.isHidden = false
        }
        return true
    }

    func toggleInPlaceTranslation(target: TranslationTarget? = nil) {
        if target == nil, isInPlaceTranslationActive {
            _ = exitInPlaceTranslation()
            return
        }
        let provider = Settings.shared.translationProvider
        if provider == .openAICompatible, !Settings.shared.translationCloudConsent {
            requestTranslationCloudConsent(target: target)
            return
        }
        beginInPlaceTranslation(target: target)
    }

    private func requestTranslationCloudConsent(target: TranslationTarget?) {
        let alert = NSAlert()
        alert.messageText = "允许使用云端 API 翻译？"
        alert.informativeText = "仅发送选区识别出的文本，不发送原始截图。你也可以在设置中改用本地离线翻译。"
        alert.addButton(withTitle: "继续翻译")
        alert.addButton(withTitle: "取消")
        let proceed = { [weak self] in
            Settings.shared.translationCloudConsent = true
            self?.beginInPlaceTranslation(target: target)
        }
        if let window {
            alert.beginSheetModal(for: window) { response in
                guard response == .alertFirstButtonReturn else { return }
                proceed()
            }
        } else if alert.runModal() == .alertFirstButtonReturn {
            proceed()
        }
    }

    private func beginInPlaceTranslation(target: TranslationTarget?) {
        guard let selection, let display,
              selection.width >= 3, selection.height >= 3
        else {
            NSSound.beep()
            return
        }
        if let target {
            Settings.shared.translationTarget = target
        }
        let target = Settings.shared.translationTarget
        let provider = Settings.shared.translationProvider
        let crop = display.cropRectPixels(forSelectionPoints: selection)
        guard crop.width >= 2, crop.height >= 2,
              let raw = display.snapshot.image.cropping(to: crop),
              let base = ImageCompositor.composite(
                  base: raw,
                  crop: crop,
                  imageHeight: display.snapshot.image.height,
                  scale: display.scale,
                  annotations: annotations,
              )
        else {
            NSSound.beep()
            return
        }

        let cachedBlocks = inPlaceTranslationState?.blocks
        inPlaceTranslationGeneration &+= 1
        let generation = inPlaceTranslationGeneration
        inPlaceTranslationTask?.cancel()
        inPlaceTranslationLoading = true
        inPlaceTranslationState = InPlaceTranslationState(
            baseImage: base,
            blocks: cachedBlocks ?? [],
            translatedText: "",
        )
        toolbar.setTranslation(active: true)
        updateToolbarPlacement()
        hint.stringValue = cachedBlocks == nil ? "正在识别选区文字…" : "正在重新翻译…"
        hintPanel.isHidden = false

        let overlay = inPlaceTranslationView ?? InPlaceTranslationOverlayView(frame: selection)
        overlay.frame = selection
        overlay.baseImage = base
        overlay.translatedImage = nil
        overlay.onSwitchTarget = { [weak self] target in
            self?.toggleInPlaceTranslation(target: target)
        }
        overlay.onCopyText = { [weak self] in
            _ = self?.copyInPlaceTranslationText(finish: false)
        }
        overlay.onOpenOcr = { [weak self] in
            guard let self else { return }
            _ = exitInPlaceTranslation()
            onOcr?()
        }
        overlay.onExit = { [weak self] in
            _ = self?.exitInPlaceTranslation()
        }
        if overlay.superview == nil {
            addSubview(overlay, positioned: .below, relativeTo: toolbar)
        }
        inPlaceTranslationView = overlay

        inPlaceTranslationTask = Task { @MainActor [weak self, weak overlay] in
            guard let self, let overlay else { return }
            do {
                let blocks: [OcrBlock] = if let cachedBlocks {
                    cachedBlocks
                } else {
                    try await VisionOcrEngine().recognize(base)
                }
                try Task.checkCancellation()
                guard inPlaceTranslationGeneration == generation,
                      self.selection == selection
                else { return }
                guard !blocks.isEmpty else {
                    _ = exitInPlaceTranslation()
                    hint.stringValue = "选区内未检测到可翻译的文字"
                    hintPanel.isHidden = false
                    return
                }
                inPlaceTranslationState = InPlaceTranslationState(
                    baseImage: base,
                    blocks: blocks,
                    translatedText: "",
                )
                hint.stringValue = "正在翻译为\(target.displayName)…"
                let translations = try await TranslationService.translateBlocks(
                    blocks.map(\.text),
                    target: target,
                    provider: provider,
                )
                try Task.checkCancellation()
                let translated = await Task.detached(priority: .userInitiated) {
                    InPlaceTranslationRenderer.render(
                        base: base,
                        blocks: blocks,
                        translations: translations,
                    )
                }.value
                guard let translated else { throw TranslationError.emptyResult }
                guard inPlaceTranslationGeneration == generation,
                      self.selection == selection
                else { return }
                let text = translations.joined(separator: "\n")
                inPlaceTranslationState = InPlaceTranslationState(
                    baseImage: base,
                    blocks: blocks,
                    translatedText: text,
                )
                overlay.translatedImage = translated
                inPlaceTranslationLoading = false
                inPlaceTranslationTask = nil
                toolbar.setTranslation(active: true, ready: true)
                updateToolbarPlacement()
                hint.stringValue = "已翻译 · 按住对比 · 右键切语言 · ⇧⏎ 复制译文文本"
                hintPanel.isHidden = false
            } catch is CancellationError {
                // Teardown or language switching already restored the state.
            } catch {
                guard !Task.isCancelled,
                      inPlaceTranslationGeneration == generation
                else { return }
                _ = exitInPlaceTranslation()
                hint.stringValue = "翻译失败：\(error.localizedDescription)"
                hintPanel.isHidden = false
                NSLog("AuraShot in-place translation failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Live Text on the capture canvas

    private func beginLiveText(at point: CGPoint) {
        guard !scrollingConfirmation, activeTool == nil,
              let selection, let display,
              selection.contains(effectivePoint: point),
              selection.width >= 3, selection.height >= 3
        else { return }
        let crop = display.cropRectPixels(forSelectionPoints: selection)
        guard crop.width >= 2, crop.height >= 2,
              let cropped = display.snapshot.image.cropping(to: crop)
        else {
            NSSound.beep()
            return
        }

        _ = exitLiveText()
        liveTextGeneration &+= 1
        let generation = liveTextGeneration
        liveTextMode = true
        liveTextLoading = true
        selectedAnnotationIndex = nil
        activeMosaicIndex = nil
        toolbar.setLiveTextConfirmation(true)
        hint.stringValue = "正在识别文字…"
        hintPanel.isHidden = false
        needsDisplay = true

        let engine = VisionOcrEngine()
        liveTextTask = Task { [weak self] in
            do {
                let result = try await engine.recognize(cropped)
                try Task.checkCancellation()
                await MainActor.run {
                    guard let self, self.liveTextGeneration == generation,
                          self.liveTextMode, self.selection == selection
                    else { return }
                    self.liveTextTask = nil
                    self.liveTextLoading = false
                    self.installLiveText(result, requestedAt: point)
                }
            } catch is CancellationError {
                // exitLiveText() has already restored the capture canvas.
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.liveTextGeneration == generation,
                          self.liveTextMode, self.selection == selection
                    else { return }
                    self.liveTextTask = nil
                    self.liveTextLoading = false
                    self.hint.stringValue = "文字识别失败 · Esc 返回截图"
                    self.hintPanel.isHidden = false
                    NSLog("AuraShot canvas Live Text failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func installLiveText(_ result: [OcrBlock], requestedAt point: CGPoint) {
        guard let stateCrop = liveTextCropSize() else { return }
        let blocks = OcrReadingOrder.sort(result, imageWidth: stateCrop.width)
        let mapping = OcrTextMapper.layout(for: blocks)
        liveTextState = LiveTextState(
            blocks: blocks,
            ranges: mapping.ranges,
            text: mapping.text,
            cropSize: stateCrop,
            selection: nil,
        )
        liveTextHighlightedBlock = nil
        if blocks.isEmpty {
            hint.stringValue = "未识别到文字 · Esc 返回截图"
            hintPanel.isHidden = false
        } else {
            hintPanel.isHidden = true
            if let pixel = liveTextPixel(for: point),
               let hit = OcrTextMapper.blockIndex(at: pixel, in: blocks)
            {
                selectLiveTextBlock(hit)
            }
        }
        needsDisplay = true
    }

    private func liveTextCropSize() -> CGSize? {
        guard let selection, let display else { return nil }
        return display.cropRectPixels(forSelectionPoints: selection).size
    }

    /// AppKit view point → Vision crop pixels. Vision's y axis points down.
    private func liveTextPixel(for point: CGPoint) -> CGPoint? {
        guard let state = liveTextState, let selection,
              selection.contains(effectivePoint: point),
              selection.width > 0, selection.height > 0
        else { return nil }
        return OcrTextMapper.canvasPointToImage(
            point,
            selection: selection,
            cropSize: state.cropSize,
        )
    }

    /// Vision crop pixels → AppKit view rect.
    private func liveTextViewRect(for pixelRect: CGRect) -> CGRect? {
        guard let state = liveTextState, let selection,
              state.cropSize.width > 0, state.cropSize.height > 0
        else { return nil }
        return OcrTextMapper.imageRectToCanvas(
            pixelRect,
            selection: selection,
            cropSize: state.cropSize,
        )
    }

    private func handleLiveTextDown(at point: CGPoint, clickCount: Int) {
        guard var state = liveTextState, !liveTextLoading,
              let pixel = liveTextPixel(for: point),
              let hit = OcrTextMapper.blockIndex(at: pixel, in: state.blocks)
        else {
            liveTextState?.selection = nil
            liveTextHighlightedBlock = nil
            liveTextAnchor = nil
            liveTextDragStart = nil
            liveTextDragging = false
            return
        }
        liveTextHighlightedBlock = hit
        if clickCount >= 2 {
            selectLiveTextBlock(hit)
            liveTextAnchor = nil
            liveTextDragStart = nil
            liveTextDragging = false
            return
        }
        state.selection = nil
        liveTextState = state
        liveTextAnchor = hit
        liveTextDragStart = point
        liveTextDragging = false
    }

    private func handleLiveTextDrag(to point: CGPoint) {
        guard var state = liveTextState, let anchor = liveTextAnchor,
              let start = liveTextDragStart, !liveTextLoading
        else { return }
        if !liveTextDragging, hypot(point.x - start.x, point.y - start.y) < 2 {
            return
        }
        guard let startPixel = liveTextPixel(for: start),
              let endPixel = liveTextPixel(for: point)
        else { return }
        liveTextDragging = true
        state.selection = OcrTextMapper.liveTextSelection(
            blocks: state.blocks,
            ranges: state.ranges,
            start: startPixel,
            end: endPixel,
        )
        liveTextState = state
        liveTextHighlightedBlock = anchor
    }

    private func handleLiveTextUp() {
        if !liveTextDragging, let anchor = liveTextAnchor {
            selectLiveTextBlock(anchor)
        }
        liveTextAnchor = nil
        liveTextDragStart = nil
        liveTextDragging = false
    }

    private func selectLiveTextBlock(_ index: Int) {
        guard var state = liveTextState, state.blocks.indices.contains(index),
              state.ranges.indices.contains(index)
        else { return }
        let range = state.ranges[index]
        state.selection = OcrLiveTextSelection(
            textRange: range,
            blocks: [OcrLiveTextSelection.BlockSelection(
                index: index,
                range: NSRange(location: 0, length: range.length),
            )],
        )
        liveTextState = state
        liveTextHighlightedBlock = index
    }

    private func copyLiveTextSelection() {
        guard !liveTextLoading, let state = liveTextState,
              let selection = state.selection
        else {
            NSSound.beep()
            return
        }
        let text = (state.text as NSString).substring(with: selection.textRange)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            NSSound.beep()
            return
        }
        ClipboardWriter.writeText(text)
        _ = exitLiveText()
        onCancel?()
        OcrHud.show("已复制 \(text.count) 个字符", spinner: false)
        OcrHud.dismiss(after: 2)
    }

    private func drawLiveText() {
        guard liveTextMode, let state = liveTextState, let selection,
              let highlighted = liveTextHighlightedBlock,
              state.blocks.indices.contains(highlighted),
              let highlightedRect = liveTextViewRect(for: state.blocks[highlighted].rect)
        else { return }

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: selection).setClip()
        let outline = NSBezierPath(rect: highlightedRect)
        outline.lineWidth = 1
        NSColor.black.withAlphaComponent(0.45).setStroke()
        outline.stroke()
        NSColor.white.withAlphaComponent(0.85).setStroke()
        NSBezierPath(rect: highlightedRect.insetBy(dx: 1, dy: 1)).stroke()

        if let textSelection = state.selection {
            for selected in textSelection.blocks {
                drawLiveTextHighlight(index: selected.index, range: selected.range, state: state)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        liveTextBadge(for: selection).draw()
    }

    private func drawLiveTextHighlight(index: Int, range: NSRange, state: LiveTextState) {
        guard state.blocks.indices.contains(index),
              let rect = liveTextViewRect(for: state.blocks[index].rect)
        else { return }
        let lines = OcrTextMapper.lineRanges(for: state.blocks[index].text)
        guard !lines.isEmpty, rect.width > 0, rect.height > 0 else { return }
        let lineHeight = rect.height / CGFloat(lines.count)
        for (lineIndex, line) in lines.enumerated() {
            let start = max(range.location, line.location)
            let end = min(NSMaxRange(range), NSMaxRange(line))
            guard end > start, line.length > 0 else { continue }
            let startRatio = CGFloat(start - line.location) / CGFloat(line.length)
            let endRatio = CGFloat(end - line.location) / CGFloat(line.length)
            // A view rect grows upward, whereas line zero is at its top.
            let highlight = CGRect(
                x: rect.minX + startRatio * rect.width,
                y: rect.maxY - CGFloat(lineIndex + 1) * lineHeight,
                width: max((endRatio - startRatio) * rect.width, 2),
                height: lineHeight,
            )
            ShotTheme.accent.withAlphaComponent(0.30).setFill()
            NSBezierPath(rect: highlight).fill()
            ShotTheme.accent.setStroke()
            let underline = NSBezierPath()
            underline.lineWidth = 1.5
            underline.move(to: CGPoint(x: highlight.minX, y: highlight.minY))
            underline.line(to: CGPoint(x: highlight.maxX, y: highlight.minY))
            underline.stroke()
        }
    }

    private func updateToolbarPlacement() {
        guard phase == .live, mode == .editing, let selection else {
            toolbar.isHidden = true
            palette.isHidden = true
            return
        }
        let layout = CaptureChromeLayout(
            bounds: bounds,
            selection: selection,
            toolbarSize: toolbar.fittingSize(maxWidth: bounds.width - 2 * CaptureChromeLayout.margin),
            paletteSize: activeTool == nil ? nil : palette.intrinsicContentSize,
        )
        if toolbar.frame != layout.toolbar {
            toolbar.frame = layout.toolbar
            toolbar.needsLayout = true
        }
        if toolbar.isHidden {
            fadeIn(toolbar)
        }
        if let frame = layout.palette {
            palette.frame = frame
            if palette.isHidden {
                fadeIn(palette)
            }
        } else {
            palette.isHidden = true
        }
    }

    private func fadeIn(_ view: NSView) {
        view.isHidden = false
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            view.alphaValue = 1
            return
        }
        view.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            view.animator().alphaValue = 1
        }
    }

    // MARK: - Text annotation editor

    private func stampStep(at p: CGPoint) {
        withDirtyTracking {
            document.append(Annotation(
                tool: .step,
                start: p,
                end: p,
                color: palette.currentColor,
                number: nextStepNumber,
            ))
            nextStepNumber += 1
        }
    }

    private func beginTextEdit(at p: CGPoint) {
        beginTextEdit(at: p, existing: nil)
    }

    private func beginTextEdit(at p: CGPoint, existing index: Int?) {
        endTextEdit(commit: true)
        let existing = index.flatMap { annotations.indices.contains($0) ? annotations[$0] : nil }
        let font = existing.flatMap { annotation in
            annotation.fontName.flatMap { NSFont(name: $0, size: annotation.fontSize) }
        } ?? (index == nil ? palette.currentFont() : NSFont.boldSystemFont(ofSize: existing?.fontSize ?? 16))
        let fontSize = font.pointSize
        let origin = existing.map { CGPoint(x: $0.start.x, y: $0.start.y - 2) }
            ?? CGPoint(x: p.x, y: p.y - fontSize * 0.4)
        let textWidth = existing.map { ($0.text as NSString).size(withAttributes: [.font: font]).width + 28 } ?? 180
        let field = NSTextField(frame: CGRect(
            x: origin.x, y: origin.y, width: max(180, textWidth), height: fontSize * 1.6,
        ))
        field.font = font
        field.textColor = existing?.color ?? palette.currentColor
        field.stringValue = existing?.text ?? ""
        field.isBezeled = false
        field.drawsBackground = true
        field.backgroundColor = NSColor.black.withAlphaComponent(0.35)
        field.focusRingType = .none
        field.target = self
        field.action = #selector(textEditCommitted(_:))
        addSubview(field)
        window?.makeFirstResponder(field)
        editingTextIndex = index
        textEditor = field
    }

    @objc private func textEditCommitted(_: NSTextField) {
        endTextEdit(commit: true)
    }

    private func endTextEdit(commit: Bool) {
        guard let editor = textEditor else { return }
        let text = editor.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingIndex = editingTextIndex
        if commit {
            withDirtyTracking {
                if let existingIndex, annotations.indices.contains(existingIndex) {
                    document.perform { annotations in
                        if text.isEmpty {
                            annotations.remove(at: existingIndex)
                        } else {
                            annotations[existingIndex].text = text
                            annotations[existingIndex].start = CGPoint(x: editor.frame.minX, y: editor.frame.minY + 2)
                            annotations[existingIndex].end = editor.frame.origin
                            annotations[existingIndex].color = editor.textColor ?? palette.currentColor
                            annotations[existingIndex].fontSize = editor.font?.pointSize ?? palette.currentFontSize
                            annotations[existingIndex].fontName = editor.font?.fontName
                        }
                    }
                    if text.isEmpty {
                        selectedAnnotationIndex = nil
                    }
                } else if !text.isEmpty {
                    document.append(Annotation(
                        tool: .text,
                        start: CGPoint(x: editor.frame.minX, y: editor.frame.minY + 2),
                        end: editor.frame.origin,
                        text: text,
                        color: editor.textColor ?? palette.currentColor,
                        fontSize: editor.font?.pointSize ?? palette.currentFontSize,
                        fontName: editor.font?.fontName,
                    ))
                }
            }
        }
        editor.removeFromSuperview()
        editingTextIndex = nil
        textEditor = nil
        window?.makeFirstResponder(self)
    }

    // MARK: - Local mouse events

    override func mouseDown(with event: NSEvent) {
        handleDown(at: localPoint(event), clickCount: event.clickCount)
    }

    override func mouseDragged(with event: NSEvent) {
        handleDrag(at: localPoint(event), shift: event.modifierFlags.contains(.shift))
    }

    override func mouseUp(with event: NSEvent) {
        handleUp(at: localPoint(event))
    }

    override func mouseMoved(with event: NSEvent) {
        handleMoved(at: localPoint(event))
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.scrollingDeltaY != 0 else { return }
        adjustAutoSnapLevel(deeper: event.scrollingDeltaY > 0, at: localPoint(event))
    }

    // MARK: - Global mouse events (screens where another app is active)

    func handleGlobalMouse(
        pointCG: CGPoint,
        type: NSEvent.EventType,
        clickCount: Int,
        shift: Bool,
        scrollDelta: CGFloat = 0,
    ) {
        guard phase == .live, let canvas, let display else { return }
        let pointNS = CoordinateSpace.pointToNS(pointCG)
        guard canvas.display(at: pointNS)?.frameNS == display.frameNS else { return }
        let p = CGPoint(
            x: pointNS.x - display.frameNS.minX,
            y: pointNS.y - display.frameNS.minY,
        )
        switch type {
        case .leftMouseDown: handleDown(at: p, clickCount: clickCount)
        case .leftMouseDragged: handleDrag(at: p, shift: shift)
        case .leftMouseUp: handleUp(at: p)
        case .mouseMoved: handleMoved(at: p)
        case .scrollWheel:
            if scrollDelta != 0 {
                adjustAutoSnapLevel(deeper: scrollDelta > 0, at: p)
            }
        default: break
        }
    }

    // MARK: - Gesture handlers

    private func handleDown(at p: CGPoint, clickCount: Int) {
        guard phase == .live else { return }
        withDirtyTracking {
            // Global-monitor events skip hit-testing: a click that lands on
            // the toolbar or palette must not be read as "outside the
            // selection → start over".
            if !toolbar.isHidden, toolbar.frame.contains(p) {
                return
            }
            if !palette.isHidden, palette.frame.contains(p) {
                return
            }
            // The close badge at the selection's top-right cancels the session.
            if mode == .editing, let sel = selection,
               closeButtonRect(sel).insetBy(dx: -6, dy: -6).contains(p)
            {
                onCancel?()
                return
            }
            endTextEdit(commit: true)
            cursor = p

            if isInPlaceTranslationActive, mode == .editing, let sel = selection,
               sel.contains(effectivePoint: p)
            {
                return
            }
            if liveTextMode, mode == .editing, let sel = selection,
               sel.contains(effectivePoint: p)
            {
                handleLiveTextDown(at: p, clickCount: clickCount)
                return
            }
            if liveTextMode {
                _ = exitLiveText()
            }

            switch mode {
            case .idle:
                updateAutoSnap(at: p)
                beginNewSelection(at: p)
            case .dragging:
                break // a second button down mid-drag: ignore
            case .editing:
                guard let sel = selection else { mode = .idle; beginNewSelection(at: p); return }
                if clickCount == 2, sel.contains(effectivePoint: p), activeTool == nil {
                    if let index = annotations.indices.reversed().first(where: {
                        annotations[$0].tool == .text && annotations[$0].hitTest(p)
                    }) {
                        selectedAnnotationIndex = index
                        beginTextEdit(at: p, existing: index)
                    } else if scrollingConfirmation {
                        confirmSelection()
                    } else {
                        beginLiveText(at: p)
                    }
                    return
                }
                // An active mosaic region wins the hit-test: its handles
                // resize it, its body moves it, anything else finalizes it
                // and falls through to whatever the click means.
                if let index = activeMosaicIndex, index < annotations.count {
                    let region = annotations[index].rect
                    if let handle = hitHandle(p, in: region) {
                        document.beginTransaction()
                        dragKind = .mosaicResize(handle: handle, index: index)
                        return
                    }
                    if region.contains(p) {
                        document.beginTransaction()
                        dragKind = .mosaicMove(
                            index: index,
                            offset: CGPoint(x: p.x - region.minX, y: p.y - region.minY),
                        )
                        return
                    }
                    activeMosaicIndex = nil
                }
                if activeTool == nil, let index = selectedAnnotationIndex,
                   annotations.indices.contains(index), annotations[index].tool != .mosaic,
                   let handle = hitHandle(p, in: annotations[index].selectionRect)
                {
                    document.beginTransaction()
                    dragKind = .annotationResize(
                        handle: handle,
                        index: index,
                        original: annotations[index],
                        originalRect: annotations[index].selectionRect,
                    )
                    return
                }
                if let handle = hitHandle(p, in: sel) {
                    document.beginTransaction()
                    dragKind = .resize(handle: handle, original: sel, baseAnnotations: annotations)
                } else if let tool = activeTool, sel.contains(effectivePoint: p) {
                    selectedAnnotationIndex = nil
                    let point = clamp(p, to: sel)
                    switch tool {
                    case .text:
                        beginTextEdit(at: point)
                    case .step:
                        stampStep(at: point)
                    default:
                        dragKind = .annotate(start: point)
                    }
                } else if sel.contains(effectivePoint: p),
                          let index = annotations.indices.reversed().first(where: { annotations[$0].hitTest(p) })
                {
                    document.beginTransaction()
                    selectedAnnotationIndex = index
                    if annotations[index].tool == .mosaic {
                        activeMosaicIndex = index
                        let region = annotations[index].rect
                        dragKind = .mosaicMove(
                            index: index,
                            offset: CGPoint(x: p.x - region.minX, y: p.y - region.minY),
                        )
                    } else {
                        activeMosaicIndex = nil
                        dragKind = .annotationMove(index: index, origin: p, annotation: annotations[index])
                    }
                } else if sel.contains(effectivePoint: p) {
                    selectedAnnotationIndex = nil
                    document.beginTransaction()
                    dragKind = .move(
                        offset: CGPoint(x: p.x - sel.minX, y: p.y - sel.minY),
                        original: sel,
                        baseAnnotations: annotations,
                    )
                } else {
                    // Clicking outside starts a fresh selection; the old
                    // annotations go with the old region (cleared inside).
                    beginNewSelection(at: p)
                }
            }
        }
    }

    private func handleDrag(at p: CGPoint, shift: Bool) {
        guard phase == .live else { return }
        if liveTextMode {
            withDirtyTracking {
                cursor = p
                handleLiveTextDrag(to: p)
            }
            return
        }
        let clamped = clampToBounds(p)

        withDirtyTracking {
            cursor = clamped

            switch dragKind {
            case .none:
                return
            case let .newSelection(anchor):
                var end = clamped
                if !shift, !suppressSuction {
                    end = suctionPoint(for: end)
                }
                selection = normalizedRect(from: anchor, to: end)
            case let .resize(handle, original, baseAnnotations):
                let resized = resizedRect(original: original, handle: handle, to: clamped)
                selection = resized
                // Annotations ride along with the selection: re-derive
                // from the gesture-start snapshot to avoid drift.
                if !baseAnnotations.isEmpty {
                    mutateAnnotations { $0 = baseAnnotations.map { $0.mapped(from: original, to: resized) } }
                }
            case let .move(offset, original, baseAnnotations):
                var origin = CGPoint(x: clamped.x - offset.x, y: clamped.y - offset.y)
                origin.x = min(max(origin.x, 0), bounds.maxX - original.width)
                origin.y = min(max(origin.y, 0), bounds.maxY - original.height)
                let moved = CGRect(origin: origin, size: original.size)
                selection = moved
                if !baseAnnotations.isEmpty {
                    let delta = CGPoint(x: moved.minX - original.minX, y: moved.minY - original.minY)
                    mutateAnnotations { $0 = baseAnnotations.map { $0.translated(by: delta) } }
                }
            case let .mosaicResize(handle, index):
                guard index < annotations.count, let sel = selection else { return }
                let original = annotations[index].rect
                let rect = resizedRect(original: original, handle: handle, to: clamp(clamped, to: sel))
                mutateAnnotations { annotations in
                    annotations[index].start = rect.origin
                    annotations[index].end = CGPoint(x: rect.maxX, y: rect.maxY)
                }
            case let .mosaicMove(index, offset):
                guard index < annotations.count, let sel = selection else { return }
                let size = annotations[index].rect.size
                var origin = CGPoint(x: clamped.x - offset.x, y: clamped.y - offset.y)
                origin.x = min(max(origin.x, sel.minX), sel.maxX - size.width)
                origin.y = min(max(origin.y, sel.minY), sel.maxY - size.height)
                mutateAnnotations { annotations in
                    annotations[index].start = origin
                    annotations[index].end = CGPoint(x: origin.x + size.width, y: origin.y + size.height)
                }
            case let .annotationMove(index, origin, annotation):
                guard index < annotations.count, let sel = selection else { return }
                let point = clamp(clamped, to: sel)
                let proposed = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
                let rect = annotation.selectionRect
                let delta = CGPoint(
                    x: min(max(proposed.x, sel.minX - rect.minX), sel.maxX - rect.maxX),
                    y: min(max(proposed.y, sel.minY - rect.minY), sel.maxY - rect.maxY),
                )
                mutateAnnotations { $0[index] = annotation.translated(by: delta) }
            case let .annotationResize(handle, index, original, originalRect):
                guard index < annotations.count, let sel = selection else { return }
                let rect = resizedRect(
                    original: originalRect,
                    handle: handle,
                    to: clamp(clamped, to: sel),
                ).intersection(sel)
                mutateAnnotations { annotations in
                    annotations[index] = original.resized(from: originalRect, to: rect)
                }
            case let .annotate(start):
                guard let tool = activeTool, let sel = selection else { return }
                let point = clamp(clamped, to: sel)
                if tool == .freehand {
                    // Accumulate the stroke sample by sample, decimated:
                    // mouseDragged fires far denser than a visible
                    // stroke needs, and every redraw re-strokes all
                    // accumulated points.
                    var stroke = pendingAnnotation ?? Annotation(
                        tool: .freehand, start: start, end: start,
                        color: palette.currentColor, lineWidth: palette.currentLineWidth,
                    )
                    let threshold = Annotation.freehandMinSampleDistance
                    if let last = stroke.points.last,
                       abs(point.x - last.x) < threshold, abs(point.y - last.y) < threshold
                    {
                        return
                    }
                    stroke.points.append(point)
                    stroke.end = point
                    pendingAnnotation = stroke
                } else {
                    pendingAnnotation = Annotation(
                        tool: tool,
                        start: start,
                        end: point,
                        color: palette.currentColor,
                        lineWidth: palette.currentLineWidth,
                    )
                }
            }
        }
        updateToolbarPlacement()
    }

    private func handleUp(at p: CGPoint) {
        guard phase == .live else { return }
        if isInPlaceTranslationActive, let selection, selection.contains(effectivePoint: p) {
            return
        }
        if liveTextMode {
            withDirtyTracking {
                cursor = p
                handleLiveTextUp()
            }
            return
        }
        let finished = dragKind

        withDirtyTracking {
            dragKind = .none
            suppressSuction = false

            switch finished {
            case .none:
                return
            case .newSelection:
                guard let sel = selection else { mode = .idle; return }
                if sel.width >= 3, sel.height >= 3 {
                    mode = .editing
                } else {
                    // Click confirms exactly the hierarchy level previewed by
                    // hover. If no mouse-moved event arrived, refresh the same
                    // policy first rather than maintaining a second hit-test.
                    updateAutoSnap(at: p)
                    if let hit = hoverCandidate {
                        selection = hit.rect.intersection(bounds)
                        mode = .editing
                        hoverCandidate = nil
                    } else {
                        selection = nil
                        mode = .idle
                    }
                }
            case .resize, .move:
                // Mosaic patches encode the pixels UNDER them — after
                // the selection (and with it the regions) moved or
                // resized, re-bake every patch at its new location.
                rebakeAllMosaics()
                document.commitTransaction()
            case let .annotate(start):
                _ = start
                guard var pending = pendingAnnotation else { break }
                pendingAnnotation = nil
                if pending.isSubstantial {
                    if pending.tool == .mosaic, let display {
                        pending.mosaicScale = palette.currentMosaicScale
                        pending.patch = Mosaic.patch(
                            snapshot: display.snapshot.image,
                            viewRect: pending.rect,
                            display: display,
                            scale: pending.mosaicScale,
                        )
                    }
                    document.append(pending)
                    // Fresh mosaics stay active (dotted outline + handles)
                    // so the region can be fine-tuned right away.
                    if pending.tool == .mosaic {
                        activeMosaicIndex = annotations.count - 1
                    }
                }
            case .mosaicResize, .mosaicMove:
                // The patch was drawn STRETCHED during the gesture; re-bake
                // the pixellation at full pixel resolution for the final rect.
                rebakeActiveMosaic()
                document.commitTransaction()
            case .annotationMove, .annotationResize:
                document.commitTransaction()
            }
        }
        updateToolbarPlacement()
    }

    private func handleMoved(at p: CGPoint) {
        guard phase == .live, case .none = dragKind else { return }
        // The toolbar and palette float OUTSIDE the selection; without
        // this early-out the editing branch below would keep slamming
        // the crosshair cursor back on while hovering their buttons.
        if !toolbar.isHidden, toolbar.frame.contains(p) {
            NSCursor.arrow.set()
            return
        }
        if !palette.isHidden, palette.frame.contains(p) {
            NSCursor.arrow.set()
            return
        }
        if isInPlaceTranslationActive, let selection, selection.contains(effectivePoint: p) {
            NSCursor.arrow.set()
            return
        }
        withDirtyTracking {
            cursor = p
            if liveTextMode {
                if !liveTextLoading, let state = liveTextState,
                   let pixel = liveTextPixel(for: p),
                   OcrTextMapper.blockIndex(at: pixel, in: state.blocks) != nil
                {
                    NSCursor.iBeam.set()
                } else {
                    NSCursor.arrow.set()
                }
                return
            }
            switch mode {
            case .idle:
                updateAutoSnap(at: p)
                NSCursor.crosshair.set()
            case .dragging:
                break
            case .editing:
                hoverCandidate = nil
                if let sel = selection {
                    if closeButtonRect(sel).insetBy(dx: -6, dy: -6).contains(p) {
                        NSCursor.arrow.set()
                    } else if activeTool == nil, let index = selectedAnnotationIndex,
                              annotations.indices.contains(index), annotations[index].tool != .mosaic,
                              hitHandle(p, in: annotations[index].selectionRect) != nil
                    {
                        NSCursor.arrow.set()
                    } else if let index = activeMosaicIndex, index < annotations.count,
                              hitHandle(p, in: annotations[index].rect) != nil
                              || annotations[index].rect.contains(p)
                    {
                        NSCursor.arrow.set()
                    } else if hitHandle(p, in: sel) != nil {
                        NSCursor.arrow.set()
                    } else if activeTool == .text, sel.contains(effectivePoint: p) {
                        NSCursor.iBeam.set()
                    } else if sel.contains(effectivePoint: p), activeTool == nil {
                        NSCursor.openHand.set()
                    } else {
                        NSCursor.crosshair.set()
                    }
                }
            }
        }
    }

    private func beginNewSelection(at p: CGPoint) {
        _ = exitLiveText()
        _ = exitInPlaceTranslation()
        mode = .dragging
        dragKind = .newSelection(anchor: p)
        // Annotations and the armed tool belong to the old region; a
        // fresh selection starts clean.
        document = AnnotationDocument()
        activeMosaicIndex = nil
        selectedAnnotationIndex = nil
        editingTextIndex = nil
        nextStepNumber = 1
        setTool(nil)
        // Starting a drag on top of a window usually means "a region
        // around this window", not "this window" (design §6.3).
        suppressSuction = snapPolicy.flattened.contains { $0.rect.contains(p) }
        hoverCandidate = nil
        selection = CGRect(origin: p, size: .zero)
    }

    func setTool(_ tool: AnnotationTool?) {
        _ = exitLiveText()
        _ = exitInPlaceTranslation()
        // Clearing activeMosaicIndex drops the dotted chrome → redraw.
        withDirtyTracking {
            activeTool = tool
            if tool != nil {
                selectedAnnotationIndex = nil
            }
            toolbar.setActiveTool(tool)
            palette.activate(tool)
            // Switching tools finalizes the editable mosaic region.
            activeMosaicIndex = nil
        }
        updateToolbarPlacement()
    }

    /// Re-renders the pixellated patch of the active mosaic region at
    /// full pixel resolution (after resize/move gestures and palette
    /// intensity changes).
    private func rebakeActiveMosaic() {
        guard let index = activeMosaicIndex, index < annotations.count,
              annotations[index].tool == .mosaic, let display else { return }
        withDirtyTracking {
            let scale = palette.currentMosaicScale
            let viewRect = annotations[index].rect
            let patch = Mosaic.patch(
                snapshot: display.snapshot.image,
                viewRect: viewRect,
                display: display,
                scale: scale,
            )
            mutateAnnotations { annotations in
                annotations[index].mosaicScale = scale
                annotations[index].patch = patch
            }
        }
    }

    /// Re-bakes EVERY mosaic patch — needed after the selection moved
    /// or resized, because a patch encodes the pixels under it and the
    /// regions just changed position/shape. Each region keeps its own
    /// intensity level.
    private func rebakeAllMosaics() {
        guard let display else { return }
        for index in annotations.indices where annotations[index].tool == .mosaic {
            let viewRect = annotations[index].rect
            let scale = annotations[index].mosaicScale
            let patch = Mosaic.patch(
                snapshot: display.snapshot.image,
                viewRect: viewRect,
                display: display,
                scale: scale,
            )
            mutateAnnotations { $0[index].patch = patch }
        }
    }

    // MARK: - Handles

    private func handlePoints(_ sel: CGRect) -> [(handle: Handle, point: CGPoint)] {
        [
            (.topLeft, CGPoint(x: sel.minX, y: sel.maxY)),
            (.topCenter, CGPoint(x: sel.midX, y: sel.maxY)),
            (.topRight, CGPoint(x: sel.maxX, y: sel.maxY)),
            (.midLeft, CGPoint(x: sel.minX, y: sel.midY)),
            (.midRight, CGPoint(x: sel.maxX, y: sel.midY)),
            (.bottomLeft, CGPoint(x: sel.minX, y: sel.minY)),
            (.bottomCenter, CGPoint(x: sel.midX, y: sel.minY)),
            (.bottomRight, CGPoint(x: sel.maxX, y: sel.minY)),
        ]
    }

    private func hitHandle(_ p: CGPoint, in sel: CGRect) -> Handle? {
        let hitSize: CGFloat = 14
        for (handle, point) in handlePoints(sel) {
            let rect = CGRect(x: point.x - hitSize / 2, y: point.y - hitSize / 2,
                              width: hitSize, height: hitSize)
            if rect.contains(p) {
                return handle
            }
        }
        return nil
    }

    private func resizedRect(original: CGRect, handle: Handle, to p: CGPoint) -> CGRect {
        var minX = original.minX, maxX = original.maxX
        var minY = original.minY, maxY = original.maxY
        switch handle {
        case .topLeft: minX = p.x; maxY = p.y
        case .topCenter: maxY = p.y
        case .topRight: maxX = p.x; maxY = p.y
        case .midLeft: minX = p.x
        case .midRight: maxX = p.x
        case .bottomLeft: minX = p.x; minY = p.y
        case .bottomCenter: minY = p.y
        case .bottomRight: maxX = p.x; minY = p.y
        }
        if minX > maxX {
            swap(&minX, &maxX)
        }
        if minY > maxY {
            swap(&minY, &maxY)
        }
        let rect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        guard rect.width >= 3, rect.height >= 3 else { return original }
        return rect.intersection(bounds)
    }

    // MARK: - Suction helpers

    private func updateAutoSnap(at point: CGPoint) {
        snapPolicy.hover(at: point)
        syncAutoSnapHover()
        if snapPolicy.depth == 1, let rootIndex = snapPolicy.currentRootIndex {
            requestAutoSnapHierarchy(rootIndex: rootIndex)
        }
    }

    private func syncAutoSnapHover() {
        guard let current = snapPolicy.current else {
            hoverCandidate = nil
            return
        }
        hoverCandidate = (rect: current.rect, name: current.name, depth: snapPolicy.depth)
    }

    /// `[` / wheel-down returns to the parent; `]` / wheel-up enters the
    /// smallest direct child under the pointer. Returns whether depth changed.
    @discardableResult
    func adjustAutoSnapLevel(deeper: Bool, at point: CGPoint? = nil) -> Bool {
        guard phase == .live, mode == .idle, let point = point ?? cursor else { return false }
        let oldDepth = snapPolicy.depth
        withDirtyTracking {
            cursor = point
            if deeper {
                snapPolicy.descend(at: point)
            } else {
                snapPolicy.ascend(at: point)
            }
            syncAutoSnapHover()
        }
        return oldDepth != snapPolicy.depth
    }

    private func requestAutoSnapHierarchy(rootIndex: Int) {
        guard snapSources.indices.contains(rootIndex), !requestedHierarchyRoots.contains(rootIndex) else {
            return
        }
        requestedHierarchyRoots.insert(rootIndex)
        let source = snapSources[rootIndex]
        let generation = armGeneration
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let hierarchy = WindowGeometry.accessibilityHierarchy(for: source)
            DispatchQueue.main.async { [weak self] in
                guard let self, armGeneration == generation, let hierarchy else { return }
                guard let local = localSnapNode(hierarchy) else { return }
                let applied = applyAutoSnapHierarchy(
                    local, rootIndex: rootIndex, pointer: mousePointInDisplay(),
                )
                if !applied {
                    // The pointer left before this result arrived. Allow a
                    // later hover of the same window to issue a fresh query.
                    requestedHierarchyRoots.remove(rootIndex)
                }
            }
        }
    }

    /// Applies a background AX result only while it still describes the root
    /// currently previewed under the pointer. Internal visibility also lets
    /// the AppKit E2E exercise the exact asynchronous installation path.
    @discardableResult
    func applyAutoSnapHierarchy(
        _ hierarchy: AutoSnapNode,
        rootIndex: Int,
        pointer: CGPoint?,
    ) -> Bool {
        guard phase == .live, mode == .idle, let pointer,
              snapPolicy.roots.indices.contains(rootIndex),
              snapPolicy.currentRootIndex == rootIndex
        else { return false }
        let oldRoot = snapPolicy.roots[rootIndex].rect
        let sameRoot = abs(oldRoot.minX - hierarchy.rect.minX) < 0.5
            && abs(oldRoot.minY - hierarchy.rect.minY) < 0.5
            && abs(oldRoot.width - hierarchy.rect.width) < 0.5
            && abs(oldRoot.height - hierarchy.rect.height) < 0.5
        guard sameRoot, hierarchy.rect.contains(pointer) else { return false }
        withDirtyTracking {
            snapPolicy.replaceRoot(at: rootIndex, with: hierarchy, at: pointer)
            syncAutoSnapHover()
        }
        return true
    }

    private func mousePointInDisplay() -> CGPoint? {
        guard let display else { return nil }
        let pointNS = NSEvent.mouseLocation
        guard display.frameNS.contains(pointNS) else { return nil }
        return CGPoint(x: pointNS.x - display.frameNS.minX, y: pointNS.y - display.frameNS.minY)
    }

    private func localSnapNode(_ node: AutoSnapNode) -> AutoSnapNode? {
        guard let display else { return nil }
        let ns = CoordinateSpace.rectToNS(node.rect)
        let rect = ns.offsetBy(dx: -display.frameNS.minX, dy: -display.frameNS.minY)
        return AutoSnapNode(
            rect: rect,
            name: node.name,
            children: node.children.compactMap(localSnapNode),
        )
    }

    private func suctionPoint(for p: CGPoint) -> CGPoint {
        let tolerance: CGFloat = 12
        var result = p
        var bestX = tolerance
        var bestY = tolerance
        for candidate in snapPolicy.flattened where candidate.rect.insetBy(dx: -36, dy: -36).contains(p) {
            let rect = candidate.rect
            for edgeX in [rect.minX, rect.maxX] {
                let d = abs(p.x - edgeX)
                if d < bestX {
                    bestX = d; result.x = edgeX
                }
            }
            for edgeY in [rect.minY, rect.maxY] {
                let d = abs(p.y - edgeY)
                if d < bestY {
                    bestY = d; result.y = edgeY
                }
            }
        }
        return clampToBounds(result)
    }

    private func clampToBounds(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, 0), bounds.maxX), y: min(max(p.y, 0), bounds.maxY))
    }

    private func clamp(_ p: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(p.x, rect.minX), rect.maxX),
            y: min(max(p.y, rect.minY), rect.maxY),
        )
    }

    private func normalizedRect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
               width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    private func localPoint(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    // MARK: - Drawing

    override func draw(_: NSRect) {
        guard let snapshotImage else {
            ShotTheme.Overlay.preparationVeil.setFill()
            bounds.fill()
            return
        }
        snapshotImage.draw(in: bounds)

        // Veil with a cutout for the current selection — or, while
        // hovering a window candidate in idle mode, for that window
        // (previews the would-be capture at full brightness).
        var cutout: CGRect?
        if let selection, selection.width > 0, selection.height > 0 {
            cutout = selection
        } else if let hoverCandidate {
            cutout = hoverCandidate.rect
        }
        let veil = NSBezierPath(rect: bounds)
        if let cutout {
            veil.append(NSBezierPath(rect: cutout))
        }
        veil.windingRule = .evenOdd
        ShotTheme.Overlay.veil.setFill()
        veil.fill()

        // Annotations on top of the revealed region.
        for annotation in annotations {
            annotation.draw()
        }
        pendingAnnotation?.draw()

        if activeTool == nil, let index = selectedAnnotationIndex,
           annotations.indices.contains(index), annotations[index].tool != .mosaic
        {
            drawAnnotationSelection(annotations[index])
        }

        // Mosaic region chrome: the dotted outline + 8 grip dots, both
        // DURING the initial drag (the patch doesn't exist yet —
        // without this the gesture is invisible) and while the
        // committed region is still editable.
        if let pending = pendingAnnotation, pending.tool == .mosaic,
           pending.rect.width >= 3, pending.rect.height >= 3
        {
            drawMosaicRegionChrome(pending.rect)
        } else if let index = activeMosaicIndex, index < annotations.count {
            drawMosaicRegionChrome(annotations[index].rect)
        }

        drawLiveText()

        if let hoverCandidate, selection == nil {
            drawHoverPreview(hoverCandidate)
        }
        if let selection, selection.width > 0, selection.height > 0 {
            drawSelectionChrome(selection)
        }
        if magnifierActive, let cursor {
            drawMagnifier(at: cursor)
        }
    }

    /// The magnifier shows while hovering AND while dragging out a new
    /// selection (pixel-precise edge placement); it hides in editing
    /// mode where the toolbar owns the interaction.
    private var magnifierActive: Bool {
        guard phase == .live, mode != .editing, cursor != nil else { return false }
        switch dragKind {
        case .none, .newSelection:
            return true
        default:
            return false
        }
    }

    private func drawAnnotationSelection(_ annotation: Annotation) {
        let rect = annotation.selectionRect
        let outline = NSBezierPath(rect: rect)
        outline.setLineDash([4, 3], count: 2, phase: 0)
        strokeChrome(outline, ink: ShotTheme.accent, width: 1.2)
        for (_, point) in handlePoints(rect) {
            let handle = CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)
            NSColor.white.setFill()
            NSBezierPath(ovalIn: handle).fill()
            ShotTheme.accent.setStroke()
            let border = NSBezierPath(ovalIn: handle)
            border.lineWidth = 1.5
            border.stroke()
        }
    }

    /// Dotted outline + 8 white grip dots around an editable mosaic
    /// region — the visible affordance for "this region is still
    /// adjustable".
    private func drawMosaicRegionChrome(_ rect: CGRect) {
        // Double-stroked dashes: the dark underlay keeps the light
        // dashes readable on any content.
        let outline = NSBezierPath(rect: rect)
        outline.setLineDash([4, 3], count: 2, phase: 0)
        strokeChrome(outline, ink: ShotTheme.Overlay.ink, width: 1.4)

        for (_, point) in handlePoints(rect) {
            let circle = NSBezierPath(ovalIn: CGRect(
                x: point.x - 4, y: point.y - 4, width: 8, height: 8,
            ))
            NSColor.white.setFill()
            circle.fill()
            ShotTheme.Overlay.underlay.setStroke()
            circle.lineWidth = 1
            circle.stroke()
        }
    }

    private func drawHoverPreview(_ candidate: (rect: CGRect, name: String, depth: Int)) {
        drawViewfinder(candidate.rect, selected: false)
        windowBadge(for: candidate).draw()
    }

    private func drawSelectionChrome(_ selection: CGRect) {
        drawViewfinder(selection, selected: true)
        dimensionBadge(for: selection).draw()
        if mode == .editing {
            drawCloseButton(selection)
        }
    }

    private func drawViewfinder(_ rect: CGRect, selected: Bool) {
        strokeChrome(NSBezierPath(rect: rect), ink: ShotTheme.Overlay.frame, width: 1)
        let ticks = NSBezierPath()
        if min(rect.width, rect.height) >= 28 {
            for (_, point) in handlePoints(rect) {
                if point.x == rect.midX {
                    ticks.move(to: point)
                    ticks.line(to: CGPoint(x: point.x, y: point.y + (point.y == rect.minY ? 5 : -5)))
                } else if point.y == rect.midY {
                    ticks.move(to: point)
                    ticks.line(to: CGPoint(x: point.x + (point.x == rect.minX ? 5 : -5), y: point.y))
                }
            }
        }
        strokeChrome(ticks, ink: ShotTheme.Overlay.ink, width: 1)
        guard selected else { return }
        let corners = NSBezierPath()
        let arm = min(12, rect.width / 4, rect.height / 4)
        for x in [rect.minX, rect.maxX] {
            for y in [rect.minY, rect.maxY] {
                let point = CGPoint(x: x, y: y)
                corners.move(to: CGPoint(x: x + (x == rect.minX ? arm : -arm), y: y))
                corners.line(to: point)
                corners.line(to: CGPoint(x: x, y: y + (y == rect.minY ? arm : -arm)))
            }
        }
        strokeChrome(corners, ink: ShotTheme.accent, width: 2)
    }

    /// A crisp dark under-stroke, not a glow: handles and ticks remain
    /// visible over both near-white and near-black captured pixels.
    private func strokeChrome(_ path: NSBezierPath, ink: NSColor, width: CGFloat) {
        ShotTheme.Overlay.underlay.setStroke()
        path.lineWidth = width + 2
        path.stroke()
        ink.setStroke()
        path.lineWidth = width
        path.stroke()
    }

    private func dimensionBadge(for selection: CGRect) -> Readout {
        let scale = display?.scale ?? 1
        let pixels = "\(Int((selection.width * scale).rounded())) × \(Int((selection.height * scale).rounded())) px"
        let points = "\(Int(selection.width)) × \(Int(selection.height)) pt"
        return readout("\(pixels)  /  \(points)", above: selection, accent: true)
    }

    private func windowBadge(for candidate: (rect: CGRect, name: String, depth: Int)) -> Readout {
        readout("\(candidate.name) · L\(candidate.depth) · 滚轮 / [ ]", above: candidate.rect)
    }

    /// A close badge outside the capture area when there is room.
    private static let closeButtonDiameter: CGFloat = 24

    private func closeButtonRect(_ sel: CGRect) -> CGRect {
        let d = Self.closeButtonDiameter
        var center = CGPoint(x: sel.maxX + d / 2 + 4, y: sel.maxY + d / 2 + 4)
        center.x = min(center.x, bounds.maxX - d / 2 - 2)
        center.y = min(center.y, bounds.maxY - d / 2 - 2)
        return CGRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d)
    }

    private func drawCloseButton(_ sel: CGRect) {
        let rect = closeButtonRect(sel)
        Self.drawReadoutSurface(in: rect, radius: ShotTheme.controlRadius)
        let inset = rect.insetBy(dx: 8.5, dy: 8.5)
        let cross = NSBezierPath()
        cross.lineWidth = 2
        cross.lineCapStyle = .round
        cross.move(to: CGPoint(x: inset.minX, y: inset.minY))
        cross.line(to: CGPoint(x: inset.maxX, y: inset.maxY))
        cross.move(to: CGPoint(x: inset.minX, y: inset.maxY))
        cross.line(to: CGPoint(x: inset.maxX, y: inset.minY))
        ShotTheme.Overlay.ink.setStroke()
        cross.stroke()
    }

    /// Where the magnifier panel lands for a cursor position (flips to
    /// the other side near screen edges). Shared by the dirty-rect
    /// computation and the drawing pass so they never disagree.
    private func magnifierDest(at p: CGPoint) -> CGRect {
        let side: CGFloat = 150
        var dest = CGRect(x: p.x + 24, y: p.y + 24, width: side, height: side)
        if dest.maxX > bounds.maxX - 8 {
            dest.origin.x = p.x - 24 - side
        }
        if dest.maxY > bounds.maxY - 8 {
            dest.origin.y = p.y - 24 - side
        }
        return dest
    }

    /// Panel + readout chip (the chip sits below the panel, or above
    /// it when there is no room).
    private func magnifierDirtyRect(at p: CGPoint) -> CGRect {
        let dest = magnifierDest(at: p)
        return CGRect(x: dest.minX - 60, y: dest.minY - 32,
                      width: dest.width + 120, height: dest.height + 72)
    }

    /// Loupe: zoomed pixels around the cursor with a pixel grid,
    /// crosshair guides and a position/color readout.
    private func drawMagnifier(at p: CGPoint) {
        guard let display else { return }
        let zoom: CGFloat = 10
        let side: CGFloat = 150
        let srcHalf = side / (2 * zoom)
        let srcRect = CGRect(x: p.x - srcHalf, y: p.y - srcHalf,
                             width: srcHalf * 2, height: srcHalf * 2)
        let crop = display.cropRectPixels(forSelectionPoints: srcRect)
        guard crop.width > 0, crop.height > 0,
              let tile = display.snapshot.image.cropping(to: crop) else { return }

        let dest = magnifierDest(at: p)

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: dest, xRadius: ShotTheme.tagRadius, yRadius: ShotTheme.tagRadius).addClip()
        NSGraphicsContext.current?.imageInterpolation = .none
        NSImage(cgImage: tile, size: dest.size).draw(
            in: dest, from: .zero, operation: .sourceOver, fraction: 1,
        )
        // Pixel grid.
        ShotTheme.Overlay.hairline.setStroke()
        let grid = NSBezierPath()
        grid.lineWidth = 0.5
        var gx = dest.minX + zoom
        while gx < dest.maxX {
            grid.move(to: CGPoint(x: gx, y: dest.minY))
            grid.line(to: CGPoint(x: gx, y: dest.maxY))
            gx += zoom
        }
        var gy = dest.minY + zoom
        while gy < dest.maxY {
            grid.move(to: CGPoint(x: dest.minX, y: gy))
            grid.line(to: CGPoint(x: dest.maxX, y: gy))
            gy += zoom
        }
        grid.stroke()
        // Center-pixel outline.
        let centerCell = CGRect(x: dest.midX - zoom / 2, y: dest.midY - zoom / 2,
                                width: zoom, height: zoom)
        strokeChrome(NSBezierPath(rect: centerCell), ink: ShotTheme.accent, width: 1)
        NSGraphicsContext.restoreGraphicsState()

        let border = NSBezierPath(roundedRect: dest, xRadius: ShotTheme.tagRadius, yRadius: ShotTheme.tagRadius)
        strokeChrome(border, ink: ShotTheme.Overlay.frame, width: 1)

        // Readout: global position (CG space, top-left origin — the
        // convention every other screenshot tool reports) + the center
        // pixel's color.
        let bitmap = NSBitmapImageRep(cgImage: tile)
        let cx = min(max(Int(crop.width) / 2, 0), bitmap.pixelsWide - 1)
        let cy = min(max(Int(crop.height) / 2, 0), bitmap.pixelsHigh - 1)
        var colorText = ""
        if let color = bitmap.colorAt(x: cx, y: cy)?.usingColorSpace(.sRGB) {
            colorText = String(
                format: " #%02X%02X%02X",
                Int((color.redComponent * 255).rounded()),
                Int((color.greenComponent * 255).rounded()),
                Int((color.blueComponent * 255).rounded()),
            )
        }
        let globalNS = CGPoint(
            x: display.frameNS.origin.x + p.x,
            y: display.frameNS.origin.y + p.y,
        )
        let globalCG = CoordinateSpace.pointToCG(globalNS)
        let readout = "X:\(Int(globalCG.x)) Y:\(Int(globalCG.y))\(colorText)"
        self.readout(readout, at: CGPoint(
            x: dest.minX,
            y: dest.minY > 32 ? dest.minY - 28 : dest.maxY + 6,
        )).draw()
    }

    private struct Readout {
        let rect: CGRect
        let text: NSAttributedString

        @MainActor func draw() {
            SelectionView.drawReadoutSurface(in: rect, radius: ShotTheme.tagRadius)
            text.draw(in: rect.insetBy(dx: 8, dy: 4))
        }
    }

    private func readout(_ text: String, at origin: CGPoint, accent: Bool = false) -> Readout {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let contents = NSAttributedString(string: text, attributes: [
            .font: ShotTheme.mono,
            .foregroundColor: accent ? ShotTheme.accent : ShotTheme.Overlay.ink,
            .paragraphStyle: style,
        ])
        let size = CGSize(
            width: min(ceil(contents.size().width) + 16, max(16, bounds.width - 12)),
            height: ceil(contents.size().height) + 8,
        )
        let rect = CGRect(
            x: min(max(origin.x, bounds.minX + 6), max(bounds.minX + 6, bounds.maxX - size.width - 6)),
            y: min(max(origin.y, bounds.minY + 6), max(bounds.minY + 6, bounds.maxY - size.height - 6)),
            width: size.width, height: size.height,
        )
        return Readout(rect: rect, text: contents)
    }

    private func readout(_ text: String, above selection: CGRect, accent: Bool = false) -> Readout {
        let badge = readout(text, at: CGPoint(x: selection.minX, y: selection.maxY + 7), accent: accent)
        guard badge.rect.minY < selection.maxY else { return badge }
        return readout(text, at: CGPoint(x: selection.minX + 8, y: selection.maxY - badge.rect.height - 8),
                       accent: accent)
    }

    private func liveTextBadge(for selection: CGRect) -> Readout {
        readout("Live Text · 划选文字 · Esc 返回", at: CGPoint(x: selection.minX + 8, y: selection.minY + 8))
    }

    private static func drawReadoutSurface(in rect: CGRect, radius: CGFloat) {
        let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        ShotTheme.Overlay.surface.setFill()
        path.fill()
        ShotTheme.Overlay.hairline.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override var acceptsFirstResponder: Bool {
        true
    }
}

/// Positions the floating controls, preserving room for the readout above
/// the selection and using the inside edge only when neither side fits.
struct CaptureChromeLayout {
    static let margin: CGFloat = 8
    private static let gap: CGFloat = 8
    private static let headerClearance: CGFloat = 38

    let toolbar: CGRect
    let palette: CGRect?

    init(bounds: CGRect, selection: CGRect, toolbarSize: CGSize, paletteSize: CGSize?) {
        let safe = bounds.insetBy(dx: Self.margin, dy: Self.margin)
        let gap = Self.gap
        let lowerAnchor = selection.minY - gap
        let upperAnchor = selection.maxY + Self.headerClearance
        let roomBelow = lowerAnchor - safe.minY
        let roomAbove = safe.maxY - upperAnchor
        let stackHeight = toolbarSize.height + (paletteSize.map { gap + $0.height } ?? 0)
        let below: Bool = if roomBelow >= stackHeight {
            true
        } else if roomAbove >= stackHeight {
            false
        } else if roomBelow >= toolbarSize.height {
            true
        } else if roomAbove >= toolbarSize.height {
            false
        } else {
            roomBelow >= roomAbove
        }

        func x(_ proposed: CGFloat, width: CGFloat) -> CGFloat {
            max(safe.minX, min(proposed, safe.maxX - width))
        }
        func y(_ proposed: CGFloat, height: CGFloat) -> CGFloat {
            max(safe.minY, min(proposed, safe.maxY - height))
        }
        let toolbarX = x(selection.maxX - toolbarSize.width, width: toolbarSize.width)
        var toolbarY = y(below ? lowerAnchor - toolbarSize.height : upperAnchor, height: toolbarSize.height)
        var paletteFrame: CGRect?
        if let size = paletteSize {
            let paletteX = x(toolbarX + (toolbarSize.width - size.width) / 2, width: size.width)
            let spaceBelow = toolbarY - safe.minY
            let spaceAbove = safe.maxY - toolbarY - toolbarSize.height
            let needed = size.height + gap
            let paletteY: CGFloat
            if spaceBelow >= needed, below || spaceAbove < needed {
                paletteY = toolbarY - needed
            } else if spaceAbove >= needed {
                paletteY = toolbarY + toolbarSize.height + gap
            } else {
                // The toolbar is between two short gaps. Move it just
                // enough to dock the palette without overlapping it.
                let moveUp = needed - spaceBelow
                let moveDown = needed - spaceAbove
                if moveUp < moveDown {
                    toolbarY = safe.minY + needed
                    paletteY = safe.minY
                } else {
                    toolbarY = safe.maxY - stackHeight
                    paletteY = safe.maxY - size.height
                }
            }
            paletteFrame = CGRect(origin: CGPoint(x: paletteX, y: paletteY), size: size)
        }
        toolbar = CGRect(origin: CGPoint(x: toolbarX, y: toolbarY), size: toolbarSize)
        palette = paletteFrame
    }
}

private extension CGRect {
    /// contains() that tolerates the selection's 1pt chrome stroke.
    func contains(effectivePoint p: CGPoint) -> Bool {
        insetBy(dx: -1, dy: -1).contains(p)
    }
}
