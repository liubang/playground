import AppKit
import ApplicationServices
import ScreenCaptureKit

/// Everything the live capture needs after the frozen selection overlays are
/// gone. Rectangles handed to ScreenCaptureKit are display-local CG points;
/// output dimensions are native pixels.
struct ScrollingCaptureTarget {
    let displayID: CGDirectDisplayID
    let sourceRect: CGRect
    let pixelWidth: Int
    let pixelHeight: Int
    let scale: CGFloat
    let scrollPointCG: CGPoint
    let screenFrameNS: NSRect
    /// DEBUG E2E only: capture a specific window instead of excluding all
    /// windows owned by the debug process. Production selection leaves nil.
    var captureWindowID: CGWindowID?

    init?(display: DisplayContext, selection: CGRect) {
        let crop = display.cropRectPixels(forSelectionPoints: selection)
        guard crop.width >= 2, crop.height >= 2 else { return nil }

        let selectionNS = selection.offsetBy(dx: display.frameNS.minX, dy: display.frameNS.minY)
        let selectionCG = CoordinateSpace.rectToCG(selectionNS)
        let displayBounds = CGRect(origin: .zero, size: display.snapshot.frameCG.size)
        let localRect = CGRect(
            x: selectionCG.minX - display.snapshot.frameCG.minX,
            y: selectionCG.minY - display.snapshot.frameCG.minY,
            width: selectionCG.width,
            height: selectionCG.height,
        ).intersection(displayBounds)
        guard localRect.width >= 2, localRect.height >= 2 else { return nil }

        displayID = display.snapshot.displayID
        sourceRect = localRect
        pixelWidth = Int(crop.width)
        pixelHeight = Int(crop.height)
        scale = display.scale
        scrollPointCG = CGPoint(x: selectionCG.midX, y: selectionCG.midY)
        screenFrameNS = display.frameNS
    }
}

/// Owns the live phase of scrolling capture. The ordinary frozen capture
/// session hands off its selected viewport and previous application here.
@MainActor
final class ScrollingCaptureController {
    private enum OutputAction {
        case copy
        case save
    }

    private enum CaptureError: LocalizedError {
        case displayNotFound
        case scrollEventCreationFailed
        case noScrollingDetected

        var errorDescription: String? {
            switch self {
            case .displayNotFound:
                "捕获目标显示器已断开"
            case .scrollEventCreationFailed:
                "无法发送滚动事件"
            case .noScrollingDetected:
                "未检测到页面滚动，请将选区对准可滚动内容"
            }
        }
    }

    private var isActive = false
    private var captureTask: Task<Void, Never>?
    private var stitcher = LongImageStitcher()
    private var hud: ScrollingCaptureHUD?
    private var escapeMonitor: Any?
    private var localEscapeMonitor: Any?
    private var requestedOutput: OutputAction?
    private var originalCursorCG: CGPoint?
    private var cancellationRequested = false

    /// Internal diagnostics used by the isolated DEBUG E2E application.
    /// They are nil in normal capture sessions and add no production I/O.
    var diagnosticFrameHandler: ((CGImage, Int?) -> Void)?
    var diagnosticCompletion: ((Result<CGImage, Error>) -> Void)?

    var active: Bool {
        isActive
    }

    func start(target: ScrollingCaptureTarget) {
        guard !isActive else { return }
        guard Self.requestAccessibilityAccess() else {
            let message = "需要辅助功能权限以自动滚动，请授权后重试"
            OcrHud.show(message, spinner: false)
            OcrHud.dismiss(after: 4)
            diagnosticCompletion?(.failure(Self.diagnosticError(message)))
            return
        }

        isActive = true
        stitcher = LongImageStitcher()
        requestedOutput = nil
        cancellationRequested = false
        originalCursorCG = CoordinateSpace.pointToCG(NSEvent.mouseLocation)

        let hud = ScrollingCaptureHUD(screenFrame: target.screenFrameNS)
        hud.onAction = { [weak self] action in
            switch action {
            case .copy: self?.requestedOutput = .copy
            case .save: self?.requestedOutput = .save
            case .cancel: self?.cancel()
            }
        }
        self.hud = hud
        installEscapeMonitor()

        captureTask = Task { @MainActor [weak self] in
            await self?.run(target: target)
        }
    }

    func cancel() {
        guard isActive else { return }
        cancellationRequested = true
        captureTask?.cancel()
        cleanup()
    }

    private func run(target: ScrollingCaptureTarget) async {
        var outputAction: OutputAction?
        var output: CGImage?
        var failureMessage: String?

        do {
            let action = try await captureLoop(target: target)
            outputAction = action
            let raw = try await stitcher.finish()
            output = if Settings.shared.borderShadow {
                FrameDecorator.apply(to: raw, scale: target.scale) ?? raw
            } else {
                raw
            }
        } catch is CancellationError {
            // cancel() already tore down the controls and wants no output.
        } catch let error as LongImageStitcher.StitchError {
            failureMessage = Self.message(for: error)
        } catch {
            failureMessage = "滚动截图失败：\(error.localizedDescription)"
        }

        if let failureMessage {
            NSLog("AuraShot: \(failureMessage)")
        }
        let image = output
        let action = outputAction
        let cancelled = cancellationRequested || (captureTask?.isCancelled ?? false)
        cleanup()
        guard !cancelled else {
            diagnosticCompletion?(.failure(CancellationError()))
            return
        }

        if let failureMessage {
            diagnosticCompletion?(.failure(Self.diagnosticError(failureMessage)))
            OcrHud.show(failureMessage, spinner: false)
            OcrHud.dismiss(after: 4)
            return
        }
        guard let image, let action else {
            diagnosticCompletion?(.failure(Self.diagnosticError("滚动截图没有产生输出")))
            return
        }
        switch action {
        case .copy:
            ClipboardWriter.write(image)
            OcrHud.toast("长截图已复制（\(image.width) × \(image.height)）")
        case .save:
            FileSaver.save(image)
        }
        diagnosticCompletion?(.success(image))
    }

