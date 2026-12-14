import AppKit
@testable import AuraShot
import XCTest

final class AnnotationDocumentTests: XCTestCase {
    private func rectangle(_ x: CGFloat = 0) -> Annotation {
        Annotation(tool: .rectangle, start: CGPoint(x: x, y: 0), end: CGPoint(x: x + 20, y: 20))
    }

    func testAppendUndoRedoAndClear() {
        var document = AnnotationDocument()
        document.append(rectangle())
        document.append(rectangle(30))
        XCTAssertEqual(document.annotations.count, 2)
        XCTAssertTrue(document.canUndo)
        XCTAssertFalse(document.canRedo)

        XCTAssertTrue(document.undo())
        XCTAssertEqual(document.annotations, [rectangle()])
        XCTAssertTrue(document.canRedo)
        XCTAssertTrue(document.redo())
        XCTAssertEqual(document.annotations.count, 2)

        document.clear()
        XCTAssertTrue(document.isEmpty)
        XCTAssertTrue(document.undo())
        XCTAssertEqual(document.annotations.count, 2)
    }

    func testContinuousTransactionIsOneHistoryStep() {
        var document = AnnotationDocument()
        document.append(rectangle())
        document.beginTransaction()
        for x in 1 ... 20 {
            document.updateTransaction { annotations in
                annotations[0] = annotations[0].translated(by: CGPoint(x: x, y: 0))
            }
        }
        XCTAssertTrue(document.canUndo)
        XCTAssertTrue(document.commitTransaction())
        let moved = document.annotations
        XCTAssertTrue(document.undo())
        XCTAssertEqual(document.annotations, [rectangle()])
        XCTAssertTrue(document.redo())
        XCTAssertEqual(document.annotations, moved)
    }

    func testSelectionAndAnnotationsShareHistorySnapshot() {
        var document = AnnotationDocument()
        let originalSelection = CGRect(x: 20, y: 30, width: 200, height: 100)
        document.selection = originalSelection
        document.append(rectangle())
        document.beginTransaction()
        document.selection = originalSelection.offsetBy(dx: 40, dy: 50)
        document.updateTransaction { $0[0] = $0[0].translated(by: CGPoint(x: 40, y: 50)) }
        XCTAssertTrue(document.commitTransaction())
        let movedSelection = document.selection
        let movedAnnotations = document.annotations

        XCTAssertTrue(document.undo())
        XCTAssertEqual(document.selection, originalSelection)
        XCTAssertEqual(document.annotations, [rectangle()])
        XCTAssertTrue(document.redo())
        XCTAssertEqual(document.selection, movedSelection)
        XCTAssertEqual(document.annotations, movedAnnotations)
    }

    func testNoOpTransactionDoesNotDestroyRedo() {
        var document = AnnotationDocument()
        document.append(rectangle())
        XCTAssertTrue(document.undo())
        document.beginTransaction()
        XCTAssertFalse(document.commitTransaction())
        XCTAssertTrue(document.canRedo)
        XCTAssertTrue(document.redo())
    }

    func testRollbackRestoresGestureCheckpoint() {
        var document = AnnotationDocument()
        document.append(rectangle())
        document.beginTransaction()
        document.updateTransaction { $0[0] = $0[0].translated(by: CGPoint(x: 50, y: 50)) }
        document.rollbackTransaction()
        XCTAssertEqual(document.annotations, [rectangle()])
        XCTAssertFalse(document.isTransacting)
    }

    func testNewEditInvalidatesRedo() {
        var document = AnnotationDocument()
        document.append(rectangle())
        XCTAssertTrue(document.undo())
        document.append(rectangle(80))
        XCTAssertFalse(document.canRedo)
        XCTAssertEqual(document.annotations, [rectangle(80)])
    }

    func testHistoryIsBounded() {
        var document = AnnotationDocument()
        for index in 0 ..< AnnotationDocument.historyLimit + 10 {
            document.append(rectangle(CGFloat(index * 30)))
        }
        for _ in 0 ..< AnnotationDocument.historyLimit {
            XCTAssertTrue(document.undo())
        }
        XCTAssertFalse(document.canUndo)
        XCTAssertEqual(document.annotations.count, 10)
    }

    func testAnnotationHitTestingIncludesStrokeAndText() {
        let line = Annotation(tool: .arrow, start: .zero, end: CGPoint(x: 100, y: 0))
        XCTAssertTrue(line.hitTest(CGPoint(x: 50, y: 4)))
        XCTAssertFalse(line.hitTest(CGPoint(x: 50, y: 30)))
        let text = Annotation(tool: .text, start: CGPoint(x: 10, y: 10), end: .zero, text: "AuraShot")
        XCTAssertTrue(text.hitTest(CGPoint(x: 20, y: 15)))
    }
}

final class OcrImagePreprocessorTests: XCTestCase {
    func testPaddingTransformRoundTripsSourceCenter() throws {
        let context = try XCTUnwrap(try CGContext(
            data: nil, width: 100, height: 60,
            bitsPerComponent: 8, bytesPerRow: 400,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ))
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 100, height: 60))
        let prepared = try OcrImagePreprocessor.prepare(XCTUnwrap(context.makeImage()))
        XCTAssertGreaterThan(prepared.upscaleFactor, 1)
        let mapped = prepared.mapBoxToSource(CGRect(
            x: prepared.contentRect.minX + prepared.contentRect.width * 0.25,
            y: prepared.contentRect.minY + prepared.contentRect.height * 0.25,
            width: prepared.contentRect.width * 0.5,
            height: prepared.contentRect.height * 0.5,
        ))
        XCTAssertEqual(mapped.minX, 0.25, accuracy: 0.0001)
        XCTAssertEqual(mapped.minY, 0.25, accuracy: 0.0001)
        XCTAssertEqual(mapped.width, 0.5, accuracy: 0.0001)
        XCTAssertEqual(mapped.height, 0.5, accuracy: 0.0001)
    }
}

final class LiveTextSelectionTests: XCTestCase {
    private func block(_ text: String, y: CGFloat, height: CGFloat = 20, width: CGFloat = 100) -> OcrBlock {
        OcrBlock(
            rect: CGRect(x: 0, y: y, width: width, height: height),
            text: text,
            kind: .text,
            confidence: 1,
        )
    }

    func testSingleBlockDragSelectsPartialUTF16Range() throws {
        let blocks = [block("ABCDEF", y: 0, width: 600)]
        let layout = OcrTextMapper.layout(for: blocks)
        let selection = OcrTextMapper.liveTextSelection(
            blocks: blocks,
            ranges: layout.ranges,
            start: CGPoint(x: 50, y: 10),
            end: CGPoint(x: 450, y: 10),
        )
        XCTAssertEqual(selection?.textRange, NSRange(location: 1, length: 4))
        XCTAssertEqual(try (layout.text as NSString).substring(with: XCTUnwrap(selection?.textRange)), "BCDE")
        XCTAssertEqual(selection?.blocks.first?.range, NSRange(location: 1, length: 4))
    }

