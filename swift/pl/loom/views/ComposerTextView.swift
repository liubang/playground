// Copyright (c) 2026 The Authors. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The composer's text editor: a hand-rolled NSTextView instead of
/// SwiftUI's TextEditor. Two AppKit behaviors made the TextEditor port
/// read as "off" next to the WebUI's textarea:
///
/// 1. The default caret is a 2pt bar spanning the FULL line fragment
///    (glyphs plus the 5pt line spacing), drawn straddling the insertion
///    point — so it sliced through the placeholder's first glyph, which
///    lived in a separate SwiftUI layer aligned by hand-tuned paddings.
///    Here the caret is slimmed to 1.5pt and trimmed to the glyph line,
///    and the placeholder is drawn INSIDE the text view at the text
///    container's own origin: caret, placeholder, and typed text share
///    one coordinate space by construction.
/// 2. Focus/IME/key handling needed hacks (a firstResponder lookup just
///    to read hasMarkedText). Owning the NSTextView makes the Return
///    semantics (bare = submit, ⇧ = newline, ⌘ = submit) and the IME-
///    composition guard direct overrides of keyDown(with:).
///
/// The native editor grows with its content from 44 to 200pt, then scrolls.
/// TextKit owns the insets and height so selection and caret stay aligned.
enum ComposerCompletionKey: Equatable {
    case moveUp
    case moveDown
    case commit
    case dismiss
}

struct ComposerTextView: NSViewRepresentable {
    @Binding var text: String
    /// The @ScaledMetric-resolved point size (Dynamic Type aware).
    var fontSize: CGFloat
    var placeholder: String
    /// Increment to make the text view first responder (appear, session
    /// switch). NOT a FocusState: an unattached @FocusState binding is
    /// reset to false by SwiftUI's focus engine on every re-render (the
    /// halo died on the first keystroke), so focus is driven explicitly.
    var focusRequest: Int
    /// Optional explicit caret position requested by external insertion (e.g. `@file` / `/cmd` completion).
    var selectionRequest: (location: Int, token: Int)?
    /// The editor is kept mounted in Activity but cannot take keyboard focus there.
    var isActive: Bool
    /// The text view's first-responder changes (drives the focus outline).
    var onFocusChange: (Bool) -> Void
    /// Bare-Return handler: return true when the keystroke was consumed
    /// (message sent); false falls through to inserting a newline — the
    /// old onKeyPress's .ignored.
    var onSubmit: () -> Bool
    var onStop: () -> Bool
    var onSelectionChange: ((String, Int) -> Void)?
    var onCompletionKey: ((ComposerCompletionKey) -> Bool)?
    var onHistoryNavigate: ((Int) -> Bool)?
    var imageImportBlockReason: String?
    var onImportImages: ([ComposerImageSource]) -> Void
    var onDragHoverChange: ((Bool) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> ComposerScrollView {
        let scrollView = ComposerScrollView()
        // init(frame:textContainer: nil) does NOT build a text system on
        // modern macOS — layoutManager/textContainer/textStorage all stay
        // nil and every edit silently no-ops (the "can't type" bug).
        // Build the TextKit stack explicitly.
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(
            size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude),
        )
        textStorage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(textContainer)
        let textView = ComposerNSTextView(frame: .zero, textContainer: textContainer)

        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.textContainerInset = NSSize(width: 5, height: 6)
        textContainer.lineFragmentPadding = 0
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textContainer.widthTracksTextView = true
        textView.minSize = .zero
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude,
        )
        textView.insertionPointColor = Theme.AppKit.primary
        textView.selectedTextAttributes = [
            .backgroundColor: Theme.AppKit.textSelection,
            .foregroundColor: Theme.AppKit.fg,
        ]
        // A chat composer, not Mail: substitutions must never rewrite
        // what the user typed (smart quotes break pasted code).
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.delegate = context.coordinator

