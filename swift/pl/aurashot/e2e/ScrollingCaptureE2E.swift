#if AURASHOT_E2E
    import AppKit
    import ApplicationServices
    import ScreenCaptureKit
    import WebKit

    /// LaunchServices-driven integration probe for the real scrolling pipeline.
    /// Built only into AuraShotDebug (cc.liubang.aurashot.dbg), never production.
    @MainActor
    final class ScrollingCaptureE2E {
        private enum Scenario {
            case capture
            case finish
            case cancel
            case noScroll
            case animated
            case sticky
            case outputLimit
        }

        private static var runner: ScrollingCaptureE2E?

        static func startIfRequested() {
            let arguments = CommandLine.arguments
            let configurations: [(flag: String, useWeb: Bool, scenario: Scenario)] = [
                ("--scrolling-e2e", false, .capture),
                ("--scrolling-web-e2e", true, .capture),
                ("--scrolling-finish-e2e", false, .finish),
                ("--scrolling-cancel-e2e", false, .cancel),
                ("--scrolling-static-e2e", false, .noScroll),
                ("--scrolling-animated-web-e2e", true, .animated),
                ("--scrolling-sticky-web-e2e", true, .sticky),
                ("--scrolling-limit-e2e", false, .outputLimit),
            ]
            guard let configuration = configurations.first(where: {
                arguments.contains($0.flag)
            }) else { return }
            let runner = ScrollingCaptureE2E(
                useWebFixture: configuration.useWeb,
                scenario: configuration.scenario,
            )
            self.runner = runner
            Task { await runner.run() }
        }

        private let controller = ScrollingCaptureController()
        private let directory = URL(fileURLWithPath: "/tmp/aurashot-scrolling-e2e", isDirectory: true)
        private var window: NSWindow?
        private var document: E2EDocumentView?
        private var webView: WKWebView?
        private let useWebFixture: Bool
        private let scenario: Scenario
        private var frameCount = 0
        private var previousFrame: CGImage?
        private var currentFrame: CGImage?
        private var viewportHeight = 0
        private var viewportScale: CGFloat = 1
        private var finished = false
        private var captureStartedAt: Date?
        private var nativeScrollPositions: [CGFloat] = []
        private var nativeAlignmentMismatches = 0
        private var finishControlsDisabled = false
        private var lastAppendedHeight = 0
        private var webScrollPositions: [Int: CGFloat] = [:]
        private var appendEvents: [(frame: Int, result: String, shift: Int)] = []

        private init(useWebFixture: Bool, scenario: Scenario) {
            self.useWebFixture = useWebFixture
            self.scenario = scenario
        }

        private func run() async {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {}
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                Settings.shared.borderShadow = false
                guard await Self.requestPermissions() else {
                    finish(.failure(Self.error("屏幕录制或辅助功能权限未在 45 秒内授予")))
                    return
                }
                makeFixtureWindow()
                try await Task.sleep(nanoseconds: 700_000_000)
                try await startCapture()
            } catch {
                finish(.failure(error))
            }
        }

        private static func requestPermissions() async -> Bool {
            if !CGPreflightScreenCaptureAccess() {
                _ = CGRequestScreenCaptureAccess()
            }
            if !AXIsProcessTrustedWithOptions(nil) {
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            }
            for _ in 0 ..< 45 {
                if CGPreflightScreenCaptureAccess(), AXIsProcessTrustedWithOptions(nil) {
                    return true
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            return false
        }

        private func makeFixtureWindow() {
            let screen = NSScreen.screens[0]
            let rect = NSRect(
                x: screen.visibleFrame.minX + 100,
                y: screen.visibleFrame.minY + 80,
                width: 640,
                height: 540,
            )
            let window = NSWindow(
                contentRect: rect,
                styleMask: [.titled],
                backing: .buffered,
                defer: false,
            )
            window.title = "AuraShot Scrolling E2E"
            window.isReleasedWhenClosed = false

            if useWebFixture {
                let webView = WKWebView(frame: NSRect(origin: .zero, size: rect.size))
                webView.autoresizingMask = [.width, .height]
                let rows = (0 ..< 100).map { row in
                    let width = 30 + row % 160
                    return "<div class='row'>Row \(String(format: "%03d", row)) · AuraShot web capture · 唯一内容 \(String(format: "%03d", row))<i style='width:\(width)px'></i></div>"
                }.joined()
                let fixtureStyle: String
                let header: String
                switch scenario {
                case .animated:
                    fixtureStyle = """
                    i { transform-origin: right; animation: pulse 0.35s infinite alternate; }
                    @keyframes pulse { from { transform: scaleX(0.55); opacity: 0.65; }
                                       to { transform: scaleX(1); opacity: 1; } }
                    """
                    header = ""
                case .sticky:
                    fixtureStyle = """
                    .header { box-sizing: border-box; position: sticky; top: 0; z-index: 2;
                              height: 44px; padding: 12px 18px; color: white; background: #276749; }
                    """
                    header = "<div class='header'>AuraShot sticky header · 固定头部</div>"
                default:
                    fixtureStyle = ""
                    header = ""
                }
                webView.loadHTMLString("""
                <html><head><meta charset="utf-"><style>
                body { margin: 0; color: #202124; background: white; font: 14px -apple-system; }
                .row { box-sizing: border-box; height: 44px; padding: 12px 18px;
                       border-bottom: 1px solid #ddd; white-space: nowrap; font-family: monospace; }
                .row:nth-child(even) { background: #f5f5f5; }
                i { float: right; height: 20px; background: #74b9e8; }
                \(fixtureStyle)
                </style></head><body>\(header)\(rows)</body></html>
                """, baseURL: nil)
                window.contentView = webView
                self.webView = webView
            } else {
                let scrollView = NSScrollView(frame: NSRect(origin: .zero, size: rect.size))
                scrollView.autoresizingMask = [.width, .height]
                scrollView.hasVerticalScroller = true
                scrollView.autohidesScrollers = true
                scrollView.borderType = .noBorder
                scrollView.drawsBackground = false
                let documentHeight: CGFloat = switch scenario {
                case .noScroll: scrollView.contentSize.height
                default: 4400
                }
                let document = E2EDocumentView(frame: NSRect(
                    x: 0,
                    y: 0,
                    width: 620,
                    height: documentHeight,
                ))
                scrollView.documentView = document
                window.contentView = scrollView
                window.layoutIfNeeded()
                document.setFrameSize(NSSize(
                    width: scrollView.contentSize.width,
                    height: documentHeight,
                ))
                self.document = document
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            self.window = window
        }

        private func startCapture() async throws {
            guard let window, document != nil || webView != nil, let contentView = window.contentView,
                  let screen = window.screen,
                  let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                  as? CGDirectDisplayID
            else {
                throw Self.error("无法创建 E2E 滚动窗口")
            }
            // The production selection geometry is covered separately. Keep
            // this integration probe focused on the live scrolling pipeline
            // instead of adding an unrelated full-display screenshot (and its
            // multi-display failure modes) before every run.
            let selectionCG = CoordinateSpace.rectToCG(window.convertToScreen(contentView.frame))
            let displayBounds = CGDisplayBounds(displayID)
            let sourceRect = selectionCG.offsetBy(dx: -displayBounds.minX, dy: -displayBounds.minY)
            let scale = screen.backingScaleFactor
            let target = ScrollingCaptureTarget(
                displayID: displayID,
                sourceRect: sourceRect,
                pixelWidth: Int((sourceRect.width * scale).rounded()),
                pixelHeight: Int((sourceRect.height * scale).rounded()),
                scale: scale,
                scrollPointCG: CGPoint(x: selectionCG.midX, y: selectionCG.midY),
                screenFrameNS: screen.frame,
                captureWindowID: CGWindowID(window.windowNumber),
            )
            viewportHeight = target.pixelHeight
            viewportScale = target.scale

            controller.diagnosticFrameHandler = { [weak self] image, expectedShift in
                guard let self else { return }
                currentFrame = image
                if let previousFrame,
                   let diagnostic = try? LongImageStitcher.diagnoseAlignment(
                       previous: previousFrame,
                       current: image,
                       expectedShift: expectedShift,
                   )
                {
                    if let document,
                       let previousPosition = nativeScrollPositions.last,
                       diagnostic.confident
                    {
                        let actualShift = Int(
                            ((document.visibleRect.origin.y - previousPosition) * viewportScale).rounded(),
                        )
                        if abs(diagnostic.bestShift - actualShift) > 2 {
                            nativeAlignmentMismatches += 1
                        }
                    }
                    let text = String(
                        format: "shift=%d best=%.8f second=%.8f stationary=%.8f confident=%@",
                        diagnostic.bestShift,
                        diagnostic.bestScore,
                        diagnostic.secondBest,
                        diagnostic.stationaryScore,
                        diagnostic.confident ? "true" : "false",
                    )
                    try? text.write(
                        to: directory.appendingPathComponent("alignment.txt"),
                        atomically: true,
                        encoding: .utf8,
                    )
                }
                let frameIndex = frameCount
                if let webView {
                    webView.evaluateJavaScript("window.scrollY") { [weak self] value, _ in
                        guard let self else { return }
                        webScrollPositions[frameIndex] = CGFloat((value as? NSNumber)?.doubleValue ?? -1)
                    }
                }
                save(image, named: String(format: "frame-%02d.png", frameIndex))
                frameCount += 1
            }
            controller.diagnosticAppendHandler = { [weak self] result in
                guard let self else { return }
                previousFrame = currentFrame
                if let document {
                    nativeScrollPositions.append(document.visibleRect.origin.y)
                }
                switch result {
                case let .started(totalHeight):
                    lastAppendedHeight = totalHeight
                    appendEvents.append((frame: frameCount - 1, result: "\(result)", shift: 0))
                case let .appended(newPixelHeight, totalHeight):
                    lastAppendedHeight = totalHeight
                    appendEvents.append((
                        frame: frameCount - 1,
                        result: "\(result)",
                        shift: newPixelHeight,
                    ))
                case .unchanged:
                    appendEvents.append((frame: frameCount - 1, result: "\(result)", shift: 0))
                }
            }
            controller.diagnosticCompletion = { [weak self] result in
                self?.finish(result)
            }
            if case .outputLimit = scenario {
                var limits = LongImageStitcher.Limits.default
                limits.maximumHeight = 2400
                controller.diagnosticLimits = limits
            }
            captureStartedAt = Date()
            controller.start(target: target)
            driveInteractionIfNeeded()
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 90_000_000_000)
                self?.finish(.failure(Self.error("E2E 在 90 秒内未完成")))
            }
        }

        private func driveInteractionIfNeeded() {
            let buttonTitle: String
            switch scenario {
            case .finish: buttonTitle = "完成并复制"
            case .cancel: buttonTitle = "取消"
            default: return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                for _ in 0 ..< 200 {
                    if finished {
                        return
                    }
                    if frameCount >= 4 {
                        guard clickHUDButton(title: buttonTitle) else {
                            finish(.failure(Self.error("找不到 HUD 按钮：\(buttonTitle)")))
                            return
                        }
                        return
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                if !finished {
                    finish(.failure(Self.error("等待 HUD 交互时机超时")))
                }
            }
        }

        private func clickHUDButton(title: String) -> Bool {
            for window in NSApp.windows where window is NSPanel {
                guard let contentView = window.contentView,
                      let button = Self.findButton(in: contentView, title: title)
                else { continue }
                button.performClick(nil)
                if case .finish = scenario {
                    finishControlsDisabled = !button.isEnabled
                }
                return true
            }
            return false
        }

        private static func findButton(in view: NSView, title: String) -> NSButton? {
            if let button = view as? NSButton, button.title == title {
                return button
            }
            for child in view.subviews {
                if let button = findButton(in: child, title: title) {
                    return button
                }
            }
            return nil
        }

        private func save(_ image: CGImage, named name: String) {
            guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                return
            }
            try? data.write(to: directory.appendingPathComponent(name))
        }

        private func finish(_ result: Result<CGImage, Error>) {
            guard !finished else { return }
            finished = true
            Task {
                let scrollY = await currentScrollY()
                writeResult(result, scrollY: scrollY)
            }
        }

        private func currentScrollY() async -> CGFloat {
            if let document {
                return document.visibleRect.origin.y
            }
            guard let webView else { return 0 }
            return await withCheckedContinuation { continuation in
                webView.evaluateJavaScript("window.scrollY") { value, _ in
                    let value = (value as? NSNumber)?.doubleValue ?? -1
                    continuation.resume(returning: CGFloat(value))
                }
            }
        }

        private func writeResult(_ result: Result<CGImage, Error>, scrollY: CGFloat) {
            var webAlignmentMismatches = 0
            if useWebFixture {
                var previousPosition: CGFloat = 0
                for event in appendEvents where event.frame > 0 {
                    guard let position = webScrollPositions[event.frame], position >= 0 else {
                        webAlignmentMismatches += 1
                        continue
                    }
                    let actualShift = Int(((position - previousPosition) * viewportScale).rounded())
                    if abs(event.shift - actualShift) > 2 {
                        webAlignmentMismatches += 1
                    }
                    previousPosition = position
                }
            }
            var status: [String: Any] = [
                "driverVersion": 3,
                "scenario": String(describing: scenario),
                "frames": frameCount,
                "scrollY": scrollY,
                "viewportHeight": viewportHeight,
                "fixture": useWebFixture ? "WKWebView" : "NSScrollView",
                "nativeAlignmentMismatches": nativeAlignmentMismatches,
            ]
            if useWebFixture {
                status["webAlignmentMismatches"] = webAlignmentMismatches
                status["appendTrace"] = appendEvents.map { event in
                    let position = webScrollPositions[event.frame] ?? -1
                    return "frame=\(event.frame) scrollY=\(position) \(event.result)"
                }
            }
            if let captureStartedAt {
                let elapsed = Date().timeIntervalSince(captureStartedAt)
                status["seconds"] = (elapsed * 1000).rounded() / 1000
            }
            switch result {
            case let .success(image):
                save(image, named: "result.png")
                let documentHeight = viewportHeight + Int((scrollY * viewportScale).rounded())
                let expectedHeight = if case .outputLimit = scenario {
                    lastAppendedHeight
                } else {
                    documentHeight
                }
                var valid = scrollY > 0
                    && frameCount >= 3
                    && nativeAlignmentMismatches == 0
                    && webAlignmentMismatches == 0
                    && abs(image.height - expectedHeight) <= 2
                switch scenario {
                case .finish:
                    valid = valid && finishControlsDisabled && scrollY < 3860
                case .outputLimit:
                    valid = valid && image.height > viewportHeight
                        && image.height <= 2400 && scrollY < 3860
                case .cancel, .noScroll:
                    valid = false
                default:
                    break
                }
                status["success"] = valid
                status["expectedHeight"] = expectedHeight
                status["width"] = image.width
                status["height"] = image.height
                if case .finish = scenario {
                    status["finishControlsDisabled"] = finishControlsDisabled
                }
                if !valid {
                    status["error"] = "输出尺寸、逐帧位移、交互状态或实际滚动位置不符合预期"
                }
            case let .failure(error):
                let description = Self.describe(error)
                let expectedFailure = switch scenario {
                case .cancel:
                    error is CancellationError && frameCount >= 3
                case .noScroll:
                    description.contains("未检测到页面滚动") && frameCount >= 3
                default:
                    false
                }
                status["success"] = expectedFailure
                if expectedFailure {
                    status["expectedError"] = description
                } else {
                    status["error"] = description
                }
            }
            if let data = try? JSONSerialization.data(withJSONObject: status, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: directory.appendingPathComponent("status.json"))
            }
            NSApp.terminate(nil)
        }

        private static func describe(_ error: Error) -> String {
            if case let ScreenCaptureError.captureFailed(display, underlying) = error {
                return "显示器 \(display) 快照失败：\(underlying?.localizedDescription ?? "未知错误")"
            }
            return "\(type(of: error)): \(error.localizedDescription)"
        }

        private static func error(_ message: String) -> NSError {
            NSError(
                domain: "AuraShot.ScrollingE2E",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: message],
            )
        }
    }

    private final class E2EDocumentView: NSView {
        override var isFlipped: Bool {
            true
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.textBackgroundColor.setFill()
            dirtyRect.fill()
            let rowHeight: CGFloat = 44
            let totalRows = Int((bounds.height / rowHeight).rounded(.up))
            let firstRow = min(totalRows, max(0, Int(dirtyRect.minY / rowHeight)))
            let lastRow = min(totalRows, max(0, Int(dirtyRect.maxY / rowHeight) + 1))
            guard firstRow < lastRow else { return }
            for row in firstRow ..< lastRow {
                let y = CGFloat(row) * rowHeight
                (row.isMultiple(of: 2) ? NSColor.textBackgroundColor : NSColor.underPageBackgroundColor).setFill()
                NSRect(x: 0, y: y, width: bounds.width, height: rowHeight).fill()
                NSColor.separatorColor.setStroke()
                NSBezierPath.strokeLine(from: NSPoint(x: 0, y: y), to: NSPoint(x: bounds.width, y: y))
                let text = String(format: "Row %03d  ·  AuraShot scrolling capture  ·  唯一内容标记 %03d", row, row)
                text.draw(at: NSPoint(x: 18, y: y + 12), withAttributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .medium),
                    .foregroundColor: NSColor.labelColor,
                ])
                NSColor.systemBlue.withAlphaComponent(0.35).setFill()
                NSRect(x: bounds.width - CGFloat(60 + row % 160), y: y + 10, width: CGFloat(30 + row % 160), height: 20).fill()
            }
        }
    }
#endif
