import AppKit

/// What Return / double-click / the final toolbar button should do after
/// the selection is complete. A scrolling hotkey therefore enters the
/// same selection UI but never requires a second, hidden mode switch.
enum CaptureSessionMode {
    case normal
    case ocr
    case scrolling
}

/// Owns one capture session's lifecycle (design doc §5):
/// permission gate → instant frozen overlays → SCScreenshotManager
/// snapshot (excluding our overlays) → live selection → confirm →
/// output → teardown and focus restoration.
///
/// Failure policy: if the snapshot stage throws, the session stays in
/// frozen phase (user can still Esc out) rather than leaving the
/// desktop covered by inert black windows that look like a hang.
@MainActor
final class CaptureSessionController {
    private enum OutputAction { case copy, save, pin, ocr }

    private var windows: [OverlayWindow] = []
    private var displays: [DisplayContext] = []
    private var previousApp: NSRunningApplication?
    private(set) var isActive = false
    /// Determines the primary confirmation action for this session.
    private var mode: CaptureSessionMode = .normal
    private let ocrEngine = MllmOcrEngine()
    private let scrollingCapture = ScrollingCaptureController()
    /// Global ESC monitor, installed only for the frozen phase: activation
    /// is deferred to arm() so .transient popovers (e.g. AuraBar's) survive
    /// into the snapshot — but that leaves our nonactivating overlays
    /// without key status until then, and Esc-to-cancel would be dead in
    /// the gap. Removed on arm() and teardown.
    private var frozenEscMonitor: Any?
    /// Global mouse monitor, installed at arm() time. Events meant for
    /// OTHER apps (our panels are nonactivating; the user can also have
    /// ⌘Tabbed away mid-session) are broadcast to EVERY screen's
    /// SelectionView — each filters by containment. Installing it on
    /// only the primary screen's window left the other displays
    /// unresponsive whenever AuraShot wasn't the active app.
    private var globalMouseMonitor: Any?

    /// Starts a capture session. No-op while one is already up.
    func begin(mode: CaptureSessionMode = .normal) {
        guard !isActive, !scrollingCapture.active else { return }
        guard CapturePermissions.hasAccess() else {
            CapturePermissions.showGuidance()
            return
        }
        isActive = true
        self.mode = mode
        // Cold-start hiding: an OCR session's first recognition pays a
        // tens-of-seconds model load. Start it NOW so the user's
        // selection drag runs in parallel with the boot; recognize()
        // joins the in-flight boot rather than booting twice.
        if mode == .ocr {
            ocrEngine.prewarm()
        }

        // Remember who owned the keyboard so teardown can give it back —
        // AuraShot is an accessory app and would otherwise leave the
        // user focused on nothing.
        previousApp = NSWorkspace.shared.frontmostApplication

        // Instant feedback first: frozen overlays cover every screen
        // immediately (design §5). The overlays are .nonactivatingPanel,
        // so ordering them front doesn't resign any key window —
        // .transient popovers (AuraBar, Spotlight-style tools) stay on
        // screen, giving the candidate enumeration and the snapshot below
        // a chance to freeze them. Activation is deferred to arm(): an
        // NSApp.activate here would steal focus from the popover's owner
        // and the popover would vanish before it could be captured.
        for screen in NSScreen.screens {
            let window = OverlayWindow(screen: screen) { [weak self] in
                self?.cancel()
            }
            windows.append(window)
            window.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            for window in windows {
                window.animator().alphaValue = 1
            }
        }

        installFrozenEscMonitor()

        // Suction candidates are captured before the snapshot stage:
        // our own overlays are already filtered by PID in
        // WindowGeometry, and their geometry doubles as the exclusion
        // list for SCKit compositing.
        let overlayNumbers = Set(windows.map { Int($0.windowNumber) })
        let candidates = WindowGeometry.magnetCandidates()

        Task { @MainActor [weak self] in
            do {
                let snapshots = try await ScreenCapture.snapshotAllDisplays(
                    excludingWindowNumbers: overlayNumbers,
                )
                self?.arm(snapshots: snapshots, candidates: candidates)
            } catch {
                NSLog("AuraShot: snapshot failed: \(error.localizedDescription) — staying frozen")
            }
        }
    }