    func testCrossBlockAndBackwardDragProduceSameContinuousRange() throws {
        let blocks = [block("Hello", y: 0), block("World", y: 30)]
        let layout = OcrTextMapper.layout(for: blocks)
        let start = CGPoint(x: 50, y: 10)
        let end = CGPoint(x: 50, y: 40)
        let forward = OcrTextMapper.liveTextSelection(
            blocks: blocks, ranges: layout.ranges, start: start, end: end,
        )
        let backward = OcrTextMapper.liveTextSelection(
            blocks: blocks, ranges: layout.ranges, start: end, end: start,
        )
        XCTAssertEqual(forward?.textRange, NSRange(location: 3, length: 6))
        XCTAssertEqual(backward?.textRange, forward?.textRange)
        XCTAssertEqual(try (layout.text as NSString).substring(with: XCTUnwrap(forward?.textRange)), "lo\nWor")
        XCTAssertEqual(forward?.blocks.map(\.index), [0, 1])
        XCTAssertEqual(forward?.blocks.map(\.range), [
            NSRange(location: 3, length: 2),
            NSRange(location: 0, length: 3),
        ])
    }

    func testMultilineBlockTracksVerticalLinePosition() throws {
        let blocks = [block("AB\nCD", y: 0, height: 40)]
        let layout = OcrTextMapper.layout(for: blocks)
        let selection = OcrTextMapper.liveTextSelection(
            blocks: blocks,
            ranges: layout.ranges,
            start: CGPoint(x: 0, y: 0),
            end: CGPoint(x: 100, y: 39),
        )
        XCTAssertEqual(selection?.textRange, NSRange(location: 0, length: 5))
        XCTAssertEqual(try (layout.text as NSString).substring(with: XCTUnwrap(selection?.textRange)), "AB\nCD")
    }

    func testSelectionNeverSplitsComposedCharacter() throws {
        let blocks = [block("A😀B", y: 0, width: 400)]
        let layout = OcrTextMapper.layout(for: blocks)
        let selection = OcrTextMapper.liveTextSelection(
            blocks: blocks,
            ranges: layout.ranges,
            start: CGPoint(x: 100, y: 10),
            end: CGPoint(x: 200, y: 10),
        )
        XCTAssertEqual(selection?.textRange, NSRange(location: 1, length: 2))
        XCTAssertEqual(try (layout.text as NSString).substring(with: XCTUnwrap(selection?.textRange)), "😀")
    }

    func testCaptureCanvasMappingFlipsYAndScalesRetinaPixels() throws {
        let selection = CGRect(x: 40, y: 50, width: 200, height: 100)
        let crop = CGSize(width: 400, height: 200)
        let pixel = try XCTUnwrap(OcrTextMapper.canvasPointToImage(
            CGPoint(x: 65, y: 140),
            selection: selection,
            cropSize: crop,
        ))
        XCTAssertEqual(pixel, CGPoint(x: 50, y: 20))

        let imageRect = CGRect(x: 20, y: 40, width: 100, height: 50)
        let viewRect = try XCTUnwrap(OcrTextMapper.imageRectToCanvas(
            imageRect,
            selection: selection,
            cropSize: crop,
        ))
        XCTAssertEqual(viewRect, CGRect(x: 50, y: 105, width: 50, height: 25))
        let roundTrip = try XCTUnwrap(OcrTextMapper.canvasPointToImage(
            CGPoint(x: viewRect.midX, y: viewRect.midY),
            selection: selection,
            cropSize: crop,
        ))
        XCTAssertEqual(roundTrip.x, imageRect.midX, accuracy: 0.0001)
        XCTAssertEqual(roundTrip.y, imageRect.midY, accuracy: 0.0001)
    }

    func testCaptureCanvasMappingRejectsDegenerateGeometry() {
        XCTAssertNil(OcrTextMapper.canvasPointToImage(
            .zero,
            selection: .zero,
            cropSize: CGSize(width: 100, height: 100),
        ))
        XCTAssertNil(OcrTextMapper.imageRectToCanvas(
            CGRect(x: 0, y: 0, width: 10, height: 10),
            selection: CGRect(x: 0, y: 0, width: 100, height: 100),
            cropSize: .zero,
        ))
    }
}

final class OcrReadingOrderTests: XCTestCase {
    private func block(
        _ text: String,
        x: CGFloat,
        y: CGFloat,
        width: CGFloat = 100,
        height: CGFloat = 20,
    ) -> OcrBlock {
        OcrBlock(
            rect: CGRect(x: x, y: y, width: width, height: height),
            text: text,
            kind: .text,
            confidence: 1,
        )
    }

    func testOrdinaryPageStaysInRowMajorOrder() {
        let blocks = [
            block("C", x: 0, y: 60),
            block("A", x: 0, y: 0),
            block("B", x: 0, y: 30),
        ]
        XCTAssertEqual(OcrReadingOrder.sort(blocks, imageWidth: 500).map(\.text), ["A", "B", "C"])
    }

    func testStableTwoColumnGutterUsesHeaderThenColumns() {
        let blocks = [
            block("R2", x: 300, y: 90),
            block("L3", x: 0, y: 120),
            block("Header", x: 0, y: 0, width: 400, height: 30),
            block("L1", x: 0, y: 60),
            block("R1", x: 300, y: 60),
            block("L2", x: 0, y: 90),
        ]
        XCTAssertEqual(
            OcrReadingOrder.sort(blocks, imageWidth: 500).map(\.text),
            ["Header", "L1", "L2", "L3", "R1", "R2"],
        )
    }

    func testUnalignedColumnStartsAreNotMisclassifiedAsHeaders() {
        let blocks = [
            block("R3", x: 300, y: 90),
            block("L4", x: 0, y: 120),
            block("L1", x: 0, y: 0),
            block("R1", x: 300, y: 15),
            block("L2", x: 0, y: 60),
            block("R2", x: 300, y: 60),
            block("L3", x: 0, y: 90),
        ]
        XCTAssertEqual(
            OcrReadingOrder.sort(blocks, imageWidth: 500).map(\.text),
            ["L1", "L2", "L3", "L4", "R1", "R2", "R3"],
        )
    }