    private func captureLoop(target: ScrollingCaptureTarget) async throws -> OutputAction {
        let content = try await SCShareableContent.current
        guard let display = content.displays.first(where: { $0.displayID == target.displayID }) else {
            throw CaptureError.displayNotFound
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownWindows = content.windows.filter { $0.owningApplication?.processID == ownPID }
        let filter = if let captureWindowID = target.captureWindowID,
                        let window = content.windows.first(where: {
                            $0.windowID == captureWindowID
                        })
        {
            SCContentFilter(display: display, including: [window])
        } else {
            SCContentFilter(display: display, excludingWindows: ownWindows)
        }
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = target.sourceRect
        configuration.width = target.pixelWidth
        configuration.height = target.pixelHeight
        configuration.showsCursor = false

        // Wheel events are routed by the pointer on some apps and by the
        // event location on others. Doing both makes nested scrolling areas
        // reliable; the original pointer is restored on every exit path.
        CGWarpMouseCursorPosition(target.scrollPointCG)
        try await Task.sleep(nanoseconds: 250_000_000)
        try Task.checkCancellation()

        var result = try await captureAndAppend(filter: filter, configuration: configuration)
        var capturedFrames = 1
        var stationaryFrames = 0
        var hasAppendedContent = false
        hud?.update(frameCount: capturedFrames, totalHeight: target.pixelHeight)

        // A generous step bound is a final guard for infinite-scroll pages;
        // decoded-byte and height limits in the stitcher normally fire first.
        for _ in 0 ..< 160 {
            if let requestedOutput {
                return requestedOutput
            }
            try Task.checkCancellation()
            let scrollDelta = max(20, Int(target.sourceRect.height * 0.42))
            try postScroll(delta: scrollDelta, at: target.scrollPointCG)
            try await Task.sleep(nanoseconds: 300_000_000)
            try Task.checkCancellation()

            result = try await captureAndAppend(
                filter: filter,
                configuration: configuration,
                expectedShift: Int((CGFloat(scrollDelta) * target.scale).rounded()),
            )
            capturedFrames += 1
            switch result {
            case .started:
                break
            case let .appended(_, totalHeight):
                stationaryFrames = 0
                hasAppendedContent = true
                hud?.update(frameCount: capturedFrames, totalHeight: totalHeight)
            case .unchanged:
                stationaryFrames += 1
                if stationaryFrames >= 2 {
                    if hasAppendedContent || requestedOutput != nil {
                        return requestedOutput ?? .copy
                    }
                    // The first wheel events can arrive while the restored
                    // target window is still becoming key. Only a genuinely
                    // stationary bottom should finish after two frames; an
                    // empty session gets a few bounded startup retries.
                    if stationaryFrames >= 5 {
                        throw CaptureError.noScrollingDetected
                    }
                }
            }
        }
        return requestedOutput ?? .copy
    }

    private func captureAndAppend(
        filter: SCContentFilter,
        configuration: SCStreamConfiguration,
        expectedShift: Int? = nil,
    ) async throws -> LongImageStitcher.AppendResult {
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: configuration,
        )
        try Task.checkCancellation()
        diagnosticFrameHandler?(image, expectedShift)
        return try await stitcher.append(image, expectedShift: expectedShift)
    }

    private func postScroll(delta: Int, at point: CGPoint) throws {
        guard let event = CGEvent(
            scrollWheelEvent2Source: CGEventSource(stateID: .combinedSessionState),
            units: .pixel,
            wheelCount: 1,
            wheel1: Int32(clamping: delta * -1),
            wheel2: 0,
            wheel3: 0,
        ) else {
            throw CaptureError.scrollEventCreationFailed
        }
        event.location = point
        event.post(tap: .cgSessionEventTap)
    }

    private static func diagnosticError(_ message: String) -> NSError {
        NSError(
            domain: "AuraShot.ScrollingCapture",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: message],
        )
    }

    private static func requestAccessibilityAccess() -> Bool {
        if AXIsProcessTrustedWithOptions(nil) {
            return true
        }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    private static func message(for error: LongImageStitcher.StitchError) -> String {
        switch error {
        case .alignmentFailed:
            "无法对齐滚动内容，请缩小选区并避开固定或动态区域后重试"
        case .outputLimitExceeded:
            "长截图已达到尺寸上限，请缩短截图范围"
        case .inconsistentFrameSize:
            "捕获区域尺寸发生变化，请保持窗口和显示器布局不变"
        case .analysisFailed, .renderingFailed:
            "长截图图像处理失败，请重试"
        case .noFrames:
            "没有捕获到可输出的画面"
        }
    }

    private func installEscapeMonitor() {
        escapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == Carbon.KeyCode.escape else { return }
            Task { @MainActor in self?.cancel() }
        }
        localEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == Carbon.KeyCode.escape else { return event }
            Task { @MainActor in self?.cancel() }
            return nil
        }
    }

    private func cleanup() {
        if let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
            self.escapeMonitor = nil
        }
        if let localEscapeMonitor {
            NSEvent.removeMonitor(localEscapeMonitor)
            self.localEscapeMonitor = nil
        }
        hud?.close()
        hud = nil
        if let originalCursorCG {
            CGWarpMouseCursorPosition(originalCursorCG)
            self.originalCursorCG = nil
        }
        requestedOutput = nil
        isActive = false
        captureTask = nil
    }
}