    /// Dismisses the session without producing output.
    func cancel() {
        teardown()
    }

    // MARK: - Arming

    private func arm(snapshots: [ScreenSnapshot], candidates: [WindowCandidate]) {
        guard isActive else { return }

        var displays: [DisplayContext] = []
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let snapshot = snapshots.first(where: { $0.displayID == number }) else { continue }
            displays.append(DisplayContext(screen: screen, frameNS: screen.frame, snapshot: snapshot))
        }
        // A display we couldn't snapshot would leave a hole in the
        // canvas — safer to abort the session than to half-cover it.
        guard displays.count == windows.count, !displays.isEmpty else {
            NSLog("AuraShot: display/snapshot mismatch (\(displays.count) vs \(windows.count))")
            teardown()
            return
        }

        self.displays = displays

        // Snapshot is frozen: now it's safe to take focus (this closes
        // any .transient popovers on the real desktop, but their image is
        // already in the snapshot the user is looking at).
        stopFrozenEscMonitor()
        NSApp.activate(ignoringOtherApps: true)
        windows.first?.makeKeyAndOrderFront(nil)
        installGlobalMouseMonitor()

        let canvas = Canvas(displays: displays, windowCandidates: candidates)
        let confirmAction: OutputAction = mode == .ocr ? .ocr : .copy
        for (index, window) in windows.enumerated() {
            let display = displays[index]
            window.arm(
                canvas: canvas,
                display: display,
                onConfirm: { [weak self] in
                    if self?.mode == .scrolling {
                        self?.startScrolling(in: display)
                    } else {
                        self?.finish(in: display, action: confirmAction)
                    }
                },
                onSave: { [weak self] in
                    self?.finish(in: display, action: .save)
                },
                onOcr: { [weak self] in
                    self?.finish(in: display, action: .ocr)
                },
                onScrolling: { [weak self] in
                    self?.startScrolling(in: display)
                },
                onPin: { [weak self] in
                    self?.finish(in: display, action: .pin)
                },
                scrollingConfirmation: mode == .scrolling,
            )
        }
    }

    // MARK: - Scrolling capture

    /// Hands the selected live viewport to the scrolling session. The frozen
    /// overlays must leave before the first real frame is captured; teardown
    /// also restores the target app's keyboard focus for wheel delivery.
    private func startScrolling(in display: DisplayContext) {
        guard let index = displays.firstIndex(where: { $0.frameNS == display.frameNS }),
              index < windows.count,
              let selection = windows[index].selectionView.currentSelection,
              let target = ScrollingCaptureTarget(display: display, selection: selection)
        else { return }
        teardown()
        scrollingCapture.start(target: target)
    }

    // MARK: - Output

    /// Harvests the window's current selection + annotations and
    /// produces the final bitmap (design doc §5 output stage).
    private func finish(in display: DisplayContext, action: OutputAction) {
        guard let index = displays.firstIndex(where: { $0.frameNS == display.frameNS }),
              index < windows.count
        else {
            teardown()
            return
        }
        let view = windows[index].selectionView
        guard let selection = view.currentSelection,
              selection.width >= 3, selection.height >= 3 else { return }

        let crop = display.cropRectPixels(forSelectionPoints: selection)
        guard crop.width >= 2, crop.height >= 2,
              let base = display.snapshot.image.cropping(to: crop)
        else {
            teardown()
            return
        }
        let image = ImageCompositor.composite(
            base: base,
            crop: crop,
            imageHeight: display.snapshot.image.height,
            scale: display.scale,
            annotations: view.currentAnnotations,
        )
        guard let image else {
            teardown()
            return
        }

        // Output framing (border + drop shadow on
        // transparent padding). OCR keeps the RAW bitmap: the padding
        // is dead pixels for the recognizer and the shadow can only
        // confuse it.
        let output: CGImage = if action == .ocr || !Settings.shared.borderShadow {
            image
        } else {
            FrameDecorator.apply(to: image, scale: display.scale) ?? image
        }

        switch action {
        case .copy:
            ClipboardWriter.write(output)
            teardown()
            OcrHud.toast("已复制到剪贴板")
        case .pin:
            let pinned = output
            teardown()
            PinWindowController.pin(image: pinned, pixelScale: display.scale)
        case .save:
            // Save FIRST tears the session down, then shows the panel:
            // a modal NSSavePanel behind screenSaver-level overlays is
            // unreliable (z-order and key-window state both fight it).
            // The frame gap lets the overlays fully detach.
            teardown()
            DispatchQueue.main.async {
                FileSaver.save(output)
            }
        case .ocr:
            // Same teardown-first discipline as save, then hand the
            // bitmap to the mllm engine; progress/result surface in a
            // transient HUD.
            teardown()
            runOcr(on: output)
        }
    }

    // MARK: - OCR

    private func runOcr(on image: CGImage) {
        OcrHud.show("正在识别文字…", spinner: true)
        let engine = ocrEngine
        Task { @MainActor in
            // Tell the user WHICH wait they're in: no healthy server
            // means recognize() is about to pay (or join) the model
            // load — tens of seconds that look identical to a hung
            // recognition behind a single "recognizing" message.
            if await !MllmServerClient.shared.isHealthy() {
                OcrHud.show("正在加载 OCR 模型（首次较慢）…", spinner: true)
            }
            do {
                let blocks = try await engine.recognize(image)
                let text = blocks.map(\.text).joined(separator: "\n")
                ClipboardWriter.writeText(text)
                OcrHud.toast("已复制识别结果（\(text.count) 字）")
            } catch {
                NSLog("AuraShot: OCR failed: \(error.localizedDescription)")
                OcrHud.show(error.localizedDescription, spinner: false)
                OcrHud.dismiss(after: 3)
            }
        }
    }

    // MARK: - Global mouse monitor

    /// While another app is active, AppKit won't deliver local events
    /// to our nonactivating panels — route global events to every
    /// screen's view; each one reacts only when the point falls inside
    /// its own display.
    private func installGlobalMouseMonitor() {
        stopGlobalMouseMonitor()
        let mask: NSEvent.EventTypeMask = [
            .leftMouseDown, .leftMouseDragged, .leftMouseUp, .mouseMoved,
        ]
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self else { return }
            let pointCG = CoordinateSpace.pointToCG(NSEvent.mouseLocation)
            let shift = event.modifierFlags.contains(.shift)
            let clickCount = event.clickCount
            for window in windows {
                window.selectionView.handleGlobalMouse(
                    pointCG: pointCG,
                    type: event.type,
                    clickCount: clickCount,
                    shift: shift,
                )
            }
        }
    }

    private func stopGlobalMouseMonitor() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
    }

    // MARK: - Teardown

    /// While the app isn't yet active, Esc goes to whatever app has
    /// focus — watch globally so the frozen phase remains cancellable.
    private func installFrozenEscMonitor() {
        stopFrozenEscMonitor()
        frozenEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == Carbon.KeyCode.escape else { return }
            Task { @MainActor in self?.cancel() }
        }
    }

    private func stopFrozenEscMonitor() {
        if let monitor = frozenEscMonitor {
            NSEvent.removeMonitor(monitor)
            frozenEscMonitor = nil
        }
    }

    private func teardown() {
        stopFrozenEscMonitor()
        stopGlobalMouseMonitor()
        let closing = windows
        windows.removeAll()
        displays.removeAll()
        isActive = false
        previousApp?.activate()
        previousApp = nil
        // A quick fade-out reads far less abrupt than an instant
        // orderOut; the windows leave the session's ownership right
        // away so a new session can't race the animation.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            for window in closing {
                window.animator().alphaValue = 0
            }
        } completionHandler: {
            for window in closing {
                window.orderOut(nil)
            }
        }
    }
}