    func testLongImageSegmentsOverlapAndCoverFullHeight() {
        let segments = VisionOcrEngine.segmentRects(width: 1000, height: 5000)
        XCTAssertEqual(segments.count, 3)
        XCTAssertEqual(segments[0], CGRect(x: 0, y: 0, width: 1000, height: 2000))
        XCTAssertEqual(segments[1].minY, 1840)
        XCTAssertEqual(segments.last?.maxY, 5000)
        XCTAssertLessThan(segments[1].minY, segments[0].maxY)
        XCTAssertEqual(VisionOcrEngine.segmentRects(width: 1000, height: 2600).count, 1)
    }

    func testStitchDeduplicatesWhenBothCentersOwnTheLine() {
        let segments = [CGRect(x: 0, y: 0, width: 1000, height: 2000), CGRect(x: 0, y: 1840, width: 1000, height: 1160)]
        let first = block("LongOverlap 1900", x: 60, y: 1890, width: 400, height: 50)
        let second = block("LongOverlap 1900", x: 62, y: 1915, width: 400, height: 50)
        let result = VisionOcrEngine.stitch([[first], [second]], segments: segments, imageHeight: 3000)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.text, "LongOverlap 1900")
    }

    func testStitchKeepsMatchedLineWhenNeitherCenterOwnsIt() {
        let segments = [CGRect(x: 0, y: 0, width: 1000, height: 2000), CGRect(x: 0, y: 1840, width: 1000, height: 1160)]
        let first = block("LongOverlap 1900", x: 60, y: 1900, width: 400, height: 50)
        let second = block("LongOverlap 1900", x: 62, y: 1890, width: 400, height: 50)
        let result = VisionOcrEngine.stitch([[first], [second]], segments: segments, imageHeight: 3000)
        XCTAssertEqual(result.count, 1)
    }

    func testStitchToleratesMinorTextRecognitionDifferences() {
        let segments = [CGRect(x: 0, y: 0, width: 1000, height: 2000), CGRect(x: 0, y: 1840, width: 1000, height: 1160)]
        let first = block("LongOverlap 1900", x: 60, y: 1890, width: 400, height: 50)
        let substituted = block("LongOverlap 19O0", x: 62, y: 1915, width: 400, height: 50)
        XCTAssertEqual(VisionOcrEngine.stitch([[first], [substituted]], segments: segments, imageHeight: 3000).count, 1)

        let short = block("1900", x: 60, y: 1890, width: 100, height: 50)
        let truncated = block("190", x: 62, y: 1915, width: 100, height: 50)
        XCTAssertEqual(VisionOcrEngine.stitch([[short], [truncated]], segments: segments, imageHeight: 3000).count, 1)
    }

    func testTextEditRemapPreservesUnchangedNeighborGeometry() {
        let blocks = [
            block("Hello", x: 10, y: 10),
            block("World", x: 20, y: 40),
        ]
        let layout = OcrTextMapper.layout(for: blocks)
        let mapped = OcrTextMapper.remap(
            blocks: blocks,
            ranges: layout.ranges,
            oldText: layout.text,
            newText: "Hello OCR\nWorld",
        )
        XCTAssertEqual(mapped.blocks.map(\.text), ["Hello OCR", "World"])
        XCTAssertEqual(mapped.blocks[0].rect, blocks[0].rect)
        XCTAssertEqual(mapped.blocks[1].rect, blocks[1].rect)
        let text = "Hello OCR\nWorld" as NSString
        for (index, range) in mapped.ranges.enumerated() {
            XCTAssertEqual(text.substring(with: range), mapped.blocks[index].text)
        }
    }

    func testSplitAndReplacementRemapKeepsValidRanges() {
        let blocks = [
            block("Hello", x: 10, y: 10),
            block("World", x: 20, y: 40),
        ]
        let layout = OcrTextMapper.layout(for: blocks)
        let newText = "Hello\nOCR\nMars"
        let mapped = OcrTextMapper.remap(
            blocks: blocks,
            ranges: layout.ranges,
            oldText: layout.text,
            newText: newText,
        )
        XCTAssertFalse(mapped.blocks.isEmpty)
        XCTAssertTrue(mapped.blocks.last?.text.contains("Mars") == true)
        XCTAssertEqual(OcrTextMapper.layout(for: mapped.blocks).text, newText)
        let text = newText as NSString
        for (index, range) in mapped.ranges.enumerated() {
            XCTAssertGreaterThanOrEqual(range.location, 0)
            XCTAssertLessThanOrEqual(NSMaxRange(range), text.length)
            XCTAssertEqual(text.substring(with: range), mapped.blocks[index].text)
        }
    }

    func testMllmOutputCleaningRemovesStructuralTokens() {
        let raw = "<fcel>The▁quick▁brown▁fox<nl><ecel>第二行<xcel><lcel><ucel>"
        XCTAssertEqual(MllmOcrEngine.cleanRecognizedText(raw), "The quick brown fox\n第二行")
    }

    func testStructuredOcrTasksUsePaddleNativePrompts() {
        XCTAssertEqual(OcrTask.automatic.prompt, "OCR:")
        XCTAssertEqual(OcrTask.text.prompt, "OCR:")
        XCTAssertEqual(OcrTask.table.prompt, "Table Recognition:")
        XCTAssertEqual(OcrTask.formula.prompt, "Formula Recognition:")
        XCTAssertTrue(OcrTask.automatic.requiresMllm)
        XCTAssertTrue(OcrTask.table.requiresMllm)
        XCTAssertTrue(OcrTask.formula.requiresMllm)
        XCTAssertFalse(OcrTask.text.requiresMllm)
    }

    func testAutomaticOcrDetectsWholeFormulaWithoutPromotingQuotedProse() {
        let raw = #"\(\sigma(\mathbf{z})_i = \frac{e^{z_i}}{\sum_{j=1}^K e^{z_j}}\)"#
        XCTAssertEqual(
            MllmOcrEngine.automaticFormula(from: raw),
            #"\sigma(\mathbf{z})_i = \frac{e^{z_i}}{\sum_{j=1}^K e^{z_j}}"#,
        )
        XCTAssertEqual(
            MllmOcrEngine.automaticFormula(from: #"\frac{a}{b} = c"#),
            #"\frac{a}{b} = c"#,
        )
        XCTAssertEqual(MllmOcrEngine.automaticFormula(from: #"$$E = mc^2$$"#), "E = mc^2")
        XCTAssertEqual(MllmOcrEngine.automaticFormula(from: #"\(x_1 + x_2\)"#), "x_1 + x_2")
        XCTAssertNil(MllmOcrEngine.automaticFormula(from: #"公式为 \(\frac{a}{b}\)，其中 a 和 b 为常数。"#))
        XCTAssertNil(MllmOcrEngine.automaticFormula(from: "AuraShot 支持普通文本识别。"))
    }

    func testAutomaticOcrOnlyPromotesTwoDimensionalTables() throws {
        let table = "<fcel>Name<fcel>Score<nl><fcel>Alice<fcel>98<nl><fcel>Bob<fcel>95<nl>"
        let markdown = try MllmOcrEngine.markdownTable(from: table)
        XCTAssertEqual(MllmOcrEngine.automaticMarkdownTable(from: table), markdown)
        XCTAssertNil(MllmOcrEngine.automaticMarkdownTable(
            from: "<fcel>AuraShot OCR 2026 中文识别<nl>",
        ))
        XCTAssertNil(MllmOcrEngine.automaticMarkdownTable(
            from: "<fcel>第一行<nl><fcel>第二行<nl>",
        ))
        XCTAssertNil(MllmOcrEngine.automaticMarkdownTable(from: "普通文本，没有表格结构"))
    }

    func testManualTableAcceptsSingleRowCellMarkers() throws {
        let raw = "<fcel>Name<fcel>Score<nl>"
        let expected = """
        | Name | Score |
        | --- | --- |
        """
        XCTAssertEqual(try MllmOcrEngine.markdownTable(from: raw), expected)
        XCTAssertNil(MllmOcrEngine.automaticMarkdownTable(from: raw))
    }

    func testFormulaCleaningReturnsRawLatexWithoutFencesOrDelimiters() {
        let raw = #"""
        ```latex
        \[
        \frac{-b \pm \sqrt{b^2 - 4ac}}{2a}
        \]
        ```
        """#
        XCTAssertEqual(MllmOcrEngine.cleanFormula(raw), #"\frac{-b \pm \sqrt{b^2 - 4ac}}{2a}"#)
        XCTAssertEqual(MllmOcrEngine.cleanFormula(#"$$x_1^2 + y_1^2$$"#), #"x_1^2 + y_1^2"#)
        XCTAssertEqual(MllmOcrEngine.cleanFormula(#"\(E = mc^2\)"#), #"E = mc^2"#)
    }

    func testTableHTMLConvertsToEscapedMarkdown() throws {
        let raw = #"""
        ```html
        表格如下：
        <table>
          <tr><th>Name</th><th>Role</th><th>Score</th></tr>
          <tr><td>Alice</td><td>Eng|Core</td><td>98</td></tr>
          <tr><td>Bob</td><td>First<br>Second</td><td>95&nbsp;pts</td></tr>
        </table>
        ```
        """#
        let expected = #"""
        | Name | Role | Score |
        | --- | --- | --- |
        | Alice | Eng\|Core | 98 |
        | Bob | First<br>Second | 95 pts |
        """#
        XCTAssertEqual(try MllmOcrEngine.markdownTable(from: raw), expected)
    }

    func testPaddleNativeCellMarkersConvertToMarkdown() throws {
        let raw = "<fcel>观测站点<fcel>海拔<fcel>里程<nl>"
            + "<fcel>松林入口<fcel>420▁m<fcel>0.0▁km<nl>"
            + "<fcel>北岭垭口<fcel>1380▁m<fcel>8.2▁km<nl>"
            + "<fcel>山脊终点<fcel>1640▁m<fcel>12.8▁km<nl>"
        let expected = """
        | 观测站点 | 海拔 | 里程 |
        | --- | --- | --- |
        | 松林入口 | 420 m | 0.0 km |
        | 北岭垭口 | 1380 m | 8.2 km |
        | 山脊终点 | 1640 m | 12.8 km |
        """
        XCTAssertEqual(try MllmOcrEngine.markdownTable(from: raw), expected)
    }

    func testTableHTMLExpandsRowAndColumnSpansWithoutShiftingCells() throws {
        let raw = #"""
        <table>
          <tr><th>Name</th><th colspan="2">Result</th></tr>
          <tr><td rowspan="2">Orchid</td><td>Qty</td><td>3</td></tr>
          <tr><td>Total</td><td>42</td></tr>
        </table>
        """#
        let expected = #"""
        | Name | Result |  |
        | --- | --- | --- |
        | Orchid | Qty | 3 |
        |  | Total | 42 |
        """#
        XCTAssertEqual(try MllmOcrEngine.markdownTable(from: raw), expected)
    }

    func testTableConversionRejectsNonTableModelOutput() {
        XCTAssertThrowsError(try MllmOcrEngine.markdownTable(from: "not a table")) { error in
            guard case OcrError.invalidStructuredResult = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testModelResolutionPrefers18AndSupports16() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurashot-model-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for version in ["1.6", "1.8"] {
            for suffix in ["GGUF.gguf", "GGUF-mmproj.gguf"] {
                let path = directory.appendingPathComponent("PaddleOCR-VL-\(version)-\(suffix)").path
                XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data()))
            }
        }

        var resolved = try MllmOcrEngine.resolveModels(in: [directory.path])
        XCTAssertTrue(resolved.model.hasSuffix("PaddleOCR-VL-1.8-GGUF.gguf"))
        XCTAssertTrue(resolved.mmproj.hasSuffix("PaddleOCR-VL-1.8-GGUF-mmproj.gguf"))
        XCTAssertEqual(Settings.defaultModelDir.lastPathComponent, "paddleocr-vl-1.8")

        for suffix in ["GGUF.gguf", "GGUF-mmproj.gguf"] {
            try FileManager.default.removeItem(
                at: directory.appendingPathComponent("PaddleOCR-VL-1.8-\(suffix)"),
            )
        }
        resolved = try MllmOcrEngine.resolveModels(in: [directory.path])
        XCTAssertTrue(resolved.model.hasSuffix("PaddleOCR-VL-1.6-GGUF.gguf"))
        XCTAssertTrue(resolved.mmproj.hasSuffix("PaddleOCR-VL-1.6-GGUF-mmproj.gguf"))
    }

    func testModelResolutionPrefersQ8AndFallsBackToBf16() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurashot-model-q8-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let stem = "PaddleOCR-VL-1.8-GGUF"
        for name in [stem + ".gguf", stem + "-mmproj.gguf"] {
            let path = directory.appendingPathComponent(name).path
            XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data()))
        }
        var resolved = try MllmOcrEngine.resolveModels(in: [directory.path])
        XCTAssertTrue(resolved.model.hasSuffix(stem + ".gguf"))

        let q8 = directory.appendingPathComponent(stem + "-Q8_0.gguf")
        XCTAssertTrue(FileManager.default.createFile(atPath: q8.path, contents: Data()))
        resolved = try MllmOcrEngine.resolveModels(in: [directory.path])
        XCTAssertEqual(resolved.model, q8.path)
        XCTAssertTrue(resolved.mmproj.hasSuffix(stem + "-mmproj.gguf"))

        try FileManager.default.removeItem(at: q8)
        resolved = try MllmOcrEngine.resolveModels(in: [directory.path])
        XCTAssertTrue(resolved.model.hasSuffix(stem + ".gguf"))
    }

    func testUnicodeAndVeryLongRemapsPreserveFullText() {
        let blocks = [
            block("Hello", x: 10, y: 10),
            block("世界", x: 20, y: 40),
        ]
        let layout = OcrTextMapper.layout(for: blocks)
        for newText in ["Hello😀\n新增\n世界", String(repeating: "长", count: 20001)] {
            let mapped = OcrTextMapper.remap(
                blocks: blocks,
                ranges: layout.ranges,
                oldText: layout.text,
                newText: newText,
            )
            XCTAssertEqual(OcrTextMapper.layout(for: mapped.blocks).text, newText)
            let text = newText as NSString
            for (index, range) in mapped.ranges.enumerated() {
                XCTAssertLessThanOrEqual(NSMaxRange(range), text.length)
                XCTAssertEqual(text.substring(with: range), mapped.blocks[index].text)
            }
        }
    }
}

final class AnnotationEditingGeometryTests: XCTestCase {
    func testHorizontalLineHasUsableSelectionAndResizeGeometry() {
        let line = Annotation(tool: .line, start: .zero, end: CGPoint(x: 100, y: 0))
        XCTAssertGreaterThan(line.selectionRect.width, 100)
        XCTAssertGreaterThan(line.selectionRect.height, 0)
        let resized = line.resized(
            from: line.selectionRect,
            to: CGRect(x: 0, y: 0, width: line.selectionRect.width * 2, height: 16),
        )
        XCTAssertGreaterThan(resized.end.x - resized.start.x, 100)
    }

    func testTextResizeScalesFontWithoutDuplicatingAnnotation() {
        let text = Annotation(
            tool: .text,
            start: CGPoint(x: 10, y: 10),
            end: CGPoint(x: 10, y: 10),
            text: "AuraShot",
            fontSize: 20,
        )
        let source = text.selectionRect
        let resized = text.resized(
            from: source,
            to: CGRect(x: 0, y: 0, width: source.width * 2, height: source.height * 2),
        )
        XCTAssertEqual(resized.fontSize, 40, accuracy: 0.001)
        XCTAssertEqual(resized.text, "AuraShot")
    }

    func testTextEdgeHandlesScaleAndKeepOppositeAnchors() {
        let text = Annotation(
            tool: .text,
            start: CGPoint(x: 10, y: 10),
            end: CGPoint(x: 10, y: 10),
            text: "AuraShot",
            fontSize: 20,
        )
        let source = text.selectionRect
        let right = text.resized(
            from: source,
            to: CGRect(x: source.minX, y: source.minY, width: source.width * 2, height: source.height),
        )
        XCTAssertEqual(right.fontSize, 40, accuracy: 0.001)
        XCTAssertEqual(right.selectionRect.minX, source.minX, accuracy: 0.001)

        let left = text.resized(
            from: source,
            to: CGRect(x: source.minX - source.width, y: source.minY, width: source.width * 2, height: source.height),
        )
        XCTAssertEqual(left.fontSize, 40, accuracy: 0.001)
        XCTAssertEqual(left.selectionRect.maxX, source.maxX, accuracy: 0.001)

        let top = text.resized(
            from: source,
            to: CGRect(x: source.minX, y: source.minY, width: source.width, height: source.height * 2),
        )
        XCTAssertEqual(top.fontSize, 40, accuracy: 0.001)
        XCTAssertEqual(top.selectionRect.minY, source.minY, accuracy: 0.001)

        let bottom = text.resized(
            from: source,
            to: CGRect(x: source.minX, y: source.minY - source.height, width: source.width, height: source.height * 2),
        )
        XCTAssertEqual(bottom.fontSize, 40, accuracy: 0.001)
        XCTAssertEqual(bottom.selectionRect.maxY, source.maxY, accuracy: 0.001)
    }
}

final class TranslationEngineTests: XCTestCase {
    private func response(_ status: Int) -> URLResponse {
        HTTPURLResponse(
            url: URL(string: "https://api.deepseek.com/v1/chat/completions")!,
            statusCode: status,
            httpVersion: nil,
            headerFields: nil,
        )!
    }

    private func jsonData(_ json: String) -> Data {
        Data(json.utf8)
    }

    func testMarkdownTableProtectionRestoresAllStructuralSyntax() throws {
        let source = "| Name | Role | Note |\r\n| --- | --- | --- |\r\n| Alice | Eng\\|Core | First<br>Second https://example.com/a?x=1 |"
        let protection = TranslationProtection.make(source, kind: .markdownTable)
        XCTAssertFalse(protection.payload.contains("|"))
        XCTAssertFalse(protection.payload.contains("<br>"))
        XCTAssertFalse(protection.payload.contains("https://"))
        XCTAssertFalse(protection.payload.contains("---"))
        XCTAssertFalse(protection.payload.contains("\r"))

        let translated = protection.payload
            .replacingOccurrences(of: "Name", with: "姓名")
            .replacingOccurrences(of: "Role", with: "角色")
            .replacingOccurrences(of: "Note", with: "备注")
            .replacingOccurrences(of: "Alice", with: "爱丽丝")
            .replacingOccurrences(of: "First", with: "第一")
            .replacingOccurrences(of: "Second", with: "第二")
        let expected = "| 姓名 | 角色 | 备注 |\r\n| --- | --- | --- |\r\n| 爱丽丝 | Eng\\|Core | 第一<br>第二 https://example.com/a?x=1 |"
        XCTAssertEqual(try protection.restore(translated), expected)
        XCTAssertEqual(try protection.restore("Here is the array:\n" + translated), expected)

        let individualTranslations = protection.sourceSegments.map { text in
            text.replacingOccurrences(of: "Name", with: "姓名")
                .replacingOccurrences(of: "Role", with: "角色")
                .replacingOccurrences(of: "Note", with: "备注")
                .replacingOccurrences(of: "Alice", with: "爱丽丝")
                .replacingOccurrences(of: "First", with: "第一")
                .replacingOccurrences(of: "Second", with: "第二")
        }
        XCTAssertEqual(try protection.restoreSegments(individualTranslations), expected)
    }

    func testMarkdownTableProtectionRejectsInvalidJSONAndStructuralChanges() throws {
        let protection = TranslationProtection.make(
            "| Name | Value |\n| --- | --- |\n| Alice | 42 |",
            kind: .markdownTable,
        )
        let validItems = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(protection.payload.utf8)) as? [[String: Any]],
        )
        func encode(_ items: [[String: Any]]) -> String {
            String(data: try! JSONSerialization.data(withJSONObject: items), encoding: .utf8)!
        }

        var missing = validItems
        missing.removeFirst()
        var duplicated = validItems
        duplicated[1]["index"] = 0
        var reordered = validItems
        reordered.swapAt(0, 1)
        var extra = validItems
        extra.append(["index": validItems.count, "text": "Extra"])
        var injectedStructure = validItems
        injectedStructure[0]["text"] = "Bad\n| --- |"
        let invalidResults = [
            encode(missing),
            encode(duplicated),
            encode(reordered),
            encode(extra),
            encode(injectedStructure),
            "not json",
        ]
        for result in invalidResults {
            XCTAssertThrowsError(try protection.restore(result)) { error in
                guard case TranslationError.formatProtectionFailed = error else {
                    return XCTFail("unexpected error: \(error)")
                }
            }
        }
    }

    func testTranslationRequestBoundsOutputAndControlsThinking() {
        XCTAssertEqual(OpenAICompatibleTranslationClient.maxTokens(for: "Hello"), 128)
        XCTAssertEqual(OpenAICompatibleTranslationClient.maxTokens(for: String(repeating: "x", count: 5000)), 4096)
        XCTAssertEqual(OpenAICompatibleTranslationClient.userContent("Hello", disableThinking: false), "Hello")
        XCTAssertEqual(OpenAICompatibleTranslationClient.userContent("Hello", disableThinking: true), "/no_think\nHello")
    }

    func testTranslationPrewarmPolicyAndContextBudget() {
        XCTAssertTrue(MllmTranslationEngine.shouldPrewarm(provider: .local, task: .text, text: "Hello"))
        XCTAssertTrue(MllmTranslationEngine.shouldPrewarm(provider: .local, task: .table, text: "| A |"))
        XCTAssertFalse(MllmTranslationEngine.shouldPrewarm(provider: .local, task: .formula, text: "x^2"))
        XCTAssertFalse(MllmTranslationEngine.shouldPrewarm(provider: .local, task: .text, text: " \n"))
        XCTAssertFalse(MllmTranslationEngine.shouldPrewarm(
            provider: .openAICompatible,
            task: .text,
            text: "Hello",
        ))
        XCTAssertEqual(MllmTranslationEngine.serverContextSize, 4096)
        XCTAssertEqual(MllmServerClient.translation.contextSize, 4096)
        XCTAssertEqual(MllmServerClient.shared.contextSize, 8192)
    }

    func testRealLocalTranslationPipeline() async throws {
        guard let value = ProcessInfo.processInfo.environment["AURASHOT_TEST_TRANSLATION_URL"],
              let baseURL = URL(string: value)
        else {
            throw XCTSkip("Set AURASHOT_TEST_TRANSLATION_URL to run against a real mllm server")
        }
        let client = OpenAICompatibleTranslationClient(
            baseURL: baseURL,
            model: "local-translation",
            apiKey: "e2e-not-a-secret",
            timeout: 120,
        )
        let plain = try await client.translate(
            text: "本地推理引擎需要降低内存带宽开销，并避免每个令牌都同步 GPU。",
            target: .english,
            protected: false,
        )
        XCTAssertTrue(plain.range(of: "memory", options: .caseInsensitive) != nil, plain)
        XCTAssertTrue(plain.contains("GPU"), plain)

        let markdown = "| 名称 | 值 | 链接 |\n| --- | --- | --- |\n| 本地推理 | 42 | https://example.com/a?x=1 |"
        let protection = TranslationProtection.make(markdown, kind: .markdownTable)
        XCTAssertFalse(protection.payload.contains("https://"))
        let response = try await client.translate(
            text: protection.payload,
            target: .english,
            protected: true,
        )
        let table = try protection.restore(response)
        XCTAssertTrue(TranslationProtection.make(markdown, kind: .markdownTable).hasSameStructure(as: table), table)
        XCTAssertTrue(table.contains("https://example.com/a?x=1"), table)
        XCTAssertTrue(table.contains("42"), table)
        XCTAssertFalse(table.contains("[[AT"), table)

        let chinese = try await client.translate(
            text: "AuraShot protects privacy.",
            target: .chinese,
            protected: false,
        )
        XCTAssertTrue(chinese.range(of: "[\u{4e00}-\u{9fff}]", options: .regularExpression) != nil, chinese)

        // A maximal production chunk must not trip the engine's strict
        // prompt + max_tokens context check (unlike the abandoned 2048 budget).
        let longChunk = String(repeating: "汉", count: 1200)
        let longTranslation = try await client.translate(
            text: longChunk,
            target: .english,
            protected: false,
        )
        XCTAssertFalse(longTranslation.isEmpty)
    }

    @MainActor
    private final class StubTranslationEngine: TranslationEngine {
        private(set) var requests: [(text: String, protected: Bool)] = []
        private let handler: (String, Bool) throws -> String

        init(handler: @escaping (String, Bool) throws -> String) {
            self.handler = handler
        }

        func translate(text: String, target _: TranslationTarget, protected: Bool) async throws -> String {
            requests.append((text, protected))
            return try handler(text, protected)
        }
    }

    @MainActor
    func testMalformedTableUsesBoundedGroupsInsteadOfCellRequests() async throws {
        let source = Array(repeating: "| Source |", count: 20).joined(separator: "\n")
        var callCount = 0
        let engine = StubTranslationEngine { text, _ in
            callCount += 1
            if callCount == 1 {
                return "not json"
            }
            let items = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]]
            let translated = try XCTUnwrap(items).map { item in
                ["index": item["index"] as? Int ?? -1, "text": "Translated"]
            }
            return try String(data: JSONSerialization.data(withJSONObject: translated), encoding: .utf8)!
        }

        let translated = try await TranslationService.translate(
            source,
            target: .english,
            kind: .markdownTable,
            engine: engine,
        )
        XCTAssertEqual(engine.requests.count, 4) // initial + ceil(20 / 8), previously 21
        XCTAssertTrue(engine.requests.allSatisfy(\.protected))
        XCTAssertEqual(translated.components(separatedBy: "Translated").count - 1, 20)
        XCTAssertEqual(translated.components(separatedBy: "\n").count, 20)
    }

    @MainActor
    func testLongPlainTextUsesContextBoundedChunks() async throws {
        let source = String(repeating: "汉", count: 2401)
        let engine = StubTranslationEngine { text, _ in text }
        let translated = try await TranslationService.translate(
            source,
            target: .english,
            kind: .plainText,
            engine: engine,
        )
        XCTAssertEqual(engine.requests.map(\.text.count), [1200, 1200, 1])
        XCTAssertTrue(engine.requests.allSatisfy {
            $0.text.count + OpenAICompatibleTranslationClient.maxTokens(for: $0.text) + 256
                <= MllmTranslationEngine.serverContextSize
        })
        XCTAssertEqual(translated, source)
    }

    @MainActor
    func testLongPlainTextPreservesLineBreaksAcrossChunks() async throws {
        let source = String(repeating: "汉", count: 1199) + "\n\n"
            + String(repeating: "字", count: 1201) + "\n尾"
        let engine = StubTranslationEngine { text, _ in text }
        let translated = try await TranslationService.translate(
            source,
            target: .english,
            kind: .plainText,
            engine: engine,
        )
        XCTAssertGreaterThan(engine.requests.count, 1)
        XCTAssertEqual(translated, source)
    }

    @MainActor
    func testValidTableUsesOneRequest() async throws {
        let engine = StubTranslationEngine { text, _ in
            text.replacingOccurrences(of: "Source", with: "Translated")
        }
        let translated = try await TranslationService.translate(
            "| Source |\n| --- |",
            target: .english,
            kind: .markdownTable,
            engine: engine,
        )
        XCTAssertEqual(engine.requests.count, 1)
        XCTAssertEqual(translated, "| Translated |\n| --- |")
    }

    @MainActor
    func testWideTableBatchesByProtectedPayloadBudget() async throws {
        let header = "| " + (0 ..< 100).map { "Name\($0)" }.joined(separator: " | ") + " |"
        let separator = "| " + Array(repeating: "---", count: 100).joined(separator: " | ") + " |"
        let row = "| " + (0 ..< 100).map { "Value\($0)" }.joined(separator: " | ") + " |"
        let source = [header, separator, row, row].joined(separator: "\n")
        let engine = StubTranslationEngine { text, _ in text }
        let translated = try await TranslationService.translate(
            source,
            target: .english,
            kind: .markdownTable,
            engine: engine,
        )
        XCTAssertGreaterThan(engine.requests.count, 1)
        XCTAssertTrue(engine.requests.allSatisfy { TranslationService.requestFitsContext($0.text) })
        XCTAssertEqual(translated, source)
    }

    @MainActor
    func testLongTableRowKeepsStructuralTokensIntact() async throws {
        let source = "| \(String(repeating: "文", count: 1400)) https://example.com/a?x=1 |"
        let engine = StubTranslationEngine { text, _ in text }
        let translated = try await TranslationService.translate(
            source,
            target: .english,
            kind: .markdownTable,
            engine: engine,
        )
        XCTAssertEqual(translated, source)
        XCTAssertTrue(engine.requests.allSatisfy { TranslationService.requestFitsContext($0.text) })
    }

    @MainActor
    func testPersistentInvalidTableResponseHasBoundedRecovery() async throws {
        let engine = StubTranslationEngine { _, _ in "not json" }
        do {
            _ = try await TranslationService.translate(
                "| A | B |\n| --- | --- |",
                target: .english,
                kind: .markdownTable,
                engine: engine,
            )
            XCTFail("Expected format protection failure")
        } catch {
            guard case TranslationError.formatProtectionFailed = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(engine.requests.count, 2)
    }

    @MainActor
    func testComplexUnicodeUsesContextBoundedChunks() async throws {
        let source = String(repeating: "👨‍👩‍👧‍👦", count: 1200)
        let engine = StubTranslationEngine { text, _ in text }
        let translated = try await TranslationService.translate(
            source,
            target: .english,
            kind: .plainText,
            engine: engine,
        )
        XCTAssertGreaterThan(engine.requests.count, 1)
        XCTAssertTrue(engine.requests.allSatisfy { TranslationService.requestFitsContext($0.text) })
        XCTAssertEqual(translated, source)
    }

    func testTranslationProviderDecodesLegacyCloudBackend() {
        XCTAssertEqual(TranslationProvider(rawValue: "deepSeek"), .openAICompatible)
        XCTAssertEqual(TranslationProvider(rawValue: "openAICompatible"), .openAICompatible)
        XCTAssertEqual(TranslationProvider(rawValue: "local"), .local)
        XCTAssertNil(TranslationProvider(rawValue: "unknown"))
    }

    @MainActor
    func testOpenAISettingsReadLegacyValuesAndPreferGenericKeys() {
        let defaults = UserDefaults.standard
        let keys = [
            "translation.openAIBaseURL",
            "translation.openAIModel",
            "translation.deepSeekBaseURL",
            "translation.deepSeekModel",
        ]
        let previous = keys.map { ($0, defaults.object(forKey: $0)) }
        defer {
            for (key, value) in previous {
                if let value {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }
        defaults.removeObject(forKey: "translation.openAIBaseURL")
        defaults.removeObject(forKey: "translation.openAIModel")
        defaults.set("https://legacy.example.com/v1", forKey: "translation.deepSeekBaseURL")
        defaults.set("legacy-model", forKey: "translation.deepSeekModel")
        XCTAssertEqual(Settings.shared.openAIBaseURL, "https://legacy.example.com/v1")
        XCTAssertEqual(Settings.shared.openAIModel, "legacy-model")

        Settings.shared.openAIBaseURL = "https://generic.example.com/v1"
        Settings.shared.openAIModel = "generic-model"
        XCTAssertEqual(Settings.shared.openAIBaseURL, "https://generic.example.com/v1")
        XCTAssertEqual(Settings.shared.openAIModel, "generic-model")
    }

    func testOpenAICompatibleEndpointAcceptsBaseAndCompletionURLs() throws {
        let cases = [
            "https://api.deepseek.com": "https://api.deepseek.com/v1/chat/completions",
            "https://api.deepseek.com/v1": "https://api.deepseek.com/v1/chat/completions",
            "https://api.deepseek.com/v1/chat/completions": "https://api.deepseek.com/v1/chat/completions",
            "https://gateway.example.com/v1/openai/native/chat/completions": "https://gateway.example.com/v1/openai/native/chat/completions",
        ]
        for (input, expected) in cases {
            let baseURL = try XCTUnwrap(URL(string: input))
            XCTAssertEqual(OpenAICompatibleTranslationClient.endpoint(for: baseURL).absoluteString, expected)
        }
    }

    func testOpenAICompatibleResponseParsingCleansModelWrappers() throws {
        let think = jsonData(#"{"choices":[{"message":{"content":"<think>private reasoning</think>\n 你好，世界 "}}]}"#)
        XCTAssertEqual(
            try OpenAICompatibleTranslationClient.parse(data: think, response: response(200)),
            "你好，世界",
        )

        let fence = jsonData(#"{"choices":[{"message":{"content":"```text\nHello, world\n```"}}]}"#)
        XCTAssertEqual(
            try OpenAICompatibleTranslationClient.parse(data: fence, response: response(200)),
            "Hello, world",
        )
    }

    func testOpenAICompatibleResponseParsingRejectsHTTPMalformedAndEmptyResults() {
        let httpError = jsonData(#"{"error":{"message":"invalid api key"}}"#)
        XCTAssertThrowsError(
            try OpenAICompatibleTranslationClient.parse(data: httpError, response: response(401)),
        ) { error in
            guard case let TranslationError.httpError(status, message) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(status, 401)
            XCTAssertEqual(message, "invalid api key")
        }

        XCTAssertThrowsError(
            try OpenAICompatibleTranslationClient.parse(
                data: jsonData(#"{"choices":[]}"#),
                response: response(200),
            ),
        ) { error in
            guard case TranslationError.malformedResponse = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }

        XCTAssertThrowsError(
            try OpenAICompatibleTranslationClient.parse(
                data: jsonData(#"{"choices":[{"message":{"content":"  \n"}}]}"#),
                response: response(200),
            ),
        ) { error in
            guard case TranslationError.emptyResult = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testInPlaceRendererKeepsSourceBitmapImmutable() throws {
        let context = CGContext(
            data: nil,
            width: 240,
            height: 80,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        )
        let base = try XCTUnwrap(context)
        base.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        base.fill(CGRect(x: 0, y: 0, width: 240, height: 80))
        base.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        base.fill(CGRect(x: 24, y: 25, width: 140, height: 18))
        let image = try XCTUnwrap(base.makeImage())
        let originalBytes = try XCTUnwrap(image.dataProvider?.data as Data?)
        let block = OcrBlock(
            rect: CGRect(x: 20, y: 15, width: 190, height: 38),
            text: "Release 42",
            kind: .text,
            confidence: 1,
        )
        let rendered = try XCTUnwrap(InPlaceTranslationRenderer.render(
            base: image,
            blocks: [block],
            translations: ["发布 42"],
        ))
        XCTAssertEqual(rendered.width, image.width)
        XCTAssertEqual(rendered.height, image.height)
        XCTAssertEqual(image.dataProvider?.data as Data?, originalBytes)
        XCTAssertNotEqual(rendered.dataProvider?.data as Data?, originalBytes)
        XCTAssertNil(InPlaceTranslationRenderer.render(
            base: image,
            blocks: [block],
            translations: [],
        ))
    }

    @MainActor
    func testInPlaceOverlayMenuRoutesLanguageCopyAndExit() throws {
        let overlay = InPlaceTranslationOverlayView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        let originalTarget = Settings.shared.translationTarget
        defer { Settings.shared.translationTarget = originalTarget }
        Settings.shared.translationTarget = .automatic
        var selectedTarget: TranslationTarget?
        var copied = false
        var exited = false
        overlay.onSwitchTarget = { selectedTarget = $0 }
        overlay.onCopyText = { copied = true }
        overlay.onExit = { exited = true }
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1,
        ))
        let menu = try XCTUnwrap(overlay.menu(for: event))
        let japanese = try XCTUnwrap(menu.items.first(where: { $0.title == TranslationTarget.japanese.displayName }))
        _ = japanese.target?.perform(japanese.action, with: japanese)
        XCTAssertEqual(selectedTarget, .japanese)
        let copy = try XCTUnwrap(menu.items.first(where: { $0.title == "复制译文文本" }))
        _ = copy.target?.perform(copy.action, with: copy)
        XCTAssertTrue(copied)
        let exit = try XCTUnwrap(menu.items.first(where: { $0.title == "退出原位翻译" }))
        _ = exit.target?.perform(exit.action, with: exit)
        XCTAssertTrue(exited)
    }

    func testToolbarTranslationUsesIndependentActionAndRestorePrimaryCopy() throws {
        let toolbar = ToolStripView(frame: .zero)
        let translate = try XCTUnwrap(toolbar.subviews.compactMap { $0 as? NSButton }.first(where: {
            $0.toolTip == "原位翻译 (Y) · 右键画面切换语言"
        }))
        var received = false
        toolbar.onAction = { action in
            if case .translate = action {
                received = true
            }
        }
        translate.sendAction(translate.action, to: translate.target)
        XCTAssertTrue(received)
        let primary = try XCTUnwrap(toolbar.subviews.compactMap { $0 as? NSButton }.first(where: {
            $0.attributedTitle.string == "复制"
        }))
        let defaultWidth = primary.frame.width
        let defaultStripWidth = toolbar.intrinsicContentSize.width
        toolbar.setTranslation(active: true, ready: true)
        XCTAssertEqual(primary.attributedTitle.string, "复制译图")
        XCTAssertTrue(primary.toolTip?.contains("⇧⏎") == true)
        XCTAssertGreaterThan(primary.frame.width, defaultWidth)
        XCTAssertEqual(
            toolbar.intrinsicContentSize.width,
            defaultStripWidth + primary.frame.width - defaultWidth,
        )
        toolbar.setTranslation(active: false)
        XCTAssertEqual(primary.attributedTitle.string, "复制")
        XCTAssertEqual(primary.frame.width, defaultWidth)
        XCTAssertEqual(toolbar.intrinsicContentSize.width, defaultStripWidth)
        XCTAssertEqual(primary.toolTip, "复制图片到剪贴板并关闭 (⏎)")
    }

    func testTranslationAPIKeyStoreUsesIsolatedKeychainItem() throws {
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["TEST_SRCDIR"] != nil,
            "Run this Keychain test in the host environment, not the Bazel sandbox",
        )
        let service = "cc.liubang.aurashot.translation.tests.\(UUID().uuidString)"
        let account = "deepseek.apiKey"
        defer { try? TranslationAPIKeyStore.save("", service: service, account: account) }

        XCTAssertNil(TranslationAPIKeyStore.load(service: service, account: account))
        try TranslationAPIKeyStore.save("  test-secret\n", service: service, account: account)
        XCTAssertEqual(TranslationAPIKeyStore.load(service: service, account: account), "test-secret")
        try TranslationAPIKeyStore.save("replacement", service: service, account: account)
        XCTAssertEqual(TranslationAPIKeyStore.load(service: service, account: account), "replacement")
        try TranslationAPIKeyStore.save("", service: service, account: account)
        XCTAssertNil(TranslationAPIKeyStore.load(service: service, account: account))

        let legacyService = "cc.liubang.aurashot.translation.tests.\(UUID().uuidString)"
        defer { try? TranslationAPIKeyStore.save("", service: legacyService) }
        try TranslationAPIKeyStore.save("legacy-secret", service: legacyService, account: "deepseek.apiKey")
        XCTAssertEqual(TranslationAPIKeyStore.load(service: legacyService), "legacy-secret")
        try TranslationAPIKeyStore.save("generic-secret", service: legacyService)
        XCTAssertEqual(TranslationAPIKeyStore.load(service: legacyService), "generic-secret")
        XCTAssertNil(TranslationAPIKeyStore.load(service: legacyService, account: "deepseek.apiKey"))
    }
}
