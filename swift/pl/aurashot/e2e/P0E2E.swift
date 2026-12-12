#if AURASHOT_E2E
    import AppKit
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
                let annotation = try verifyAnnotationPipeline()
                report["annotation"] = annotation
                let ocr = try await verifyOcrPipeline()
                report["ocr"] = ocr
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

        private func verifyOcrPipeline() async throws -> [String: Any] {
            let oldFrame = Settings.shared.ocrWindowFrame
            let oldRatio = Settings.shared.ocrSplitRatio
            let oldTop = Settings.shared.ocrAlwaysOnTop
            let oldProvider = Settings.shared.ocrProvider
            defer {
                Settings.shared.ocrWindowFrame = oldFrame
                Settings.shared.ocrSplitRatio = oldRatio
                Settings.shared.ocrAlwaysOnTop = oldTop
                Settings.shared.ocrProvider = oldProvider
            }
            Settings.shared.ocrWindowFrame = nil
            Settings.shared.ocrSplitRatio = nil
            Settings.shared.ocrAlwaysOnTop = true
            Settings.shared.ocrProvider = .vision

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
                  abs(bottom.height - 28) < 1,
                  abs(topLine.height - 28) < 1,
                  abs(split.frame.minY - bottom.maxY - 14) < 1,
                  abs(topLine.maxY - content.bounds.maxY + 16) < 1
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

            let visibleAfterDeactivation = try await verifyVisibilityAfterDeactivation(window)
            let longImage = try await verifyLongImageOcr(controller: controller)
            try save(content, name: "ocr-result.png")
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
            try await Task.sleep(nanoseconds: 200_000_000)
            defer { NSApp.activate(ignoringOtherApps: true) }
            guard deactivated else {
                throw failure("Finder 已请求激活，但 AuraShot 未失活，验收无效")
            }
            guard window.isVisible else {
                throw failure("AuraShot 失活后 OCR 窗口被隐藏（hidesOnDeactivate=\(window.hidesOnDeactivate)）")
            }
            guard window.occlusionState.contains(.visible) else {
                throw failure("OCR 窗口失活后被遮挡：level=\(window.level.rawValue), frame=\(window.frame), occlusion=\(window.occlusionState.rawValue)")
            }
            return true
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
