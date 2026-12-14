#if AURASHOT_E2E
    import AppKit
    import ImageIO
    import Vision

    /// LaunchServices-owned P0 acceptance probe. It uses the production
    /// Vision engine, result panel, SelectionView gestures and compositor,
    /// but only synthetic bitmaps/events — no production bundle or TCC grant.
    private final class P0AnnotationWindow: NSWindow {
        override var canBecomeKey: Bool {
            true
        }
    }

    @MainActor
    final class P0E2E {
        private static var runner: P0E2E?
        private let directory = URL(fileURLWithPath: "/tmp/aurashot-p0-e2e", isDirectory: true)
        private var annotationWindow: NSWindow?

        static func startIfRequested() {
            guard CommandLine.arguments.contains("--p0-e2e") else { return }
            let runner = P0E2E()
            self.runner = runner
            Task { await runner.run() }
        }

        private func run() async {
            do {
                try? FileManager.default.removeItem(at: directory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var report: [String: Any] = ["driverVersion": 1]
                let autoSnap = try await verifyAutoSnapPipeline()
                report["autoSnap"] = autoSnap
                let annotation = try verifyAnnotationPipeline()
                report["annotation"] = annotation
                let canvasLiveText = try await verifyCanvasLiveText()
                report["canvasLiveText"] = canvasLiveText
                let toolbarTranslation = try await verifyToolbarTranslation()
                report["toolbarTranslation"] = toolbarTranslation
                let ocr = try await verifyOcrPipeline()
                report["ocr"] = ocr
                let structuredOcr = try await verifyStructuredOcrPipeline()
                report["structuredOcr"] = structuredOcr
                report["success"] = true
                try write(report, name: "status.json")
                NSApp.terminate(nil)
            } catch {
                let report: [String: Any] = [
                    "success": false,
                    "error": "\(type(of: error)): \(error.localizedDescription)",
                ]
                try? write(report, name: "status.json")
                NSApp.terminate(nil)
            }
        }

        private func verifyCanvasLiveText() async throws -> [String: Any] {
            guard let screen = NSScreen.main else { throw failure("没有主屏幕") }
            let size = NSSize(width: 600, height: 200)
            let image = try makeOcrFixture()
            let snapshot = ScreenSnapshot(
                image: image,
                displayID: 1,
                frameCG: CGRect(origin: .zero, size: size),
                scale: 2,
            )
            let display = DisplayContext(
                screen: screen,
                frameNS: NSRect(origin: .zero, size: size),
                snapshot: snapshot,
            )
            let selection = SelectionView(frame: NSRect(origin: .zero, size: size))
            let window = P0AnnotationWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false,
            )
            window.contentView = selection
            annotationWindow = window
            window.makeKeyAndOrderFront(nil)
            selection.arm(canvas: Canvas(displays: [display], windowCandidates: []), display: display)
            drag(selection, in: window, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 580, y: 180))
            let selectedRect = CGRect(x: 20, y: 20, width: 560, height: 160)
            guard selection.currentSelection == selectedRect else {
                throw failure("Live Text 验收选区创建失败：\(String(describing: selection.currentSelection))")
            }
            guard let toolbar = selection.subviews.compactMap({ $0 as? ToolStripView }).first,
                  toolbar.subviews.compactMap({ ($0 as? NSButton)?.toolTip }).contains("高级文字校对 (OCR)")
            else { throw failure("普通截图工具栏缺少高级 OCR 校对入口") }

            let textPoint = CGPoint(x: 200, y: 140)
            click(selection, in: window, at: textPoint, clickCount: 2)
            for _ in 0 ..< 150 where selection.isRecognizingLiveText || selection.currentLiveText == nil {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard selection.isLiveTextActive, !selection.isRecognizingLiveText,
                  let recognized = selection.currentLiveText,
                  recognized.localizedCaseInsensitiveContains("AuraShot"),
                  let initialSelection = selection.currentLiveTextSelection,
                  let initialText = Optional((recognized as NSString).substring(with: initialSelection.textRange)),
                  initialText.localizedCaseInsensitiveContains("AuraShot")
            else {
                throw failure("普通截图双击未选中 AuraShot 文本块：\(selection.currentLiveText ?? "nil")")
            }
            let blocks = selection.currentLiveTextBlocks
            guard let index = blocks.firstIndex(where: {
                $0.text.localizedCaseInsensitiveContains("AuraShot")
            }) else { throw failure("普通截图 Live Text 缺少 AuraShot 几何块") }
            let block = blocks[index]
            let cropSize = selection.currentLiveTextCropSize
            guard let blockViewRect = OcrTextMapper.imageRectToCanvas(
                block.rect,
                selection: selectedRect,
                cropSize: cropSize,
            ) else { throw failure("普通截图 Live Text 坐标转换失败") }
            let startPixel = CGPoint(
                x: block.rect.minX + block.rect.width * 0.25,
                y: block.rect.midY,
            )
            let endPixel = CGPoint(
                x: block.rect.minX + block.rect.width * 0.75,
                y: block.rect.midY,
            )
            let ranges = OcrTextMapper.layout(for: blocks).ranges
            guard let expected = OcrTextMapper.liveTextSelection(
                blocks: blocks,
                ranges: ranges,
                start: startPixel,
                end: endPixel,
            ) else { throw failure("无法计算普通截图 Live Text 预期选区") }
            let expectedText = (recognized as NSString).substring(with: expected.textRange)
            liveTextDrag(
                selection,
                in: window,
                from: CGPoint(
                    x: blockViewRect.minX + blockViewRect.width * 0.25,
                    y: blockViewRect.midY,
                ),
                to: CGPoint(
                    x: blockViewRect.minX + blockViewRect.width * 0.75,
                    y: blockViewRect.midY,
                ),
            )
            guard selection.currentLiveTextSelection?.textRange == expected.textRange,
                  !expectedText.isEmpty,
                  expectedText != block.text
            else {
                let actual = selection.currentLiveTextSelection.map {
                    (recognized as NSString).substring(with: $0.textRange)
                } ?? "nil"
                throw failure("普通截图 Live Text 部分划选错误：expected=\(expectedText), actual=\(actual)")
            }
            window.layoutIfNeeded()
            selection.layoutSubtreeIfNeeded()
            try save(selection, name: "canvas-live-text-selection.png")

            var cancelled = false
            selection.onCancel = { cancelled = true }
            NSPasteboard.general.clearContents()
            guard let copyButton = toolbar.subviews.compactMap({ $0 as? NSButton }).first(where: {
                $0.toolTip == "复制所选文字并关闭 (⏎)"
            }) else { throw failure("Live Text 主复制按钮未切换为文字模式") }
            copyButton.sendAction(copyButton.action, to: copyButton.target)
            guard cancelled, !selection.isLiveTextActive,
                  NSPasteboard.general.string(forType: .string) == expectedText
            else {
                throw failure("普通截图 Live Text 复制或关闭回调错误：\(NSPasteboard.general.string(forType: .string) ?? "nil")")
            }

            click(selection, in: window, at: textPoint, clickCount: 2)
            for _ in 0 ..< 150 where selection.isRecognizingLiveText || selection.currentLiveText == nil {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard selection.currentLiveText != nil,
                  selection.exitLiveText(),
                  !selection.isLiveTextActive,
                  !selection.exitLiveText()
            else { throw failure("Esc 的 Live Text 退出/二次取消语义错误") }
            return [
                "recognized": recognized,
                "doubleClickSelection": initialText,
                "dragSelection": expectedText,
                "clipboard": expectedText,
                "copyClosed": cancelled,
                "escapeConsumedOnce": true,
                "advancedOcrEntry": true,
            ]
        }

        private func verifyToolbarTranslation() async throws -> [String: Any] {
            guard let screen = NSScreen.main else { throw failure("没有主屏幕") }
            let settings = Settings.shared
            let oldProvider = settings.translationProvider
            let oldTarget = settings.translationTarget
            let oldModelPath = settings.translationModelPath
            defer {
                settings.translationProvider = oldProvider
                settings.translationTarget = oldTarget
                settings.translationModelPath = oldModelPath
            }
            settings.translationProvider = .local
            settings.translationTarget = .english
            settings.translationModelPath = try argument(named: "p0-translation-model")
                ?? MllmTranslationEngine.resolveModel()

            let size = NSSize(width: 600, height: 200)
            let image = try makeOcrFixture()
            let snapshot = ScreenSnapshot(
                image: image,
                displayID: 1,
                frameCG: CGRect(origin: .zero, size: size),
                scale: 2,
            )
            let display = DisplayContext(
                screen: screen,
                frameNS: NSRect(origin: .zero, size: size),
                snapshot: snapshot,
            )
            let selection = SelectionView(frame: NSRect(origin: .zero, size: size))
            let window = P0AnnotationWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false,
            )
            window.contentView = selection
            annotationWindow = window
            window.makeKeyAndOrderFront(nil)
            selection.arm(canvas: Canvas(displays: [display], windowCandidates: []), display: display)
            drag(selection, in: window, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 580, y: 180))
            let selectedRect = CGRect(x: 20, y: 20, width: 560, height: 160)
            let expectedCrop = display.cropRectPixels(forSelectionPoints: selectedRect)
            guard selection.currentSelection == selectedRect,
                  let toolbar = selection.subviews.compactMap({ $0 as? ToolStripView }).first,
                  let translateButton = findButton(
                      toolTip: "原位翻译 (Y) · 右键画面切换语言",
                      in: toolbar,
                  )
            else { throw failure("截图工具栏缺少原位翻译入口") }
            guard !NSApp.windows.contains(where: { $0.title == "截图识字" }) else {
                throw failure("工具栏翻译验收开始前已存在 OCR 窗口")
            }

            translateButton.sendAction(translateButton.action, to: translateButton.target)
            try await waitForInPlaceTranslation(selection)
            guard let english = selection.currentInPlaceTranslation,
                  let englishImage = selection.currentTranslatedImage,
                  let overlay = selection.currentTranslationOverlay,
                  let originalBytes = overlay.baseImage?.dataProvider?.data as Data?
            else { throw failure("工具栏翻译结果或原图快照为空") }
            guard selection.isInPlaceTranslationActive,
                  !selection.isTranslatingInPlace,
                  english.contains("2026"),
                  english.range(of: "[A-Za-z]", options: .regularExpression) != nil,
                  !english.contains("[[AT"),
                  englishImage.width == Int(expectedCrop.width),
                  englishImage.height == Int(expectedCrop.height),
                  !NSApp.windows.contains(where: { $0.title == "截图识字" })
            else {
                let windows = NSApp.windows.map(\.title).filter { !$0.isEmpty }
                throw failure(
                    "工具栏英文原位翻译或未开窗约束失败：\(english)；译图 \(englishImage.width)x\(englishImage.height)，预期 \(Int(expectedCrop.width))x\(Int(expectedCrop.height))；窗口 \(windows)",
                )
            }
            guard let primary = toolbar.subviews.compactMap({ $0 as? NSButton }).first(where: {
                $0.attributedTitle.string == "复制译图"
            }) else { throw failure("翻译完成后主按钮未切换为复制译图") }
            try save(englishImage, name: "toolbar-translation-english.png")
            try save(selection, name: "toolbar-translation-overlay.png")

            let mouse = NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1,
            )!
            overlay.mouseDown(with: mouse)
            guard overlay.comparingOriginal else { throw failure("按住译文未进入原图对比") }
            overlay.mouseUp(with: mouse)
            guard !overlay.comparingOriginal else { throw failure("松开鼠标后未恢复译文") }

            let rightClick = NSEvent.mouseEvent(
                with: .rightMouseDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1,
            )!
            guard let menu = overlay.menu(for: rightClick),
                  let chinese = menu.items.first(where: {
                      $0.title == TranslationTarget.chinese.displayName
                  })
            else { throw failure("原位翻译右键菜单缺少中文入口") }
            _ = chinese.target?.perform(chinese.action, with: chinese)
            try await waitForInPlaceTranslation(selection)
            guard let chineseText = selection.currentInPlaceTranslation else {
                throw failure("右键中文重译结果为空")
            }
            guard settings.translationTarget == .chinese,
                  chineseText.contains("2026"),
                  chineseText.range(of: "[\u{4e00}-\u{9fff}]", options: .regularExpression) != nil,
                  selection.currentTranslatedImage != nil,
                  overlay.baseImage?.dataProvider?.data as Data? == originalBytes,
                  !NSApp.windows.contains(where: { $0.title == "截图识字" })
            else { throw failure("右键重译中文或原图保护失败：\(chineseText)") }
            try save(selection.currentTranslatedImage!, name: "toolbar-translation-chinese.png")

            var cancelled = false
            selection.onCancel = { cancelled = true }
            NSPasteboard.general.clearContents()
            guard selection.copyInPlaceTranslationAndFinish(),
                  cancelled,
                  NSPasteboard.general.string(forType: .string) == chineseText,
                  overlay.baseImage?.dataProvider?.data as Data? == originalBytes
            else { throw failure("⇧回车译文文本复制链路失败") }
            guard selection.exitInPlaceTranslation(),
                  !selection.isInPlaceTranslationActive,
                  primary.attributedTitle.string == "复制"
            else { throw failure("退出原位翻译后截图主按钮未恢复") }
            return [
                "provider": TranslationProvider.local.displayName,
                "english": english,
                "chinese": chineseText,
                "clipboard": chineseText,
                "translatedImageSize": "\(englishImage.width)x\(englishImage.height)",
                "originalPreserved": true,
                "resultWindowOpened": false,
                "compareAndTargetMenu": true,
            ]
        }

        private func waitForInPlaceTranslation(_ selection: SelectionView) async throws {
            for _ in 0 ..< 3600 where selection.currentTranslatedImage == nil {
                if !selection.isInPlaceTranslationActive, !selection.isTranslatingInPlace {
                    break
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard selection.isInPlaceTranslationActive,
                  !selection.isTranslatingInPlace,
                  selection.currentTranslatedImage != nil,
                  !(selection.currentInPlaceTranslation ?? "").isEmpty
            else {
                let status = selection.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
                throw failure("工具栏原位翻译超时或失败：\(status)")
            }
        }

        private func verifyOcrPipeline() async throws -> [String: Any] {
            let oldFrame = Settings.shared.ocrWindowFrame
            let oldRatio = Settings.shared.ocrSplitRatio
            let oldTop = Settings.shared.ocrAlwaysOnTop
            let oldProvider = Settings.shared.ocrProvider
            let oldTask = Settings.shared.ocrTask
            defer {
                Settings.shared.ocrWindowFrame = oldFrame
                Settings.shared.ocrSplitRatio = oldRatio
                Settings.shared.ocrAlwaysOnTop = oldTop
                Settings.shared.ocrProvider = oldProvider
                Settings.shared.ocrTask = oldTask
            }
            Settings.shared.ocrWindowFrame = nil
            Settings.shared.ocrSplitRatio = nil
            Settings.shared.ocrAlwaysOnTop = true
            Settings.shared.ocrProvider = .vision
            Settings.shared.ocrTask = .text

            let image = try makeOcrFixture()
            try save(image, name: "ocr-input.png")
            let controller = OcrResultWindowController.shared
            controller.present(image: image, scale: 2)
            for _ in 0 ..< 150 where controller.recognizedText.isEmpty {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            let text = controller.recognizedText
            let blocks = controller.visibleBlocks
            guard text.localizedCaseInsensitiveContains("AuraShot"), text.contains("2026") else {
                throw failure("Vision 未识别出预期英文内容：\(text)")
            }
            guard blocks.count >= 2 else { throw failure("Vision 文本块不足：\(blocks.count)") }
            for block in blocks {
                let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height).insetBy(dx: -2, dy: -2)
                guard bounds.contains(block.rect) else { throw failure("OCR 块坐标越界：\(block.rect)") }
            }
            guard controller.search("2026") == 1 else {
                throw failure("OCR 搜索未命中 2026：\(controller.searchMatchCount)")
            }
            let initialSearchMatches = controller.searchMatchCount
            controller.selectTextBlock(0)
            guard controller.selectedBlockIndex == 0 else { throw failure("OCR 文本块联动定位失败") }

            let locallyEdited = ([blocks[0].text + " 修正"] + blocks.dropFirst().map(\.text)).joined(separator: "\r\n")
            controller.editRecognizedText(locallyEdited)
            guard controller.recognizedText == locallyEdited.replacingOccurrences(of: "\r\n", with: "\n"),
                  controller.visibleBlocks.count == blocks.count
            else {
                throw failure("CRLF 局部编辑后文本或图文块映射异常：\(controller.visibleBlocks.map(\.text))")
            }
            controller.selectTextBlock(1)
            guard controller.selectedBlockIndex == 1,
                  controller.selectedRecognizedText == blocks[1].text
            else {
                throw failure("CRLF 编辑后第二个块选区错误：\(controller.selectedRecognizedText)")
            }
            let secondEdit = ([blocks[0].text + " 修正", blocks[1].text + " 二次"] + blocks.dropFirst(2).map(\.text))
                .joined(separator: "\r\n")
            controller.editRecognizedText(secondEdit)
            controller.selectTextBlock(1)
            guard controller.selectedRecognizedText == blocks[1].text + " 二次" else {
                throw failure("连续 CRLF 编辑后块范围错位：\(controller.selectedRecognizedText)")
            }

            controller.editRecognizedText("AuraShot 双通道 OCR · 中文编辑验收")
            controller.copyText()
            guard NSPasteboard.general.string(forType: .string) == controller.recognizedText else {
                throw failure("编辑后的 OCR 文本未进入剪贴板")
            }
            guard controller.search("编辑验收") == 1 else { throw failure("编辑后的文本无法搜索") }

            try await Task.sleep(nanoseconds: 250_000_000)
            guard let window = NSApp.windows.first(where: { $0.title == "截图识字" }),
                  let content = window.contentView
            else { throw failure("OCR 结果窗口未显示") }
            window.layoutIfNeeded()
            content.layoutSubtreeIfNeeded()
            guard content.subviews.count == 3,
                  let split = content.subviews[1] as? NSSplitView,
                  split.subviews.count == 2
            else { throw failure("OCR 分栏内容层级不完整") }
            let topLine = content.subviews[0].frame
            let bottom = content.subviews[2].frame
            let imagePane = split.subviews[0].frame
            let textPane = split.subviews[1].frame
            guard imagePane.width >= 260, textPane.width >= 260, imagePane.height > 320 else {
                throw failure("OCR 分栏尺寸异常：image=\(imagePane), text=\(textPane)")
            }
            guard abs(bottom.minY - 16) < 1,
                  abs(bottom.height - 32) < 1,
                  abs(topLine.height - 32) < 1,
                  abs(split.frame.minY - bottom.maxY - 12) < 1,
                  abs(topLine.maxY - content.bounds.maxY + 18) < 1
            else { throw failure("OCR 窗口纵向布局异常") }

            split.setPosition(340, ofDividerAt: 0)
            split.layoutSubtreeIfNeeded()
            controller.splitViewDidResizeSubviews(Notification(name: NSSplitView.didResizeSubviewsNotification))
            guard Settings.shared.ocrSplitRatio != nil else { throw failure("分栏位置未持久化") }
            controller.windowDidResize(Notification(name: NSWindow.didResizeNotification))
            guard Settings.shared.ocrWindowFrame == NSStringFromRect(window.frame) else {
                throw failure("窗口位置尺寸未持久化")
            }
            guard let topButton = findButton(named: "置顶", in: content) else {
                throw failure("未找到 OCR 置顶开关")
            }
            topButton.state = .off
            topButton.sendAction(topButton.action, to: topButton.target)
            guard window.level == .normal else { throw failure("取消置顶未生效") }
            topButton.state = .on
            topButton.sendAction(topButton.action, to: topButton.target)
            guard window.level == .floating else { throw failure("恢复置顶未生效") }

            try save(content, name: "ocr-result.png")
            let visibleAfterDeactivation = try await verifyVisibilityAfterDeactivation(window)
            let longImage = try await verifyLongImageOcr(controller: controller)
            return [
                "provider": "vision",
                "text": text,
                "blocks": blocks.count,
                "longImage": longImage,
                "searchMatches": initialSearchMatches,
                "selectedBlock": controller.selectedBlockIndex ?? -1,
                "editedClipboard": NSPasteboard.general.string(forType: .string) ?? "",
                "resultWindowVisible": window.isVisible,
                "visibleAfterDeactivation": visibleAfterDeactivation,
                "imagePane": NSStringFromRect(imagePane),
                "textPane": NSStringFromRect(textPane),
            ]
        }

        /// Optional real-model acceptance. The regular P0 suite stays lightweight;
        /// passing --p0-table-image and --p0-formula-image additionally exercises
        /// the production task popup, PaddleOCR-VL server, result mapping and the
        /// actual copy button. Fixtures are caller-supplied screenshots, not mocks.
        private func verifyStructuredOcrPipeline() async throws -> [String: Any] {
            let tablePath = argument(named: "p0-table-image")
            let formulaPath = argument(named: "p0-formula-image")
            guard tablePath != nil || formulaPath != nil else {
                return ["status": "skipped: structured OCR fixtures not supplied"]
            }
            guard let tablePath, let formulaPath else {
                throw failure("表格和公式 E2E 图片必须同时提供")
            }
            let oldProvider = Settings.shared.ocrProvider
            let oldTask = Settings.shared.ocrTask
            let oldEnginePath = Settings.shared.ocrEnginePath
            defer {
                Settings.shared.ocrProvider = oldProvider
                Settings.shared.ocrTask = oldTask
                Settings.shared.ocrEnginePath = oldEnginePath
            }
            guard let bundledServer = Bundle.main.path(forResource: "mllm_server", ofType: nil) else {
                throw failure("Debug bundle 缺少 mllm_server")
            }
            Settings.shared.ocrEnginePath = bundledServer
            Settings.shared.ocrProvider = .vision
            Settings.shared.ocrTask = .text

            let tableImage = try loadImage(path: tablePath)
            let formulaImage = try loadImage(path: formulaPath)
            try save(tableImage, name: "ocr-table-input.png")
            try save(formulaImage, name: "ocr-formula-input.png")
            let controller = OcrResultWindowController.shared
            controller.present(image: tableImage, scale: 1)
            guard let window = NSApp.windows.first(where: { $0.title == "截图识字" }),
                  let content = window.contentView,
                  let taskPopup = findPopup(titles: OcrTask.allCases.map(\.displayName), in: content),
                  let providerPopup = findPopup(titles: OcrProvider.allCases.map(\.displayName), in: content),
                  let copyButton = findButton(toolTip: "⌘↩ 复制 · Esc 关闭", in: content)
            else { throw failure("结构化 OCR 窗口控件不完整") }
            try await waitForOcr(
                stage: "表格初始 Vision", controller: controller,
                taskPopup: taskPopup, copyButton: copyButton, content: content,
            )
            taskPopup.selectItem(withTitle: OcrTask.automatic.displayName)
            taskPopup.sendAction(taskPopup.action, to: taskPopup.target)
            guard Settings.shared.ocrTask == .automatic, !taskPopup.isEnabled else {
                throw failure("表格自动任务下拉框动作未生效")
            }
            try await waitForOcr(
                stage: "自动表格 Markdown", controller: controller,
                taskPopup: taskPopup, copyButton: copyButton, content: content,
            )
            let markdown = controller.recognizedText
            let markdownLines = markdown.components(separatedBy: "\n")
            guard Settings.shared.ocrTask == .automatic,
                  Settings.shared.ocrProvider == .mllm,
                  providerPopup.selectedItem?.title == OcrProvider.mllm.displayName,
                  copyButton.title == "复制 Markdown",
                  controller.visibleBlocks.count == 1,
                  controller.visibleBlocks[0].kind == .table,
                  markdownLines.count == 5,
                  markdownLines.allSatisfy({ $0.hasPrefix("| ") && $0.hasSuffix(" |") }),
                  markdownLines[1].contains("---"),
                  ["观测站点", "松林入口", "北岭垭口", "山脊终点", "1380 m", "12.8 km"]
                  .allSatisfy({ markdown.contains($0) }),
                  !markdown.contains("<fcel>"), !markdown.contains("<nl>"), !markdown.contains("▁")
            else { throw failure("表格自动识别 UI/模型/Markdown 验收失败：\(markdown)") }
            NSPasteboard.general.clearContents()
            copyButton.sendAction(copyButton.action, to: copyButton.target)
            let tableClipboard = NSPasteboard.general.string(forType: .string) ?? ""
            guard tableClipboard == markdown else {
                throw failure("复制 Markdown 按钮与结果不一致：\(tableClipboard)")
            }
            window.layoutIfNeeded()
            content.layoutSubtreeIfNeeded()
            try save(content, name: "ocr-table-result.png")
            let translation = try await verifyTranslationPipeline(
                controller: controller,
                content: content,
                markdown: markdown,
                copyButton: copyButton,
            )

            Settings.shared.ocrProvider = .vision
            Settings.shared.ocrTask = .text
            controller.present(image: formulaImage, scale: 1)
            try await waitForOcr(
                stage: "公式初始 Vision", controller: controller,
                taskPopup: taskPopup, copyButton: copyButton, content: content,
            )
            taskPopup.selectItem(withTitle: OcrTask.automatic.displayName)
            taskPopup.sendAction(taskPopup.action, to: taskPopup.target)
            guard Settings.shared.ocrTask == .automatic, !taskPopup.isEnabled else {
                throw failure("公式自动任务下拉框动作未生效")
            }
            try await waitForOcr(
                stage: "自动公式 LaTeX", controller: controller,
                taskPopup: taskPopup, copyButton: copyButton, content: content,
            )
            let latex = controller.recognizedText
            window.layoutIfNeeded()
            content.layoutSubtreeIfNeeded()
            try save(content, name: "ocr-formula-result.png")
            guard Settings.shared.ocrTask == .automatic,
                  Settings.shared.ocrProvider == .mllm,
                  providerPopup.selectedItem?.title == OcrProvider.mllm.displayName,
                  copyButton.title == "复制 LaTeX",
                  controller.visibleBlocks.count == 1,
                  controller.visibleBlocks[0].kind == .formula,
                  ["\\sigma", "\\frac", "\\sum"].allSatisfy({ latex.contains($0) }),
                  latex.contains("z_i") || latex.contains("z_{i}"),
                  latex.contains("z_j") || latex.contains("z_{j}"),
                  !latex.hasPrefix("$$"), !latex.hasPrefix("\\["), !latex.hasPrefix("\\("),
                  !latex.contains("```"), !latex.contains("<nl>"), !latex.contains("▁")
            else { throw failure("公式自动识别 UI/模型/LaTeX 验收失败：\(latex)") }
            NSPasteboard.general.clearContents()
            copyButton.sendAction(copyButton.action, to: copyButton.target)
            let formulaClipboard = NSPasteboard.general.string(forType: .string) ?? ""
            guard formulaClipboard == latex else {
                throw failure("复制 LaTeX 按钮与结果不一致：\(formulaClipboard)")
            }
            window.layoutIfNeeded()
            content.layoutSubtreeIfNeeded()
            try save(content, name: "ocr-formula-result.png")

            Settings.shared.ocrTask = .automatic
            try controller.present(image: makeOcrFixture(), scale: 1)
            try await waitForOcr(
                stage: "自动普通文本", controller: controller,
                taskPopup: taskPopup, copyButton: copyButton, content: content,
            )
            let plainText = controller.recognizedText
            guard Settings.shared.ocrTask == .automatic,
                  copyButton.title == "复制文本" || copyButton.title == "复制 文本",
                  controller.visibleBlocks.allSatisfy({ $0.kind == .text }),
                  plainText.contains("AuraShot"), plainText.contains("OCR"),
                  !plainText.hasPrefix("|")
            else { throw failure("普通文本被自动模式误判：\(plainText)") }
            NSPasteboard.general.clearContents()
            copyButton.sendAction(copyButton.action, to: copyButton.target)
            let plainClipboard = NSPasteboard.general.string(forType: .string) ?? ""
            guard plainClipboard == plainText else {
                throw failure("自动普通文本复制结果不一致：\(plainClipboard)")
            }
            return [
                "status": "passed",
                "table": [
                    "provider": providerPopup.selectedItem?.title ?? "",
                    "copyButton": "复制 Markdown",
                    "markdown": markdown,
                    "clipboard": tableClipboard,
                    "translation": translation,
                ],
                "formula": [
                    "copyButton": "复制 LaTeX",
                    "latex": latex,
                    "clipboard": formulaClipboard,
                ],
                "plainText": [
                    "copyButton": copyButton.title,
                    "text": plainText,
                    "clipboard": plainClipboard,
                ],
            ]
        }

        private func verifyTranslationPipeline(
            controller: OcrResultWindowController,
            content: NSView,
            markdown: String,
            copyButton: NSButton,
        ) async throws -> [String: Any] {
            let settings = Settings.shared
            let oldProvider = settings.translationProvider
            let oldTarget = settings.translationTarget
            let oldModelPath = settings.translationModelPath
            defer {
                settings.translationProvider = oldProvider
                settings.translationTarget = oldTarget
                settings.translationModelPath = oldModelPath
            }
            let modelPath = try argument(named: "p0-translation-model") ?? MllmTranslationEngine.resolveModel()
            guard let targetPopup = findPopup(titles: TranslationTarget.allCases.map(\.displayName), in: content),
                  let translateButton = findButton(toolTip: "翻译选中文本；未选中时翻译全文。公式不翻译", in: content),
                  let mode = findSegmentedControl(labels: ["原文", "译文"], in: content),
                  let textView = findTextView(in: content)
            else { throw failure("翻译窗口控件不完整") }
            settings.translationProvider = .local
            settings.translationTarget = .english
            settings.translationModelPath = modelPath
            targetPopup.selectItem(withTitle: TranslationTarget.english.displayName)
            targetPopup.sendAction(targetPopup.action, to: targetPopup.target)
            translateButton.sendAction(translateButton.action, to: translateButton.target)
            try await waitForTranslation(
                stage: "本地表格全文", controller: controller,
                translateButton: translateButton, content: content,
            )
            let tableTranslation = controller.translationText
            let originalBlocks = controller.visibleBlocks
            guard controller.showingTranslation,
                  controller.displayedText == tableTranslation,
                  controller.recognizedText == markdown,
                  controller.visibleBlocks.map(\.text) == originalBlocks.map(\.text),
                  controller.visibleBlocks.map(\.rect) == originalBlocks.map(\.rect),
                  !textView.isEditable,
                  tableTranslation.range(of: "[A-Za-z]", options: .regularExpression) != nil,
                  !tableTranslation.contains("[[AT"),
                  TranslationProtection.make(markdown, kind: .markdownTable)
                  .hasSameStructure(as: tableTranslation)
            else { throw failure("本地表格翻译或原文保护失败：\(tableTranslation)") }
            NSPasteboard.general.clearContents()
            copyButton.sendAction(copyButton.action, to: copyButton.target)
            let tableClipboard = NSPasteboard.general.string(forType: .string) ?? ""
            guard copyButton.title == "复制译文", tableClipboard == tableTranslation else {
                throw failure("表格全文译文复制不完整：\(tableClipboard)")
            }
            windowScreenshot(content, name: "ocr-table-translation.png")

            mode.selectedSegment = 0
            mode.sendAction(mode.action, to: mode.target)
            guard !controller.showingTranslation,
                  controller.displayedText == markdown,
                  controller.recognizedText == markdown,
                  textView.isEditable,
                  textView.selectedRange().length == 0
            else { throw failure("译文切回原文后状态或选区错误") }
            mode.selectedSegment = 1
            mode.sendAction(mode.action, to: mode.target)
            guard controller.showingTranslation, controller.displayedText == tableTranslation else {
                throw failure("原文切回译文后内容错误")
            }
            mode.selectedSegment = 0
            mode.sendAction(mode.action, to: mode.target)

            let selection = (markdown as NSString).range(of: "松林入口")
            guard selection.location != NSNotFound else { throw failure("选区翻译源文本不存在") }
            textView.setSelectedRange(selection)
            translateButton.sendAction(translateButton.action, to: translateButton.target)
            try await waitForTranslation(
                stage: "本地表格选区", controller: controller,
                translateButton: translateButton, content: content,
            )
            let selectionTranslation = controller.translationText
            guard selectionTranslation != tableTranslation,
                  selectionTranslation.lowercased().contains("pine")
                  || selectionTranslation.lowercased().contains("forest")
                  || selectionTranslation.lowercased().contains("entrance"),
                  controller.recognizedText == markdown,
                  controller.visibleBlocks.map(\.text) == originalBlocks.map(\.text),
                  controller.visibleBlocks.map(\.rect) == originalBlocks.map(\.rect),
                  textView.selectedRange().length == 0
            else { throw failure("表格选区翻译错误：\(selectionTranslation)") }
            NSPasteboard.general.clearContents()
            copyButton.sendAction(copyButton.action, to: copyButton.target)
            let selectionClipboard = NSPasteboard.general.string(forType: .string) ?? ""
            guard selectionClipboard == selectionTranslation else {
                throw failure("选区译文复制不完整：\(selectionClipboard)")
            }

            let compatibleTranslation = try await OpenAICompatibleTranslationClient(
                baseURL: URL(string: "http://127.0.0.1:8311/v1")!,
                model: "local-translation",
                apiKey: "e2e-not-a-secret",
                timeout: 120,
            ).translate(
                text: "AuraShot protects privacy.",
                target: .chinese,
                protected: false,
            )
            guard compatibleTranslation.range(
                of: "[\u{4e00}-\u{9fff}]",
                options: .regularExpression,
            ) != nil else { throw failure("OpenAI 兼容链路英译中失败：\(compatibleTranslation)") }
            return [
                "provider": TranslationProvider.local.displayName,
                "model": URL(fileURLWithPath: modelPath).lastPathComponent,
                "table": tableTranslation,
                "tableClipboard": tableClipboard,
                "selectionSource": "松林入口",
                "selection": selectionTranslation,
                "selectionClipboard": selectionClipboard,
                "originalPreserved": controller.recognizedText == markdown,
                "openAICompatibleChinese": compatibleTranslation,
            ]
        }

        private func waitForTranslation(
            stage: String,
            controller: OcrResultWindowController,
            translateButton: NSButton,
            content: NSView,
        ) async throws {
            for _ in 0 ..< 3600 where !controller.showingTranslation {
                if translateButton.title == "翻译" {
                    break
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard controller.showingTranslation, !controller.translationText.isEmpty else {
                let status = labels(in: content).joined(separator: " | ")
                try? save(content, name: "ocr-translation-failure.png")
                throw failure("\(stage) 翻译超时或失败：\(status)")
            }
        }

        private func windowScreenshot(_ content: NSView, name: String) {
            content.layoutSubtreeIfNeeded()
            try? save(content, name: name)
        }

        private func waitForOcr(
            stage: String,
            controller: OcrResultWindowController,
            taskPopup: NSPopUpButton,
            copyButton: NSButton,
            content: NSView,
        ) async throws {
            for _ in 0 ..< 2400 where !taskPopup.isEnabled {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard taskPopup.isEnabled, copyButton.isEnabled, !controller.recognizedText.isEmpty else {
                let status = labels(in: content).joined(separator: " | ")
                try? save(content, name: "ocr-structured-failure.png")
                throw failure("\(stage) 识别超时或失败：\(status)；结果：\(controller.recognizedText)")
            }
        }

        private func labels(in view: NSView) -> [String] {
            let own = (view as? NSTextField)?.stringValue
            return (own.map { [$0] } ?? []) + view.subviews.flatMap(labels(in:))
        }

        private func argument(named name: String) -> String? {
            let prefix = "--\(name)="
            return CommandLine.arguments.first(where: { $0.hasPrefix(prefix) }).map {
                String($0.dropFirst(prefix.count))
            }
        }

        private func loadImage(path: String) throws -> CGImage {
            let url = URL(fileURLWithPath: path)
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else { throw failure("无法读取 E2E 图片：\(path)") }
            return image
        }

        private func verifyLongImageOcr(controller: OcrResultWindowController) async throws -> [String: Any] {
            let image = try makeBitmap(width: 1000, height: 3000) { rect in
                NSColor.white.setFill()
                rect.fill()
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 48, weight: .semibold),
                    .foregroundColor: NSColor.black,
                ]
                "LongStart 100".draw(at: CGPoint(x: 60, y: 2850), withAttributes: attributes)
                "LongMiddle 1500".draw(at: CGPoint(x: 60, y: 1450), withAttributes: attributes)
                "LongOverlap 1900".draw(at: CGPoint(x: 60, y: 1050), withAttributes: attributes)
                "LongEnd 2900".draw(at: CGPoint(x: 60, y: 100), withAttributes: attributes)
            }
            try save(image, name: "ocr-long-input.png")
            let blocks = try await VisionOcrEngine().recognize(image)
            for expected in ["LongStart", "LongMiddle", "LongOverlap", "LongEnd"] {
                let count = blocks.filter { $0.text.localizedCaseInsensitiveContains(expected) }.count
                guard count == 1 else {
                    throw failure("长图 OCR \(expected) 命中次数为 \(count)：\(blocks.map(\.text))")
                }
            }
            let refinedBlocks = blocks.map {
                $0.text.replacingOccurrences(of: "LongMiddle 1500", with: "LongMiddle 1500 修正")
            }
            let refinedText = refinedBlocks.joined(separator: "\n")
            let aligned = MllmOcrEngine.align(visionBlocks: blocks, refinedText: refinedText, image: image)
            guard aligned.count == blocks.count,
                  aligned.map(\.text) == refinedBlocks
            else { throw failure("mllm 修正文本未对齐到正确的 Vision 几何：\(aligned.map(\.text))") }
            for (original, refined) in zip(blocks, aligned) where original.rect != refined.rect {
                throw failure("mllm 文本对齐改变了几何框：\(original.rect) -> \(refined.rect)")
            }
            guard let correctedTarget = blocks.firstIndex(where: { $0.text.contains("LongMiddle") }) else {
                throw failure("缺少 mllm 对齐目标块")
            }
            let splitRefinedText = refinedText.replacingOccurrences(
                of: "LongMiddle 1500 修正",
                with: "LongMiddle\n1500 修正",
            )
            let splitAligned = MllmOcrEngine.align(visionBlocks: blocks, refinedText: splitRefinedText, image: image)
            guard OcrTextMapper.layout(for: splitAligned).text == splitRefinedText,
                  splitAligned.contains(where: {
                      $0.text.contains("1500 修正") && $0.rect.intersects(blocks[correctedTarget].rect)
                  })
            else { throw failure("mllm 拆行对齐丢失文本或偏离目标几何：\(splitAligned.map(\.text))") }

            controller.present(image: image, scale: 1)
            for _ in 0 ..< 150 where controller.visibleBlocks.count < 4 {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard controller.visibleBlocks.count >= 4 else {
                throw failure("长图结果窗未完成识别：\(controller.recognizedText)")
            }
            guard let window = NSApp.windows.first(where: { $0.title == "截图识字" }),
                  let preview = controller.previewDocumentView
            else { throw failure("长图预览视图不存在") }
            window.layoutIfNeeded()
            guard controller.previewMode == .fitWidth,
                  controller.previewContentSize.height > controller.previewVisibleRect.height
            else {
                throw failure("长图未默认适应宽度并产生纵向滚动：mode=\(controller.previewMode), content=\(controller.previewContentSize), visible=\(controller.previewVisibleRect)")
            }

            controller.setPreviewZoom(.actualSize)
            guard abs(controller.previewScale - 1) < 0.001 else {
                throw failure("100% 预览缩放异常：\(controller.previewScale)")
            }
            controller.setPreviewZoom(.fitWindow)
            guard controller.previewScale < 0.5 else {
                throw failure("长图适应窗口缩放异常：\(controller.previewScale)")
            }
            guard let target = controller.visibleBlocks.firstIndex(where: {
                $0.text.localizedCaseInsensitiveContains("LongMiddle")
            }) else { throw failure("长图结果窗缺少中间文本块") }
            controller.setPreviewZoom(.fitWidth)
            controller.selectTextBlock(0)
            try await Task.sleep(nanoseconds: 100_000_000)
            let topVisibleRect = controller.previewVisibleRect
            controller.selectTextBlock(target)
            try await Task.sleep(nanoseconds: 150_000_000)
            var targetRect = controller.previewRectForBlock(target)
            guard !targetRect.isNull,
                  controller.previewVisibleRect.intersects(targetRect),
                  abs(controller.previewVisibleRect.minY - topVisibleRect.minY) > 1
            else {
                throw failure("点击文本块后原图未滚动到对应位置：rect=\(targetRect), visible=\(controller.previewVisibleRect)")
            }

            let windowPoint = preview.convert(CGPoint(x: targetRect.midX, y: targetRect.midY), to: nil)
            guard let event = NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: windowPoint,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 2,
                pressure: 1,
            ) else { throw failure("无法构造长图文本块双击事件") }
            preview.mouseDown(with: event)
            try await Task.sleep(nanoseconds: 150_000_000)
            targetRect = controller.previewRectForBlock(target)
            guard controller.selectedBlockIndex == target,
                  controller.previewMode == .custom,
                  controller.previewScale >= 1,
                  controller.previewVisibleRect.intersects(targetRect)
            else {
                throw failure("双击文本块未放大定位：selected=\(String(describing: controller.selectedBlockIndex)), scale=\(controller.previewScale), rect=\(targetRect), visible=\(controller.previewVisibleRect)")
            }
            let doubleClickScale = controller.previewScale

            let liveBlock = controller.visibleBlocks[target]
            let startPixel = CGPoint(
                x: liveBlock.rect.minX + liveBlock.rect.width * 0.25,
                y: liveBlock.rect.midY,
            )
            let endPixel = CGPoint(
                x: liveBlock.rect.minX + liveBlock.rect.width * 0.75,
                y: liveBlock.rect.midY,
            )
            let liveLayout = OcrTextMapper.layout(for: controller.visibleBlocks)
            guard let expectedSelection = OcrTextMapper.liveTextSelection(
                blocks: controller.visibleBlocks,
                ranges: liveLayout.ranges,
                start: startPixel,
                end: endPixel,
            ) else { throw failure("无法计算 Live Text 预期选区") }
            let expectedLiveText = (controller.recognizedText as NSString).substring(
                with: expectedSelection.textRange,
            )
            liveTextDrag(
                preview,
                in: window,
                from: CGPoint(x: targetRect.minX + targetRect.width * 0.25, y: targetRect.midY),
                to: CGPoint(x: targetRect.minX + targetRect.width * 0.75, y: targetRect.midY),
            )
            guard controller.selectedRecognizedText == expectedLiveText,
                  !expectedLiveText.isEmpty,
                  expectedLiveText != liveBlock.text,
                  controller.selectedBlockIndex == target
            else {
                throw failure("Live Text 原图划选未同步右侧文本：expected=\(expectedLiveText), actual=\(controller.selectedRecognizedText)")
            }
            try save(preview, name: "live-text-selection.png")
            liveTextDrag(
                preview,
                in: window,
                from: CGPoint(x: targetRect.midX, y: targetRect.midY),
                to: CGPoint(x: targetRect.midX, y: targetRect.midY),
            )
            guard controller.selectedRecognizedText == liveBlock.text else {
                throw failure("Live Text 接入后单击不再选择完整文本块：\(controller.selectedRecognizedText)")
            }
            controller.present(image: image, scale: 1)
            guard abs(controller.previewVisibleRect.maxY - controller.previewContentSize.height) < 1.5 else {
                throw failure("复用窗口展示新长图时未立即回到阅读起点：visible=\(controller.previewVisibleRect), content=\(controller.previewContentSize)")
            }
            for _ in 0 ..< 150 where controller.visibleBlocks.count < 4 {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard controller.visibleBlocks.count >= 4 else {
                throw failure("第二次长图识别未完成：\(controller.recognizedText)")
            }
            return [
                "blocks": blocks.count,
                "alignedBlocks": aligned.count,
                "splitAlignedBlocks": splitAligned.count,
                "defaultMode": "fitWidth",
                "actualScale": 1,
                "doubleClickScale": doubleClickScale,
                "selectedMiddleBlock": target,
                "liveTextSelection": expectedLiveText,
            ]
        }

        private func findButton(named title: String, in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == title {
                return button
            }
            for child in view.subviews {
                if let match = findButton(named: title, in: child) {
                    return match
                }
            }
            return nil
        }

        private func findButton(toolTip: String, in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.toolTip == toolTip {
                return button
            }
            for child in view.subviews {
                if let match = findButton(toolTip: toolTip, in: child) {
                    return match
                }
            }
            return nil
        }

        private func findPopup(titles: [String], in view: NSView) -> NSPopUpButton? {
            if let popup = view as? NSPopUpButton, popup.itemTitles == titles {
                return popup
            }
            for child in view.subviews {
                if let match = findPopup(titles: titles, in: child) {
                    return match
                }
            }
            return nil
        }

        private func findSegmentedControl(labels: [String], in view: NSView) -> NSSegmentedControl? {
            if let control = view as? NSSegmentedControl,
               (0 ..< control.segmentCount).map({ control.label(forSegment: $0) ?? "" }) == labels
            {
                return control
            }
            for child in view.subviews {
                if let match = findSegmentedControl(labels: labels, in: child) {
                    return match
                }
            }
            return nil
        }

        private func findTextView(in view: NSView) -> NSTextView? {
            if let textView = view as? NSTextView {
                return textView
            }
            for child in view.subviews {
                if let match = findTextView(in: child) {
                    return match
                }
            }
            return nil
        }

        private func verifyVisibilityAfterDeactivation(_ window: NSWindow) async throws -> Bool {
            guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else {
                throw failure("无法找到 Finder，不能执行失活验收")
            }
            guard finder.activate(options: [.activateAllWindows]) else {
                throw failure("无法激活 Finder，不能执行失活验收")
            }
            for _ in 0 ..< 50 where NSApp.isActive {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            let deactivated = !NSApp.isActive
            defer { NSApp.activate(ignoringOtherApps: true) }
            guard deactivated else {
                throw failure("Finder 已请求激活，但 AuraShot 未失活，验收无效")
            }
            guard window.isVisible else {
                throw failure("AuraShot 失活后 OCR 窗口被隐藏（hidesOnDeactivate=\(window.hidesOnDeactivate)）")
            }
            // WindowServer publishes occlusion changes asynchronously after the
            // active application switches. Poll the same visibility requirement
            // instead of treating a transient stale state as a real occlusion.
            for _ in 0 ..< 40 where !window.occlusionState.contains(.visible) {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            guard window.occlusionState.contains(.visible) else {
                throw failure("OCR 窗口失活后被遮挡：level=\(window.level.rawValue), frame=\(window.frame), occlusion=\(window.occlusionState.rawValue)")
            }
            return true
        }

        private func verifyAutoSnapPipeline() async throws -> [String: Any] {
            guard let screen = NSScreen.main else { throw failure("没有主屏幕") }
            let size = NSSize(width: 600, height: 400)
            let image = try makeBitmap(width: 1200, height: 800) { rect in
                NSColor.windowBackgroundColor.setFill()
                rect.fill()
            }
            let snapshot = ScreenSnapshot(
                image: image, displayID: 1,
                frameCG: CGRect(origin: .zero, size: size), scale: 2,
            )
            let display = DisplayContext(
                screen: screen, frameNS: NSRect(origin: .zero, size: size), snapshot: snapshot,
            )
            let rootRect = CGRect(x: 40, y: 40, width: 520, height: 300)
            let containerRect = CGRect(x: 60, y: 60, width: 440, height: 240)
            let leafRect = CGRect(x: 90, y: 90, width: 140, height: 100)
            let candidate = WindowCandidate(
                frameCG: CoordinateSpace.rectToCG(rootRect), ownerPID: 1, ownerName: "Fixture",
            )
            let window = OverlayWindow(screen: screen) {}
            window.setFrameOrigin(CGPoint(x: -10000, y: -10000))
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil) }
            window.arm(
                canvas: Canvas(displays: [display], windowCandidates: [candidate]),
                display: display,
                onConfirm: {}, onSave: {}, onOcr: {}, onScrolling: {}, onPin: {},
                scrollingConfirmation: false,
            )
            let selection = window.selectionView
            let point = CGPoint(x: 120, y: 120)
            move(selection, in: window, to: point)
            guard selection.currentAutoSnapRect == rootRect, selection.currentAutoSnapDepth == 1 else {
                throw failure("窗口级 hover 吸附失败：\(String(describing: selection.currentAutoSnapRect))")
            }
            let hierarchy = AutoSnapNode(rect: rootRect, name: "Fixture", children: [
                AutoSnapNode(rect: containerRect, name: "Container", children: [
                    AutoSnapNode(rect: leafRect, name: "Leaf"),
                ]),
            ])
            guard selection.applyAutoSnapHierarchy(hierarchy, rootIndex: 0, pointer: point),
                  selection.currentAutoSnapRect == rootRect
            else { throw failure("异步 AX 层级到达后不应自动改变窗口预览") }
            guard !selection.applyAutoSnapHierarchy(hierarchy, rootIndex: 0, pointer: CGPoint(x: 550, y: 350)) else {
                throw failure("光标离开后的过期 AX 结果未被拒绝")
            }
            selection.handleGlobalMouse(
                pointCG: CoordinateSpace.pointToCG(point), type: .scrollWheel,
                clickCount: 0, shift: false, scrollDelta: 1,
            )
            guard selection.currentAutoSnapRect == containerRect, selection.currentAutoSnapDepth == 2 else {
                throw failure("滚轮未进入容器层级：\(String(describing: selection.currentAutoSnapRect))")
            }
            selection.handleGlobalMouse(
                pointCG: CoordinateSpace.pointToCG(point), type: .scrollWheel,
                clickCount: 0, shift: false, scrollDelta: 1,
            )
            guard selection.currentAutoSnapRect == leafRect, selection.currentAutoSnapDepth == 3 else {
                throw failure("滚轮未进入叶子层级：\(String(describing: selection.currentAutoSnapRect))")
            }
            key(window, characters: "[", keyCode: 33)
            guard selection.currentAutoSnapRect == containerRect, selection.currentAutoSnapDepth == 2 else {
                throw failure("[ 未返回父层级")
            }
            key(window, characters: "]", keyCode: 30)
            guard selection.currentAutoSnapRect == leafRect, selection.currentAutoSnapDepth == 3 else {
                throw failure("] 未重新进入子层级")
            }
            try save(selection, name: "auto-snap-overlay.png")
            click(selection, in: window, at: point)
            guard selection.currentSelection == leafRect else {
                throw failure("单击选区与 hover 层级不一致：\(String(describing: selection.currentSelection))")
            }
            let accessibility = try await verifyRealAccessibilityHierarchy()
            return [
                "gesture": "hover/async-install/wheel/parent-key/child-key/click",
                "selectedRect": NSStringFromRect(leafRect),
                "accessibility": accessibility,
            ]
        }

        private func verifyRealAccessibilityHierarchy() async throws -> String {
            guard AXIsProcessTrustedWithOptions(nil), let screen = NSScreen.main else {
                return "skipped: Accessibility permission unavailable"
            }
            let frame = NSRect(
                x: screen.visibleFrame.minX + 80, y: screen.visibleFrame.minY + 100,
                width: 420, height: 240,
            )
            let window = P0AnnotationWindow(
                contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false,
            )
            window.title = "AuraShot AX Fixture"
            let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
            let button = NSButton(title: "Snap child", target: nil, action: nil)
            button.frame = NSRect(x: 40, y: 60, width: 160, height: 48)
            content.addSubview(button)
            window.contentView = content
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            try await Task.sleep(nanoseconds: 250_000_000)
            let candidate = WindowCandidate(
                frameCG: CoordinateSpace.rectToCG(window.frame),
                ownerPID: ProcessInfo.processInfo.processIdentifier,
                ownerName: "AuraShot E2E",
            )
            guard let hierarchy = WindowGeometry.accessibilityHierarchy(for: candidate) else {
                throw failure("真实 AX 窗口匹配失败")
            }
            guard !hierarchy.children.isEmpty else { throw failure("真实 AX 子层级为空") }
            guard hierarchy.children.allSatisfy({ hierarchy.rect.insetBy(dx: -1, dy: -1).contains($0.rect) }) else {
                throw failure("真实 AX 子节点越过容器边界")
            }
            return "passed: \(hierarchy.children.count) direct children"
        }

        private func verifyAnnotationPipeline() throws -> [String: Any] {
            let size = NSSize(width: 600, height: 400)
            let image = try makeBitmap(width: 1200, height: 800) { rect in
                NSColor(white: 0.94, alpha: 1).setFill()
                rect.fill()
            }
            guard let screen = NSScreen.main else { throw failure("没有主屏幕") }
            let snapshot = ScreenSnapshot(
                image: image, displayID: 1,
                frameCG: CGRect(origin: .zero, size: size), scale: 2,
            )
            let display = DisplayContext(
                screen: screen, frameNS: NSRect(origin: .zero, size: size), snapshot: snapshot,
            )
            let canvas = Canvas(displays: [display], windowCandidates: [])
            let selection = SelectionView(frame: NSRect(origin: .zero, size: size))
            let window = P0AnnotationWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height),
                styleMask: [.borderless], backing: .buffered, defer: false,
            )
            window.contentView = selection
            annotationWindow = window
            window.makeKeyAndOrderFront(nil)
            selection.arm(canvas: canvas, display: display)

            drag(selection, in: window, from: CGPoint(x: 40, y: 40), to: CGPoint(x: 560, y: 340))
            guard selection.currentSelection == CGRect(x: 40, y: 40, width: 520, height: 300) else {
                throw failure("选区手势未得到预期矩形：\(String(describing: selection.currentSelection))")
            }
            selection.setTool(.rectangle)
            drag(selection, in: window, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 200, y: 180))
            guard let original = selection.currentAnnotations.first else { throw failure("矩形标注未创建") }

            selection.setTool(nil)
            drag(selection, in: window, from: CGPoint(x: 150, y: 140), to: CGPoint(x: 175, y: 160))
            guard let moved = selection.currentAnnotations.first,
                  moved.start == original.start + CGPoint(x: 25, y: 20)
            else { throw failure("已有标注拖动未生效") }
            selection.undoAnnotation()
            guard selection.currentAnnotations.first == original else { throw failure("移动撤销未恢复原位置") }
            selection.redoAnnotation()
            guard selection.currentAnnotations.first == moved else { throw failure("移动重做未恢复目标位置") }

            guard let originalSelection = selection.currentSelection,
                  let toolbar = selection.subviews.compactMap({ $0 as? ToolStripView }).first
            else { throw failure("选区或工具栏不存在") }
            let originalToolbarFrame = toolbar.frame
            drag(selection, in: window, from: CGPoint(x: 400, y: 300), to: CGPoint(x: 430, y: 320))
            guard selection.currentSelection != originalSelection, toolbar.frame != originalToolbarFrame else {
                throw failure("选区移动未生效")
            }
            selection.undoAnnotation()
            guard selection.currentSelection == originalSelection,
                  selection.currentAnnotations.first == moved,
                  toolbar.frame == originalToolbarFrame
            else { throw failure("选区移动撤销未同步恢复选区、标注和工具栏") }
            selection.undoAnnotation()
            let advanced = try verifyAdvancedAnnotationEditing(selection, in: window)

            let crop = display.cropRectPixels(forSelectionPoints: selection.currentSelection!)
            guard let base = image.cropping(to: crop), let output = ImageCompositor.composite(
                base: base, crop: crop, imageHeight: image.height, scale: 2,
                annotations: selection.currentAnnotations,
            ) else { throw failure("标注导出合成失败") }
            guard output.width == Int(crop.width), output.height == Int(crop.height) else {
                throw failure("标注导出尺寸错误：output=\(output.width)×\(output.height), crop=\(crop)")
            }
            guard countAnnotationPixels(in: output) > 50 else { throw failure("导出图中未检测到标注像素") }
            try save(output, name: "annotation-output.png")
            try save(selection, name: "annotation-overlay.png")
            return [
                "gesture": "create-selection/create-rectangle/move/undo/redo/resize/nudge/delete/text-edit/export",
                "advanced": advanced,
                "originalStart": NSStringFromPoint(original.start),
                "movedStart": NSStringFromPoint(moved.start),
                "exportWidth": output.width,
                "exportHeight": output.height,
            ]
        }

        private func verifyAdvancedAnnotationEditing(
            _ selection: SelectionView,
            in window: NSWindow,
        ) throws -> String {
            click(selection, in: window, at: CGPoint(x: 150, y: 140))
            guard let original = selection.currentAnnotations.first else { throw failure("待缩放标注不存在") }
            let selectionRect = original.selectionRect
            drag(
                selection,
                in: window,
                from: CGPoint(x: selectionRect.maxX, y: selectionRect.minY),
                to: CGPoint(x: selectionRect.maxX + 20, y: selectionRect.minY - 10),
            )
            guard let resized = selection.currentAnnotations.first,
                  resized.rect.width > original.rect.width,
                  resized.rect.height > original.rect.height
            else { throw failure("八向手柄缩放标注失败") }
            selection.undoAnnotation()
            guard selection.currentAnnotations.first == original else { throw failure("缩放撤销失败") }
            selection.redoAnnotation()
            guard selection.currentAnnotations.first == resized else { throw failure("缩放重做失败") }

            drag(
                selection,
                in: window,
                from: CGPoint(x: resized.rect.minX + 5, y: resized.rect.minY + 5),
                to: CGPoint(x: 590, y: 370),
            )
            guard let bounded = selection.currentAnnotations.first,
                  let selectionBounds = selection.currentSelection,
                  selectionBounds.contains(bounded.selectionRect)
            else { throw failure("拖动已有标注时越出选区") }
            selection.undoAnnotation()
            guard selection.currentAnnotations.first == resized else { throw failure("边界拖动撤销失败") }

            click(selection, in: window, at: CGPoint(x: resized.selectionRect.midX, y: resized.selectionRect.midY))
            guard selection.nudgeSelectedAnnotation(by: CGPoint(x: 5, y: 0)),
                  let nudged = selection.currentAnnotations.first,
                  nudged.start == resized.start + CGPoint(x: 5, y: 0)
            else { throw failure("方向键微调标注失败") }
            guard selection.deleteSelectedAnnotation(), selection.currentAnnotations.isEmpty else {
                throw failure("删除选中标注失败")
            }
            selection.undoAnnotation()
            guard selection.currentAnnotations.first == nudged else { throw failure("删除撤销失败") }

            selection.setTool(.step)
            click(selection, in: window, at: CGPoint(x: 300, y: 200))
            click(selection, in: window, at: CGPoint(x: 350, y: 200))
            selection.setTool(nil)
            click(selection, in: window, at: CGPoint(x: 300, y: 200))
            guard selection.deleteSelectedAnnotation(),
                  selection.currentAnnotations.filter({ $0.tool == .step }).map(\.number) == [1]
            else { throw failure("删除序号后未自动重排") }
            selection.undoAnnotation()
            guard selection.currentAnnotations.filter({ $0.tool == .step }).map(\.number) == [1, 2] else {
                throw failure("序号重排撤销失败")
            }

            selection.setTool(.text)
            click(selection, in: window, at: CGPoint(x: 250, y: 180))
            guard let editor = selection.subviews.compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable && !$0.isHidden }) else {
                throw failure("文字编辑器未打开，responder=\(String(describing: window.firstResponder))")
            }
            editor.stringValue = "Before"
            editor.sendAction(editor.action, to: editor.target)
            selection.setTool(nil)
            guard let text = selection.currentAnnotations.first(where: { $0.tool == .text }) else {
                throw failure("文字标注未创建")
            }
            let textPoint = CGPoint(x: text.selectionRect.midX, y: text.selectionRect.midY)
            click(
                selection,
                in: window,
                at: textPoint,
                clickCount: 2,
            )
            guard let reeditor = selection.subviews.compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable && !$0.isHidden }),
                  reeditor.stringValue == "Before"
            else { throw failure("双击未载入原文字") }
            reeditor.stringValue = "After"
            reeditor.sendAction(reeditor.action, to: reeditor.target)
            let texts = selection.currentAnnotations.filter { $0.tool == .text }
            guard texts.count == 1, texts[0].text == "After" else { throw failure("文字重编辑产生重复或未更新") }
            selection.undoAnnotation()
            guard selection.currentAnnotations.first(where: { $0.tool == .text })?.text == "Before" else {
                throw failure("文字重编辑撤销失败")
            }
            selection.redoAnnotation()
            guard selection.currentAnnotations.first(where: { $0.tool == .text })?.text == "After" else {
                throw failure("文字重编辑重做失败")
            }
            return "resize/nudge/delete/step-renumber/text-reedit all passed"
        }

        private func click(
            _ view: SelectionView,
            in window: NSWindow,
            at point: CGPoint,
            clickCount: Int = 1,
        ) {
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                    clickCount: clickCount, pressure: type == .leftMouseUp ? 0 : 1,
                )!
            }
            view.mouseDown(with: event(.leftMouseDown))
            view.mouseUp(with: event(.leftMouseUp))
        }

        private func liveTextDrag(
            _ view: NSView,
            in window: NSWindow,
            from start: CGPoint,
            to end: CGPoint,
        ) {
            func event(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
                NSEvent.mouseEvent(
                    with: type,
                    location: view.convert(point, to: nil),
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: 1,
                    pressure: type == .leftMouseUp ? 0 : 1,
                )!
            }
            view.mouseDown(with: event(.leftMouseDown, start))
            view.mouseDragged(with: event(.leftMouseDragged, end))
            view.mouseUp(with: event(.leftMouseUp, end))
        }

        private func move(_ view: SelectionView, in window: NSWindow, to point: CGPoint) {
            let event = NSEvent.mouseEvent(
                with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                clickCount: 0, pressure: 0,
            )!
            view.mouseMoved(with: event)
        }

        private func key(_ window: NSWindow, characters: String, keyCode: UInt16) {
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: keyCode,
            )!
            window.keyDown(with: event)
        }

        private func drag(_ view: SelectionView, in window: NSWindow, from start: CGPoint, to end: CGPoint) {
            func event(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                    clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1,
                )!
            }
            view.mouseDown(with: event(.leftMouseDown, start))
            view.mouseDragged(with: event(.leftMouseDragged, end))
            view.mouseUp(with: event(.leftMouseUp, end))
        }

        private func countAnnotationPixels(in image: CGImage) -> Int {
            let bitmap = NSBitmapImageRep(cgImage: image)
            var count = 0
            for y in stride(from: 0, to: image.height, by: 2) {
                for x in stride(from: 0, to: image.width, by: 2) {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                    if color.redComponent > 0.6, color.greenComponent < 0.55, color.blueComponent < 0.55 {
                        count += 1
                    }
                }
            }
            return count
        }

        private func makeOcrFixture() throws -> CGImage {
            try makeBitmap(width: 1200, height: 400) { rect in
                NSColor.white.setFill()
                rect.fill()
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 54, weight: .semibold),
                    .foregroundColor: NSColor.black,
                ]
                "AuraShot OCR 2026".draw(at: CGPoint(x: 60, y: 245), withAttributes: attributes)
                "中文识别 · 双通道".draw(at: CGPoint(x: 60, y: 125), withAttributes: attributes)
            }
        }

        private func makeBitmap(
            width: Int, height: Int, drawing: (CGRect) -> Void,
        ) throws -> CGImage {
            guard let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0,
            ) else { throw failure("无法创建位图") }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            drawing(CGRect(x: 0, y: 0, width: width, height: height))
            NSGraphicsContext.restoreGraphicsState()
            guard let image = bitmap.cgImage else { throw failure("无法生成 CGImage") }
            return image
        }

        private func save(_ view: NSView, name: String) throws {
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                throw failure("无法缓存视图：\(name)")
            }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let data = bitmap.representation(using: .png, properties: [:]) else {
                throw failure("无法编码视图：\(name)")
            }
            try data.write(to: directory.appendingPathComponent(name))
        }

        private func save(_ image: CGImage, name: String) throws {
            guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw failure("无法编码图片：\(name)")
            }
            try data.write(to: directory.appendingPathComponent(name))
        }

        private func write(_ report: [String: Any], name: String) throws {
            let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: directory.appendingPathComponent(name))
        }

        private func failure(_ message: String) -> NSError {
            NSError(domain: "AuraShot.P0E2E", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private func + (lhs: CGPoint, rhs: CGPoint) -> CGPoint {
        CGPoint(x: lhs.x + rhs.x, y: lhs.y + rhs.y)
    }
#endif
