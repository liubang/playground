#if AURASHOT_E2E
    import AppKit
    import ApplicationServices
    import ScreenCaptureKit
    import WebKit

    /// LaunchServices-driven integration probe for the real scrolling pipeline.
    /// Built only into AuraShotDebug (cc.liubang.aurashot.dbg), never production.
    @MainActor
    final class ScrollingCaptureE2E {
        private static var runner: ScrollingCaptureE2E?

        static func startIfRequested() {
            let arguments = CommandLine.arguments
            guard arguments.contains("--scrolling-e2e") || arguments.contains("--scrolling-web-e2e") else {
                return
            }
            let runner = ScrollingCaptureE2E(useWebFixture: arguments.contains("--scrolling-web-e2e"))
            self.runner = runner
            Task { await runner.run() }
        }

        private let controller = ScrollingCaptureController()
        private let directory = URL(fileURLWithPath: "/tmp/aurashot-scrolling-e2e", isDirectory: true)
        private var window: NSWindow?
        private var document: E2EDocumentView?
        private var webView: WKWebView?
        private let useWebFixture: Bool
        private var frameCount = 0
        private var previousFrame: CGImage?
        private var viewportHeight = 0
        private var viewportScale: CGFloat = 1
        private var finished = false

        init(useWebFixture: Bool) {
            self.useWebFixture = useWebFixture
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
                webView.loadHTMLString("""
                <html><head><meta charset="utf-"><style>
                body { margin: 0; color: #202124; background: white; font: 14px -apple-system; }
                .row { box-sizing: border-box; height: 44px; padding: 12px 18px;
                       border-bottom: 1px solid #ddd; white-space: nowrap; font-family: monospace; }
                .row:nth-child(even) { background: #f5f5f5; }
                i { float: right; height: 20px; background: #74b9e8; }
                </style></head><body>\(rows)</body></html>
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
                let document = E2EDocumentView(frame: NSRect(x: 0, y: 0, width: 620, height: 4400))
                scrollView.documentView = document
                window.contentView = scrollView
                window.layoutIfNeeded()
                document.setFrameSize(NSSize(width: scrollView.contentSize.width, height: 4400))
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
            let snapshots = try await ScreenCapture.snapshotAllDisplays(excludingWindowNumbers: [])
            guard let snapshot = snapshots.first(where: { $0.displayID == displayID }) else {
                throw Self.error("E2E 显示器截图缺失")
            }
            let display = DisplayContext(screen: screen, frameNS: screen.frame, snapshot: snapshot)
            let selectionNS = window.convertToScreen(contentView.frame).offsetBy(
                dx: -screen.frame.minX,
                dy: -screen.frame.minY,
            )
            guard var target = ScrollingCaptureTarget(display: display, selection: selectionNS) else {
                throw Self.error("E2E 选区无效: \(selectionNS)")
            }
            target.captureWindowID = CGWindowID(window.windowNumber)
            viewportHeight = target.pixelHeight
            viewportScale = target.scale

            controller.diagnosticFrameHandler = { [weak self] image, expectedShift in
                guard let self else { return }
                if let previousFrame,
                   let diagnostic = try? LongImageStitcher.diagnoseAlignment(
                       previous: previousFrame,
                       current: image,
                       expectedShift: expectedShift,
                   )
                {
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
                save(image, named: String(format: "frame-%02d.png", frameCount))
                previousFrame = image
                frameCount += 1
            }
            controller.diagnosticCompletion = { [weak self] result in
                self?.finish(result)
            }
            controller.start(target: target)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 45_000_000_000)
                self?.finish(.failure(Self.error("E2E 在 45 秒内未完成")))
            }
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
            var status: [String: Any] = [
                "frames": frameCount,
                "scrollY": scrollY,
                "viewportHeight": viewportHeight,
                "fixture": useWebFixture ? "WKWebView" : "NSScrollView",
            ]
            switch result {
            case let .success(image):
                save(image, named: "result.png")
                let expectedHeight = viewportHeight + Int((scrollY * viewportScale).rounded())
                let valid = scrollY > 0
                    && frameCount >= 3
                    && abs(image.height - expectedHeight) <= 2
                status["success"] = valid
                status["expectedHeight"] = expectedHeight
                status["width"] = image.width
                status["height"] = image.height
                if !valid {
                    status["error"] = "输出尺寸、帧数或实际滚动位置不符合预期"
                }
            case let .failure(error):
                status["success"] = false
                status["error"] = error.localizedDescription
            }
            if let data = try? JSONSerialization.data(withJSONObject: status, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: directory.appendingPathComponent("status.json"))
            }
            NSApp.terminate(nil)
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