        scrollView.documentView = textView
        // A plain-text NSTextView must still accept the image and Finder drag types.
        textView.registerForDraggedTypes(textView.acceptableDragTypes)
        scrollView.composerTextView = textView
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        // The SwiftUI accessibility modifiers land on the scroll view;
        // VoiceOver's text area is the text view.
        textView.setAccessibilityLabel(LoomCopy.messageInput)
        textView.setAccessibilityPlaceholderValue(placeholder)
        return scrollView
    }

    func updateNSView(_ nsView: ComposerScrollView, context: Context) {
        guard let textView = nsView.composerTextView else { return }
        context.coordinator.parent = self
        textView.onSubmit = onSubmit
        textView.onStop = onStop
        textView.onCompletionKey = onCompletionKey
        textView.onHistoryNavigate = onHistoryNavigate
        textView.onFocusChange = onFocusChange
        textView.onImportImages = onImportImages
        textView.onDragHoverChange = onDragHoverChange
        textView.imageImportBlockReason = imageImportBlockReason
        textView.isActive = isActive
        if !isActive {
            nsView.desiredFocus = false
            if let window = nsView.window, window.firstResponder === textView {
                DispatchQueue.main.async { [weak textView] in
                    guard let textView, !textView.isActive, window.firstResponder === textView else { return }
                    window.makeFirstResponder(nil)
                }
            }
        }

        if textView.placeholder != placeholder {
            textView.placeholder = placeholder
            textView.setAccessibilityPlaceholderValue(placeholder)
        }
        if textView.contentFont.pointSize != fontSize {
            textView.contentFont = .systemFont(ofSize: fontSize)
            nsView.invalidateIntrinsicContentSize()
        }
        if textView.string != text {
            if !textView.hasMarkedText() {
                // External edit: send cleared the draft, "continue unfinished
                // task" seeded one, a queued steer appended to it. Replace
                // wholesale, clear stale undo history, and scroll caret into view.
                context.coordinator.pendingExternalText = nil
                context.coordinator.lastSyncedText = text
                textView.textStorage?.setAttributedString(
                    NSAttributedString(string: text, attributes: textView.contentAttributes),
                )
                textView.undoManager?.removeAllActions()
                let desiredLocation: Int = if let req = selectionRequest, req.token != context.coordinator.lastSelectionToken {
                    min(max(0, req.location), text.utf16.count)
                } else {
                    text.utf16.count
                }
                if let req = selectionRequest {
                    context.coordinator.lastSelectionToken = req.token
                }
                let target = NSRange(location: desiredLocation, length: 0)
                textView.setSelectedRange(target)
                textView.scrollRangeToVisible(target)
                nsView.invalidateIntrinsicContentSize()
            } else if text != context.coordinator.lastSyncedText {
                // Preserve an external draft restoration (e.g. failed send) that
                // arrived mid-IME composition so committing preedit will not wipe it.
                context.coordinator.pendingExternalText = text
                context.coordinator.lastSyncedText = text
            }
        } else if let req = selectionRequest, req.token != context.coordinator.lastSelectionToken, !textView.hasMarkedText() {
            context.coordinator.lastSelectionToken = req.token
            let target = NSRange(location: min(max(0, req.location), textView.string.utf16.count), length: 0)
            textView.setSelectedRange(target)
            textView.scrollRangeToVisible(target)
        }

        if isActive, nsView.lastFocusRequest != focusRequest {
            nsView.lastFocusRequest = focusRequest
            nsView.desiredFocus = true
        }
        if nsView.desiredFocus, let window = nsView.window {
            nsView.desiredFocus = false
            if window.firstResponder !== textView {
                // makeFirstResponder inside a view update is re-entrant; defer.
                DispatchQueue.main.async { [weak textView] in
                    guard let textView, textView.isActive, textView.window === window else { return }
                    window.makeFirstResponder(textView)
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        var lastSyncedText: String
        var pendingExternalText: String?
        var lastSelectionToken = 0

        init(_ parent: ComposerTextView) {
            self.parent = parent
            lastSyncedText = parent.text
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? ComposerNSTextView,
                  let scrollView = textView.enclosingScrollView as? ComposerScrollView
            else { return }
            // Never push IME preedit into the draft: the romaji run would
            // arm the send button — and its 0.3s spring — on EVERY
            // composition keystroke, and could leak into a sent message.
            // The commit edit arrives unmarked and pushes in full.
            if !textView.hasMarkedText() {
                if let pending = pendingExternalText {
                    pendingExternalText = nil
                    let committed = textView.string
                    if !pending.isEmpty, !committed.hasPrefix(pending) {
                        let merged = committed.isEmpty ? pending : "\(pending)\n\(committed)"
                        textView.textStorage?.setAttributedString(
                            NSAttributedString(string: merged, attributes: textView.contentAttributes),
                        )
                        textView.undoManager?.removeAllActions()
                        let end = NSRange(location: merged.utf16.count, length: 0)
                        textView.setSelectedRange(end)
                        textView.scrollRangeToVisible(end)
                        lastSyncedText = merged
                        parent.text = merged
                        parent.onSelectionChange?(merged, end.location)
                        scrollView.invalidateIntrinsicContentSizeIfContentHeightChanged()
                        return
                    }
                }
                lastSyncedText = textView.string
                parent.text = textView.string
                parent.onSelectionChange?(textView.string, textView.selectedRange().location)
            }
            // SwiftUI layout is only needed when the content HEIGHT moved
            // — per-keystroke invalidation for same-line typing is pure
            // churn (the caret stuttered under it).
            scrollView.invalidateIntrinsicContentSizeIfContentHeightChanged()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? ComposerNSTextView,
                  !textView.hasMarkedText()
            else { return }
            let text = textView.string
            let location = textView.selectedRange().location
            DispatchQueue.main.async { [weak self] in
                self?.parent.onSelectionChange?(text, location)
            }
        }
    }
}

// MARK: - Scroll view (intrinsic height = content height)

/// The NSScrollView whose intrinsic height tracks the laid-out text,
/// clamped to the composer's 44–200pt growth window; past 200 the
/// overlay scroller takes over. The clamp MUST live here: SwiftUI sets
/// a platform view's frame from the representable's sizeThatFits result
/// — the RAW intrinsic height — not from the layout slot its
/// .frame(maxHeight:) clamp reports. An unclamped report (measured:
/// slot 200 vs an actual NSView frame of 5287pt on a large paste) left
/// the editor painted across the transcript and under the composer bar.
final class ComposerScrollView: NSScrollView {
    /// Match the writing card while letting long drafts scroll within it.
    static let minHeight: CGFloat = 44
    static let maxHeight: CGFloat = 200

    weak var composerTextView: ComposerNSTextView?
    /// A focus request observed while the view had no window yet,
    /// applied in viewDidMoveToWindow.
    var desiredFocus = false
    /// The focus token last honored (see ComposerTextView.focusRequest).
    var lastFocusRequest = 0

    private var lastLayoutWidth: CGFloat = -1
    private var lastContentHeight: CGFloat = -1

    /// The laid-out content height (raw, unclamped), or nil before the
    /// text system exists.
    private var measuredContentHeight: CGFloat? {
        guard let textView = composerTextView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer
        else { return nil }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        return ceil(used.height + textView.textContainerInset.height * 2)
    }

    override var intrinsicContentSize: NSSize {
        guard let raw = measuredContentHeight else { return super.intrinsicContentSize }
        let height = min(max(raw, Self.minHeight), Self.maxHeight)
        lastContentHeight = height
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    /// textDidChange fires per keystroke; only height changes justify a
    /// SwiftUI layout pass. The CLAMPED height is compared: past the
    /// 200pt cap further growth changes nothing, and each such
    /// invalidation would be a wasted layout pass.
    func invalidateIntrinsicContentSizeIfContentHeightChanged() {
        guard let raw = measuredContentHeight else { return }
        let height = min(max(raw, Self.minHeight), Self.maxHeight)
        if height != lastContentHeight {
            lastContentHeight = height
            invalidateIntrinsicContentSize()
        }
    }

    override func layout() {
        super.layout()
        // A width change re-wraps the text, which may change the height.
        if bounds.width != lastLayoutWidth {
            lastLayoutWidth = bounds.width
            invalidateIntrinsicContentSizeIfContentHeightChanged()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, desiredFocus, let textView = composerTextView else { return }
        desiredFocus = false
        DispatchQueue.main.async { [weak textView] in
            guard let textView, textView.isActive else { return }
            textView.window?.makeFirstResponder(textView)
        }
    }
}

// MARK: - Text view (caret, placeholder, keys)

final class ComposerNSTextView: NSTextView {
    static let lineSpacing: CGFloat = 5

    /// See ComposerTextView.onSubmit.
    var onSubmit: (() -> Bool)?
    var onStop: (() -> Bool)?
    var onCompletionKey: ((ComposerCompletionKey) -> Bool)?
    var onHistoryNavigate: ((Int) -> Bool)?
    var isActive = true
    var imageImportBlockReason: String?
    var onImportImages: (([ComposerImageSource]) -> Void)?

    override var acceptsFirstResponder: Bool {
        isActive && super.acceptsFirstResponder
    }

    /// See ComposerTextView.onFocusChange.
    var onFocusChange: ((Bool) -> Void)?
    var onDragHoverChange: ((Bool) -> Void)?

    var contentFont: NSFont = .systemFont(ofSize: 14) {
        didSet { applyContentAttributes() }
    }

    /// Drawn inside the text container's own origin so it shares the
    /// caret's and typed text's coordinate space exactly — no hand-tuned
    /// overlay paddings. The 1pt leading offset keeps the caret from
    /// touching the first hint glyph; against typed text the offset is
    /// imperceptible since the placeholder is gone by then.
    var placeholder = "" {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        applyContentAttributes()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    var contentAttributes: [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = Self.lineSpacing
        return [
            .font: contentFont,
            .foregroundColor: Theme.AppKit.fg,
            .paragraphStyle: style,
        ]
    }

    private func applyContentAttributes() {
        typingAttributes = contentAttributes
        font = contentFont
        textColor = Theme.AppKit.fg
        // Use an underline for IME preedit so it stays distinct from selection.
        markedTextAttributes = [
            .font: contentFont,
            .foregroundColor: Theme.AppKit.fg,
            .backgroundColor: NSColor.clear,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .underlineColor: Theme.AppKit.primary,
        ]
        if let storage = textStorage, storage.length > 0 {
            storage.setAttributes(
                contentAttributes,
                range: NSRange(location: 0, length: storage.length),
            )
        }
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(windowKeyStateChanged), name: NSWindow.didBecomeKeyNotification, object: window)
            center.addObserver(self, selector: #selector(windowKeyStateChanged), name: NSWindow.didResignKeyNotification, object: window)
        }
    }

    @objc private func windowKeyStateChanged() {
        let focused = window?.isKeyWindow == true && window?.firstResponder === self
        let callback = onFocusChange
        DispatchQueue.main.async {
            callback?(focused)
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            let focused = window?.isKeyWindow ?? true
            let callback = onFocusChange
            DispatchQueue.main.async {
                callback?(focused)
            }
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            let callback = onFocusChange
            DispatchQueue.main.async {
                callback?(false)
            }
        }
        return resigned
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        insertionPointColor = Theme.AppKit.primary
        selectedTextAttributes = [
            .backgroundColor: Theme.AppKit.textSelection,
            .foregroundColor: Theme.AppKit.fg,
        ]
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText(), !placeholder.isEmpty else { return }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = Self.lineSpacing
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: contentFont,
            .foregroundColor: Theme.AppKit.muted,
            .paragraphStyle: style,
        ]
        let inset = textContainerInset
        let fragmentPadding = textContainer?.lineFragmentPadding ?? 0
        let rect = NSRect(
            x: inset.width + fragmentPadding + 1,
            y: inset.height,
            width: bounds.width - (inset.width + fragmentPadding) * 2 - 1,
            height: bounds.height - inset.height * 2,
        )
        NSString(string: placeholder).draw(
            with: rect,
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: attributes,
        )
    }

    /// Caret geometry, rebuilt. Horizontal: sit EXACTLY on the insertion
    /// point (AppKit passes the rect centered on it) — typed glyphs must
    /// land on the caret; an earlier revision shifted the bar left of the
    /// insertion point to dodge the placeholder's first glyph, which made
    /// it read as detached from the text (the placeholder now keeps clear
    /// via its own 1pt leading offset in draw(_:) instead). Vertical: the
    /// glyphs' own line height, never the whole line fragment — non-final
    /// fragments include the paragraph's 5pt spacing (22pt), while final
    /// and empty-document fragments don't (17pt), and line-boundary rects
    /// can arrive degenerate (height 1); fall back to the font's
    /// ascender…descender whenever the passed rect isn't a full line.
    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        var caret = rect
        caret.size.width = 1.5
        caret.origin.x = rect.midX - caret.size.width / 2
        let glyphHeight = contentFont.ascender - contentFont.descender
        if rect.height > glyphHeight + 2 {
            caret.size.height = rect.height - Self.lineSpacing
        } else {
            caret.size.height = max(rect.height, glyphHeight)
        }
        if let scale = window?.backingScaleFactor {
            caret.origin.x = (caret.origin.x * scale).rounded() / scale
        }
        super.drawInsertionPoint(in: caret, color: color, turnedOn: flag)
    }

    override func setSelectedRanges(
        _ ranges: [NSValue],
        affinity: NSSelectionAffinity,
        stillSelecting stillSelectingFlag: Bool,
    ) {
        super.setSelectedRanges(
            ranges,
            affinity: affinity,
            stillSelecting: stillSelectingFlag,
        )
        if !stillSelectingFlag {
            // NSTextView does NOT recompute its cached insertion-point rect
            // synchronously on a selection change — the recompute is
            // deferred past the next display pass, which therefore draws
            // the caret ON at the PRE-edit position first and only then at
            // the correct one. In a SwiftUI host the two passes straddle a
            // window flush, so the stale caret hits the screen for a frame:
            // under key repeat (e.g. held Delete) the caret visibly trails
            // one glyph behind the text. Force the recompute NOW, while
            // text and layout are final. (Diagnosed via instrumented
            // drawInsertionPoint logging: every keystroke produced a
            // stale-then-correct draw pair; this call collapses it to one
            // correct draw.)
            updateInsertionPointStateAndRestartTimer(true)
        }
    }

    /// IME preedit goes through here. Third-party IMEs (搜狗/微信/…)
    /// frequently pass ATTRIBUTED runs with hardcoded dark foregrounds —
    /// invisible on our dark surface, which read as "the caret moves but
    /// nothing types" until the commit lands. Normalize to the plain
    /// string so markedTextAttributes always styles preedit. (Apple's own
    /// Pinyin already takes the plain-string path; unaffected.)
    override func setMarkedText(
        _ string: Any,
        selectedRange: NSRange,
        replacementRange: NSRange,
    ) {
        if let attributed = string as? NSAttributedString {
            super.setMarkedText(
                attributed.string,
                selectedRange: selectedRange,
                replacementRange: replacementRange,
            )
        } else {
            super.setMarkedText(
                string,
                selectedRange: selectedRange,
                replacementRange: replacementRange,
            )
        }
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), isActive, isEditable, !hasMarkedText(),
           ComposerImagePasteboard.containsImages(.general)
        {
            return true
        }
        return super.validateUserInterfaceItem(item)
    }

    override func paste(_ sender: Any?) {
        guard isActive else { return }
        if !hasMarkedText(), importImages(from: .general) {
            return
        }
        super.paste(sender)
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        super.acceptableDragTypes + ComposerImagePasteboard.dragTypes
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if let operation = imageDragOperation(sender) {
            onDragHoverChange?(operation == .copy)
            return operation
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        imageDragOperation(sender) ?? super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onDragHoverChange?(false)
        super.draggingExited(sender)
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        onDragHoverChange?(false)
        super.concludeDragOperation(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if let operation = imageDragOperation(sender) {
            return operation == .copy
        }
        return super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onDragHoverChange?(false)
        if let operation = imageDragOperation(sender) {
            return operation == .copy && importImages(from: sender.draggingPasteboard)
        }
        return super.performDragOperation(sender)
    }

    private func imageDragOperation(_ sender: any NSDraggingInfo) -> NSDragOperation? {
        guard ComposerImagePasteboard.containsImages(sender.draggingPasteboard) else { return nil }
        return isActive && isEditable && !hasMarkedText() && onImportImages != nil && imageImportBlockReason == nil
            && sender.draggingSourceOperationMask.contains(.copy) ? .copy : NSDragOperation()
    }

    @discardableResult
    func importImages(from pasteboard: NSPasteboard) -> Bool {
        guard isActive, isEditable, let onImportImages, ComposerImagePasteboard.containsImages(pasteboard) else { return false }
        if let imageImportBlockReason {
            ToastCenter.shared.post(imageImportBlockReason, info: true)
            return true
        }
        let sources = ComposerImagePasteboard.sources(pasteboard)
        if sources.isEmpty {
            ToastCenter.shared.post("无法读取剪贴板或拖入的图片。")
        } else {
            onImportImages(sources)
        }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isActive, window?.firstResponder === self, !hasMarkedText(),
           event.keyCode == 36 || event.keyCode == 76,
           event.modifierFlags.intersection([.shift, .control, .option, .command]) == .command
        {
            _ = onSubmit?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Return semantics, decided from the event itself (reading
    /// NSApp.currentEvent inside doCommand(by:) is fragile — the two can
    /// diverge). Bare Return submits (or falls through to a newline when
    /// onSubmit declines — the old .ignored); ⇧Return always inserts a
    /// newline (NSTextView's default key bindings map it to NOTHING);
    /// ⌘Return submits too and must never insert a newline. ⌥Return
    /// keeps the standard binding. The IME always gets its keys first.
    override func keyDown(with event: NSEvent) {
        guard isActive else { return }
        let isReturn = event.keyCode == 36 || event.keyCode == 76 // return + keypad enter
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        if !hasMarkedText(), modifiers.isEmpty {
            // Completion popup owns navigation, commit (Return/Tab), and Esc first.
            switch event.keyCode {
            case 126: // Up arrow
                if onCompletionKey?(.moveUp) == true {
                    return
                }
                let sel = selectedRange()
                let ns = string as NSString
                let onFirstLine = sel.location <= ns.length && !ns.substring(to: sel.location).contains("\n")
                if sel.length == 0, onFirstLine || sel.location == ns.length, onHistoryNavigate?(-1) == true {
                    return
                }
            case 125: // Down arrow
                if onCompletionKey?(.moveDown) == true {
                    return
                }
                let sel = selectedRange()
                let ns = string as NSString
                let onLastLine = sel.location <= ns.length && !ns.substring(from: sel.location).contains("\n")
                if sel.length == 0, onLastLine, onHistoryNavigate?(1) == true {
                    return
                }
            case 48: // Tab
                if onCompletionKey?(.commit) == true {
                    return
                }
            case 53: // Escape
                if onCompletionKey?(.dismiss) == true {
                    return
                }
                if onStop?() == true {
                    return
                }
            case 36, 76: // Return / Keypad Enter
                if onCompletionKey?(.commit) == true {
                    return
                }
            default:
                break
            }
        }
        if isReturn, !hasMarkedText() {
            switch modifiers {
            case []:
                if onSubmit?() == true {
                    return
                }
            case [.shift]:
                insertText("\n", replacementRange: selectedRange())
                return
            case [.command]:
                _ = onSubmit?()
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }
}

@MainActor
enum ComposerImagePasteboard {
    private static let imageTypes = [UTType.png, .tiff, .jpeg, .gif, .webP, .heic, .heif, .bmp].map {
        NSPasteboard.PasteboardType($0.identifier)
    }

    static let dragTypes = [.fileURL] + imageTypes

    static func containsImages(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.pasteboardItems?.contains { itemHasImage($0) } == true
    }

    static func sources(_ pasteboard: NSPasteboard) -> [ComposerImageSource] {
        var result: [ComposerImageSource] = []
        for item in pasteboard.pasteboardItems ?? [] {
            if item.types.contains(.fileURL) {
                // Finder puts a public.tiff file-icon preview on every copied
                // file/folder alongside .fileURL. Never treat a non-image
                // file's Finder icon as a clipboard image.
                if let url = imageFile(item) {
                    result.append(.file(url))
                }
            } else if let type = imageType(item), let data = item.data(forType: type) {
                result.append(.clipboard(data))
            }
            // Keep one extra item so the store can report selection beyond its limit.
            if result.count > ComposerImageSource.maxAttachments {
                break
            }
        }
        return result
    }

    private static func itemHasImage(_ item: NSPasteboardItem) -> Bool {
        if item.types.contains(.fileURL) {
            return imageFile(item) != nil
        }
        return imageType(item) != nil
    }

    private static func imageFile(_ item: NSPasteboardItem) -> URL? {
        guard let value = item.string(forType: .fileURL), let url = URL(string: value), url.isFileURL else { return nil }
        if UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true {
            return url
        }
        return (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)?.conforms(to: .image) == true ? url : nil
    }

    private static func imageType(_ item: NSPasteboardItem) -> NSPasteboard.PasteboardType? {
        let available = item.types
        return imageTypes.first { available.contains($0) }
    }
}
