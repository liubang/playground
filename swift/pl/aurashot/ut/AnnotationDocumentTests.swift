import AppKit
@testable import AuraShot
import XCTest

final class CaptureChromeLayoutTests: XCTestCase {
    func testToolbarAndPalettePreferSpaceOutsideSelection() throws {
        let bounds = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let toolbar = CGSize(width: 654, height: 44)
        let palette = CGSize(width: 325, height: 88)
        let center = CGRect(x: 340, y: 270, width: 480, height: 240)
        let below = CaptureChromeLayout(bounds: bounds, selection: center, toolbarSize: toolbar, paletteSize: palette)
        let lowerPalette = try XCTUnwrap(below.palette)
        XCTAssertLessThan(below.toolbar.maxY, center.minY)
        XCTAssertLessThan(lowerPalette.maxY, below.toolbar.minY)

        let bottom = center.offsetBy(dx: 310, dy: -265)
        let above = CaptureChromeLayout(bounds: bounds, selection: bottom, toolbarSize: toolbar, paletteSize: palette)
        let upperPalette = try XCTUnwrap(above.palette)
        XCTAssertGreaterThan(above.toolbar.minY, bottom.maxY)
        XCTAssertGreaterThan(upperPalette.minY, above.toolbar.maxY)
        XCTAssertTrue(bounds.contains(above.toolbar))
        XCTAssertTrue(bounds.contains(upperPalette))
    }

    func testFullScreenSelectionStillLeavesBothPanelsReachable() throws {
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 440)
        let layout = CaptureChromeLayout(
            bounds: bounds, selection: bounds,
            toolbarSize: CGSize(width: 490, height: 80), paletteSize: CGSize(width: 325, height: 88),
        )
        let palette = try XCTUnwrap(layout.palette)
        XCTAssertTrue(bounds.contains(layout.toolbar))
        XCTAssertTrue(bounds.contains(palette))
        XCTAssertFalse(layout.toolbar.intersects(palette))
    }

    @MainActor
    func testNarrowToolbarKeepsAllControlsVisibleAndDistinct() {
        let toolbar = ToolStripView(frame: .zero)
        for width: CGFloat in [340, 600] {
            toolbar.setTranslation(active: true, ready: true)
            let size = toolbar.fittingSize(maxWidth: width)
            XCTAssertLessThanOrEqual(size.width, width)
            XCTAssertGreaterThan(size.height, toolbar.intrinsicContentSize.height)
            toolbar.frame = CGRect(origin: .zero, size: size)
            toolbar.needsLayout = true
            toolbar.layoutSubtreeIfNeeded()
            let buttons = toolbar.subviews.compactMap { $0 as? NSButton }
            XCTAssertEqual(buttons.count, 18)
            for (index, button) in buttons.enumerated() {
                XCTAssertFalse(button.frame.isEmpty)
                XCTAssertTrue(toolbar.bounds.contains(button.frame))
                XCTAssertNotNil(button.image, button.toolTip ?? "")
                for earlier in buttons.prefix(index) {
                    XCTAssertFalse(button.frame.intersects(earlier.frame))
                }
            }
        }
    }
}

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

final class OcrPreviewResizeTests: XCTestCase {
    func testFitWindowRefitsAsDividerMoves() async throws {
        try await MainActor.run {
            let preview = OcrPreviewView()
            let (split, scroll) = Self.makeSplit(with: preview, scrollerStyle: .overlay)
            preview.image = try Self.makeImage(width: 1200, height: 400)
            preview.setMode(.fitWindow)

            let widths: [CGFloat] = [340, 620, 280]
            for width in widths {
                split.setPosition(width, ofDividerAt: 0)
                split.layoutSubtreeIfNeeded()
                XCTAssertEqual(preview.imageRect.width, width, accuracy: 0.01)
                XCTAssertEqual(preview.imageRect.height, width / 3, accuracy: 0.01)
                XCTAssertEqual(preview.imageRect.midY, scroll.contentSize.height / 2, accuracy: 0.01)
            }
        }
    }

    func testLongImageTracksViewportWidthOnlyInFitMode() async throws {
        try await MainActor.run {
            let preview = OcrPreviewView()
            let (split, scroll) = Self.makeSplit(with: preview, scrollerStyle: .legacy)
            preview.image = try Self.makeImage(width: 400, height: 1200)
            preview.setMode(.fitWidth)

            let widths: [CGFloat] = [280, 560]
            for width in widths {
                split.setPosition(width, ofDividerAt: 0)
                split.layoutSubtreeIfNeeded()
                XCTAssertEqual(preview.imageRect.width, scroll.contentSize.width, accuracy: 0.01)
                XCTAssertGreaterThan(preview.contentSize.height, scroll.contentSize.height)
            }

            preview.setMode(.actualSize)
            split.setPosition(300, ofDividerAt: 0)
            split.layoutSubtreeIfNeeded()
            XCTAssertEqual(preview.displayScale, 1)

            preview.magnify(by: 0.5)
            split.setPosition(600, ofDividerAt: 0)
            split.layoutSubtreeIfNeeded()
            XCTAssertEqual(preview.mode, .custom)
            XCTAssertEqual(preview.displayScale, 0.5)
            XCTAssertEqual(preview.imageRect.midX, scroll.contentSize.width / 2, accuracy: 0.01)
        }
    }

    func testHighlightOnlyInvalidatesWhenTheBlockChanges() async throws {
        try await MainActor.run {
            let preview = OcrPreviewView()
            let (_, scroll) = Self.makeSplit(with: preview, scrollerStyle: .overlay)
            preview.image = try Self.makeImage(width: 200, height: 80)
            preview.setMode(.actualSize)
            let blocks = [Self.textBlock("Value", y: 10)]
            preview.setBlocks(blocks, ranges: OcrTextMapper.layout(for: blocks).ranges)

            // A partial invalidation is tracked by the backing layer, not
            // necessarily by NSView.needsDisplay on an offscreen view.
            let layer = try XCTUnwrap(preview.layer)
            layer.displayIfNeeded()
            XCTAssertFalse(layer.needsDisplay())
            preview.highlightedBlock = 0
            XCTAssertTrue(layer.needsDisplay())

            layer.displayIfNeeded()
            preview.highlightedBlock = 0
            preview.clearLiveTextSelection()
            XCTAssertFalse(layer.needsDisplay())

            preview.highlightedBlock = nil
            XCTAssertTrue(layer.needsDisplay())
            withExtendedLifetime(scroll) {}
        }
    }

    func testPreviewDragDeduplicatesUnchangedRangesAndUsesNewBlockOffsets() async throws {
        try await MainActor.run {
            let preview = OcrPreviewView()
            let (_, scroll) = Self.makeSplit(with: preview, scrollerStyle: .overlay)
            preview.image = try Self.makeImage(width: 200, height: 80)
            preview.setMode(.actualSize)

            var selections: [NSRange] = []
            preview.onLiveTextSelection = { selections.append($0.textRange) }
            for (prefix, expectedOffset) in [("😀", 4), ("前缀😀", 6)] {
                let blocks = [Self.textBlock(prefix, y: 10), Self.textBlock("ABCD", y: 40)]
                preview.setBlocks(blocks, ranges: OcrTextMapper.layout(for: blocks).ranges)
                let rect = preview.rectForBlock(1)
                func event(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
                    try XCTUnwrap(NSEvent.mouseEvent(
                        with: type,
                        location: preview.convert(CGPoint(x: rect.minX + rect.width * x, y: rect.midY), to: nil),
                        modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                        eventNumber: 0, clickCount: 1, pressure: 1,
                    ))
                }

                selections.removeAll()
                let expected = NSRange(location: expectedOffset, length: 2)
                let layer = try XCTUnwrap(preview.layer)
                try preview.mouseDown(with: event(.leftMouseDown, x: 0.25))
                try preview.mouseDragged(with: event(.leftMouseDragged, x: 0.75))
                layer.displayIfNeeded()
                try preview.mouseDragged(with: event(.leftMouseDragged, x: 0.76))
                try preview.mouseUp(with: event(.leftMouseUp, x: 0.76))
                XCTAssertEqual(selections, [expected])
                XCTAssertFalse(layer.needsDisplay())

                preview.clearLiveTextSelection()
                XCTAssertTrue(layer.needsDisplay())
                try preview.mouseDown(with: event(.leftMouseDown, x: 0.25))
                try preview.mouseDragged(with: event(.leftMouseDragged, x: 0.75))
                try preview.mouseUp(with: event(.leftMouseUp, x: 0.75))
                XCTAssertEqual(selections, [expected, expected])
            }
            withExtendedLifetime(scroll) {}
        }
    }

    private static func textBlock(_ text: String, y: CGFloat) -> OcrBlock {
        OcrBlock(rect: CGRect(x: 20, y: y, width: 100, height: 20), text: text, kind: .text, confidence: 1)
    }

    @MainActor
    private static func makeSplit(
        with preview: OcrPreviewView, scrollerStyle: NSScroller.Style,
    ) -> (NSSplitView, NSScrollView) {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = scrollerStyle
        scroll.documentView = preview

        let split = NSSplitView(frame: CGRect(x: 0, y: 0, width: 1000, height: 320))
        split.isVertical = true
        split.addSubview(scroll)
        split.addSubview(NSView())
        split.adjustSubviews()
        return (split, scroll)
    }

    private static func makeImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ))
        return try XCTUnwrap(context.makeImage())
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

    func testManualTableAcceptsSingleRowCellMarkers() throws {
        let raw = "<fcel>Name<fcel>Score<nl>"
        let expected = """
        | Name | Score |
        | --- | --- |
        """
        XCTAssertEqual(try MllmOcrEngine.markdownTable(from: raw), expected)
        XCTAssertNil(MllmOcrEngine.automaticMarkdownTable(from: raw, visualRows: [["Name", "Score"]]))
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

final class AutomaticTableOcrTests: XCTestCase {
    private static let markers = "<fcel>Name<fcel>Score<nl><fcel>Alice<fcel>98<nl><fcel>Bob<fcel>95<nl>"
    private static let generic = "Name Score\nAlice 98\nBob 95"
    private static let rows = [["Name", "Score"], ["Alice", "98"], ["Bob", "95"]]

    func testLayoutSupportsRightAlignmentAndRejectsSingleColumnOrAOneOffGutter() {
        let table = Self.alignedBlocks
        XCTAssertTrue(OcrTableLayout(table.reversed()).hasAlignedColumns)
        XCTAssertFalse(OcrTableLayout(table.enumerated().map { index, block in
            Self.block(block.text, x: 0, y: CGFloat(index * 30))
        }).hasAlignedColumns)
        XCTAssertFalse(OcrTableLayout(Array(table.prefix(3))).hasAlignedColumns)
        XCTAssertFalse(OcrTableLayout([
            Self.block("First", x: 0, y: 0), Self.block("sentence", x: 44, y: 0),
            Self.block("Second", x: 0, y: 30), Self.block("sentence", x: 45, y: 30),
        ]).hasAlignedColumns)
        let sparseTable = Array(table.prefix(4)) + [Self.block("Status", x: 95, y: 0)]
        XCTAssertTrue(OcrTableLayout(sparseTable).hasAlignedColumns)
        let prose = Array(table.prefix(4)) + [
            Self.block("Continued", x: 10, y: 65), Self.block("explanation", x: 10, y: 95),
        ]
        XCTAssertFalse(OcrTableLayout(prose).hasAlignedColumns)
    }

    func testEmptyMissingAndSpannedCellsDoNotCreateEvidence() throws {
        let ragged = "<fcel>Name<fcel>Score<nl><fcel>Alice<nl><fcel>Bob<nl>"
        let empty = "<fcel>Name<fcel>Score<nl><fcel>Alice<ecel><nl><fcel>Bob<ecel><nl>"
        let spanned = #"<table><tr><td colspan="2">Name</td></tr><tr><td colspan="2">Alice</td></tr></table>"#
        for candidate in [ragged, empty, spanned] {
            XCTAssertNoThrow(try MllmOcrEngine.markdownTable(from: candidate))
            XCTAssertNil(MllmOcrEngine.automaticMarkdownTable(from: candidate, visualRows: Self.rows))
        }
    }

    func testRaggedTableCannotShiftValuesIntoAnUnspecifiedColumn() throws {
        let rows = [["Name", "Status", "Score"], ["Alice", "Ready", "98"], ["Bob", "95"]]
        let incomplete = "<fcel>Name<fcel>Status<fcel>Score<nl><fcel>Alice<fcel>Ready<fcel>98<nl><fcel>Bob<fcel>95<nl>"
        let complete = incomplete.replacingOccurrences(of: "Bob<fcel>95", with: "Bob<ecel><fcel>95")
        XCTAssertNil(MllmOcrEngine.automaticMarkdownTable(from: incomplete, visualRows: rows))
        XCTAssertTrue(try MllmOcrEngine.markdownTable(from: incomplete).contains("| Bob | 95 |  |"))
        XCTAssertEqual(
            MllmOcrEngine.automaticMarkdownTable(from: complete, visualRows: rows),
            try MllmOcrEngine.markdownTable(from: complete),
        )
    }

    func testGenuineMergedAndEmptyCellsStillRender() throws {
        let table = """
        <table>
          <tr><th colspan="3">Results</th></tr>
          <tr><td>Name</td><td>Score</td><td>Note</td></tr>
          <tr><td>Alice</td><td>98</td><td></td></tr>
          <tr><td>Bob</td><td>95</td><td>OK</td></tr>
        </table>
        """
        let visual = [["Results"], ["Name", "Score", "Note"], ["Alice", "98"], ["Bob", "95", "OK"]]
        XCTAssertEqual(
            MllmOcrEngine.automaticMarkdownTable(from: table, visualRows: visual),
            try MllmOcrEngine.markdownTable(from: table),
        )
    }

    func testAutomaticRejectsUnconsumedTextAndMissingOrRewrittenContent() throws {
        let html = "<table><tr><td>Name</td><td>Score</td></tr><tr><td>Alice</td><td>98</td></tr></table>"
        let caption = html.replacingOccurrences(of: "<table>", with: "<table><caption>Units: %</caption>")
        for output in ["Note\n" + html, html + "\nNote", html + html, caption, "Note<nl>" + Self.markers] {
            XCTAssertNoThrow(try MllmOcrEngine.markdownTable(from: output))
            XCTAssertNil(MllmOcrEngine.automaticMarkdownTable(from: output, visualRows: Self.rows))
        }
        XCTAssertNil(MllmOcrEngine.automaticMarkdownTable(
            from: Self.markers, visualRows: Self.rows + [["Quarterly summary and explanatory notes"]],
        ))
        XCTAssertNil(MllmOcrEngine.automaticMarkdownTable(
            from: Self.markers, visualRows: Self.rows, plainText: Self.generic + "\nNotes",
        ))
        let unrelated = "<fcel>eman<fcel>erocs<nl><fcel>ecila<fcel>89<nl><fcel>boB<fcel>59<nl>"
        XCTAssertNil(MllmOcrEngine.automaticMarkdownTable(from: unrelated, visualRows: Self.rows))
    }

    func testNativeTableCanStartWithoutAMarkerAndRecoverAnIncompleteFirstPass() throws {
        let table = String(Self.markers.dropFirst("<fcel>".count))
        let expected = try MllmOcrEngine.markdownTable(from: Self.markers)
        XCTAssertEqual(try MllmOcrEngine.markdownTable(from: table), expected)
        XCTAssertEqual(try MllmOcrEngine.markdownTable(from: "Here is the table: " + Self.markers), expected)
        XCTAssertEqual(MllmOcrEngine.automaticMarkdownTable(
            from: table, visualRows: Self.rows, plainText: "Name Score",
        ), expected)
        XCTAssertNil(MllmOcrEngine.automaticMarkdownTable(
            from: table, visualRows: Array(Self.rows.prefix(2)), plainText: "Name Score",
        ))
    }

    func testConflictingNumericCellsCannotReplacePlainOCR() {
        let swapped = "<fcel>Name<fcel>Score<nl><fcel>Alice<fcel>95<nl><fcel>Bob<fcel>98<nl>"
        XCTAssertNil(MllmOcrEngine.automaticMarkdownTable(from: swapped, visualRows: Self.rows, plainText: Self.generic))
        XCTAssertNil(MllmOcrEngine.automaticMarkdownTable(
            from: Self.markers, visualRows: Self.rows, plainText: "Name Score\nAlice 95\nBob 98",
        ))
        let amount = "<fcel>Name<fcel>Change<nl><fcel>Alice<fcel>-12.5%<nl><fcel>Bob<fcel>7%<nl>"
        let visual = [["Name", "Change"], ["Alice", "−12.5%"], ["Bob", "7%"]]
        XCTAssertNotNil(MllmOcrEngine.automaticMarkdownTable(from: amount, visualRows: visual))
        XCTAssertNil(MllmOcrEngine.automaticMarkdownTable(
            from: amount.replacingOccurrences(of: "-12.5%", with: "12.5"), visualRows: visual,
        ))
        XCTAssertNil(MllmOcrEngine.automaticMarkdownTable(
            from: amount, visualRows: visual, plainText: "Name Change\nAlice -12.5%\nBob 7.0%",
        ))
        XCTAssertNotNil(MllmOcrEngine.automaticMarkdownTable(
            from: Self.markers, visualRows: Self.rows, plainText: "Name\nAlice\nBob\nScore\n98\n95",
        ))
    }

    func testFlattenedGenericOCRCanStillConfirmShortCells() throws {
        let table = "<fcel>甲<fcel>1<fcel>2<fcel>3<nl><fcel>乙<fcel>4<fcel>5<fcel>6<nl>"
        let visual = [["甲", "1", "2", "3"], ["乙", "4", "5", "6"]]
        XCTAssertEqual(
            MllmOcrEngine.automaticMarkdownTable(from: table, visualRows: visual, plainText: "甲123\n乙456"),
            try MllmOcrEngine.markdownTable(from: table),
        )
    }

    func testPlainTextDoesNotProbeWhenVisionFailsOrOnlyFindsOneColumn() async throws {
        for visionFails in [true, false] {
            let model = Model(generic: Self.generic, table: Self.markers)
            let blocks = try await MllmOcrEngine.recognizeAutomatically(
                Self.makeImage(),
                recognizeText: { try await model.recognize($0) },
                recognizeGeometry: {
                    if visionFails {
                        throw OcrError.emptyResult
                    }
                    return Self.generic.components(separatedBy: "\n").enumerated().map { index, text in
                        Self.block(text, x: 0, y: CGFloat(index * 30))
                    }
                },
            )
            let calls = await model.calls
            XCTAssertEqual(calls, [.text])
            XCTAssertEqual(OcrTextMapper.layout(for: blocks).text, Self.generic)
            XCTAssertTrue(blocks.allSatisfy { $0.kind == .text })
        }
    }

    func testAlignedCodeAndLogsStayPlainWithoutAProbe() async throws {
        let examples = [
            (["let first =", "let count ="], ["load()", "99"], false),
            (["12:01:02", "12:01:03"], ["INFO connected", "ERROR timeout"], false),
            (["case .first:", "case .other:"], ["return a", "return b"], true),
        ]
        for (left, right, fenced) in examples {
            let text = zip(left, right).map { "\($0) \($1)" }.joined(separator: "\n")
            let generic = fenced ? "```swift\n\(text)\n```" : text
            let geometry = zip(left, right).enumerated().flatMap { index, row in
                [Self.block(row.0, x: 10, y: CGFloat(index * 30), width: 100),
                 Self.block(row.1, x: 165, y: CGFloat(index * 30), width: 70)]
            }
            XCTAssertTrue(OcrTableLayout(geometry).hasAlignedColumns)
            let model = Model(generic: generic, table: Self.markers)
            let blocks = try await MllmOcrEngine.recognizeAutomatically(
                Self.makeImage(),
                recognizeText: { try await model.recognize($0) },
                recognizeGeometry: { geometry },
            )
            let calls = await model.calls
            XCTAssertEqual(calls, [.text])
            XCTAssertEqual(OcrTextMapper.layout(for: blocks).text, generic)
            XCTAssertTrue(blocks.allSatisfy { $0.kind == .text })
        }
    }

    func testValidatedGenericTableUsesOneModelPass() async throws {
        let model = Model(generic: Self.markers, table: nil)
        let blocks = try await MllmOcrEngine.recognizeAutomatically(
            Self.makeImage(),
            recognizeText: { try await model.recognize($0) },
            recognizeGeometry: { Self.alignedBlocks },
        )
        let calls = await model.calls
        XCTAssertEqual(calls, [.text])
        XCTAssertEqual(blocks.first?.kind, .table)
        XCTAssertEqual(blocks.first?.text, try MllmOcrEngine.markdownTable(from: Self.markers))
    }

    func testOnlyAlignedTextTriggersOneTableRetryAndPreservesFallback() async throws {
        let image = try Self.makeImage()
        for table in [Self.markers, "<fcel>Wrong<fcel>Table<nl><fcel>Some<fcel>Rows<nl>", nil] {
            let model = Model(generic: Self.generic, table: table)
            let geometry = Geometry(blocks: Self.alignedBlocks)
            let blocks = try await MllmOcrEngine.recognizeAutomatically(
                image,
                recognizeText: { try await model.recognize($0) },
                recognizeGeometry: { await geometry.recognize() },
            )
            let calls = await model.calls
            let visionCalls = await geometry.calls
            XCTAssertEqual(calls, [.text, .table])
            XCTAssertEqual(visionCalls, 1)
            if table == Self.markers {
                XCTAssertEqual(blocks.first?.kind, .table)
            } else {
                XCTAssertEqual(OcrTextMapper.layout(for: blocks).text, Self.generic)
                XCTAssertTrue(blocks.allSatisfy { $0.kind == .text })
            }
        }
    }

    func testEmptyGenericOCRUsesTableOrFallsBackToVision() async throws {
        for table in [Self.markers, nil] {
            let model = Model(generic: " ", table: table)
            let blocks = try await MllmOcrEngine.recognizeAutomatically(
                Self.makeImage(),
                recognizeText: { try await model.recognize($0) },
                recognizeGeometry: { Self.alignedBlocks },
            )
            let calls = await model.calls
            XCTAssertEqual(calls, [.text, .table])
            if table != nil {
                XCTAssertEqual(blocks.first?.kind, .table)
            } else {
                XCTAssertEqual(blocks.map(\.text), Self.rows.flatMap(\.self))
                XCTAssertTrue(blocks.allSatisfy { $0.kind == .text })
            }
        }
    }

    func testCancelledTableProbeDoesNotReturnPlainText() async throws {
        do {
            _ = try await MllmOcrEngine.recognizeAutomatically(
                Self.makeImage(),
                recognizeText: { task in
                    guard task == .text else { throw CancellationError() }
                    return Self.generic
                },
                recognizeGeometry: { Self.alignedBlocks },
            )
            XCTFail("A cancelled probe must not publish a result")
        } catch is CancellationError {
            // The cancellation must not be swallowed by the optional probe.
        }
    }

    func testGeneratedScreenshotsWithVisionAndOptionalPaddleModel() async throws {
        let client = ProcessInfo.processInfo.environment["AURASHOT_TEST_OCR_PORT"].flatMap(Int.init)
            .map { MllmServerClient(port: $0) }
        let examples: [(cells: [[String]], ruled: Bool, isTable: Bool)] = [
            (Self.rows, true, true),
            (Array(Self.rows.prefix(2)), false, true),
            ([
                ["观测站点", "海拔", "里程"], ["松林入口", "420 m", "0.0 km"],
                ["北岭垭口", "1380 m", "8.2 km"], ["山脊终点", "1640 m", "12.8 km"],
            ], true, true),
            ([["Name and score"], ["Alice scored 98"], ["Bob scored 95"]], false, false),
        ]
        for (cells, ruled, isTable) in examples {
            let image = try await MainActor.run { try Self.drawFixture(cells: cells, ruled: ruled) }
            if let client {
                let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                let start = ContinuousClock.now
                var calls: [OcrTask] = []
                let blocks = try await MllmOcrEngine.recognizeAutomatically(
                    image,
                    recognizeText: { task in
                        calls.append(task)
                        let start = ContinuousClock.now
                        let raw = try await client.ocr(png: png, maxTokens: task.maxTokens, prompt: task.prompt)
                        print("PaddleOCR \(task.rawValue) \(start.duration(to: .now)): \(raw)")
                        return raw
                    },
                    recognizeGeometry: { try await VisionOcrEngine().recognizeGeometry(image) },
                )
                print("Automatic OCR (table=\(isTable)): \(start.duration(to: .now)), calls=\(calls)")
                XCTAssertEqual(blocks.first?.kind, isTable ? .table : .text, OcrTextMapper.layout(for: blocks).text)
                if isTable {
                    let markers = cells.map { "<fcel>" + $0.joined(separator: "<fcel>") }.joined(separator: "<nl>")
                    XCTAssertEqual(blocks.first?.text, try MllmOcrEngine.markdownTable(from: markers))
                } else {
                    XCTAssertEqual(calls, [.text])
                }
            } else {
                let geometry = try await VisionOcrEngine().recognizeGeometry(image)
                XCTAssertEqual(OcrTableLayout(geometry).hasAlignedColumns, isTable, "\(geometry.map(\.text))")
            }
        }
    }

    @MainActor
    private static func drawFixture(cells: [[String]], ruled: Bool) throws -> CGImage {
        let columnCount = max(2, cells.map(\.count).max() ?? 0)
        let width = 56 + 272 * columnCount
        let height = 85 + 75 * cells.count
        let context = try bitmap(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSColor.white.setFill()
        CGRect(x: 0, y: 0, width: width, height: height).fill()
        if ruled {
            context.setStrokeColor(NSColor.gray.cgColor)
            context.setLineWidth(2)
            for row in 0 ... cells.count {
                let y = 40 + 75 * row
                context.move(to: CGPoint(x: 28, y: y))
                context.addLine(to: CGPoint(x: width - 28, y: y))
            }
            for column in 0 ... columnCount {
                let x = 28 + 272 * column
                context.move(to: CGPoint(x: x, y: 40))
                context.addLine(to: CGPoint(x: x, y: 40 + 75 * cells.count))
            }
            context.strokePath()
        }
        for (row, cells) in cells.enumerated() {
            for (column, cell) in cells.enumerated() {
                cell.draw(at: CGPoint(x: 48 + 272 * column, y: height - 105 - 75 * row), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 36), .foregroundColor: NSColor.black,
                ])
            }
        }
        return try XCTUnwrap(context.makeImage())
    }

    private static var alignedBlocks: [OcrBlock] {
        [
            block("Name", x: 10, y: 0), block("Score", x: 161, y: 1, width: 44),
            block("Alice", x: 12, y: 32, width: 49), block("98", x: 185, y: 34, width: 20),
            block("Bob", x: 9, y: 64, width: 20), block("95", x: 186, y: 65, width: 20),
        ]
    }

    private static func block(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat = 40) -> OcrBlock {
        OcrBlock(rect: CGRect(x: x, y: y, width: width, height: 16), text: text, kind: .text, confidence: 1)
    }

    private static func makeImage() throws -> CGImage {
        try XCTUnwrap(bitmap(width: 240, height: 90).makeImage())
    }

    private static func bitmap(width: Int, height: Int) throws -> CGContext {
        try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ))
    }

    private actor Model {
        var calls: [OcrTask] = []
        let generic: String
        let table: String?

        init(generic: String, table: String?) {
            self.generic = generic
            self.table = table
        }

        func recognize(_ task: OcrTask) throws -> String {
            calls.append(task)
            if task == .text {
                return generic
            }
            guard task == .table, let table else { throw OcrError.emptyResult }
            return table
        }
    }

    private actor Geometry {
        var calls = 0
        let blocks: [OcrBlock]

        init(blocks: [OcrBlock]) {
            self.blocks = blocks
        }

        func recognize() -> [OcrBlock] {
            calls += 1
            return blocks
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
        var extraKey = validItems
        extraKey[0]["note"] = "unexpected"
        var booleanIndex = validItems
        booleanIndex[0]["index"] = false
        let invalidResults = [
            encode(missing),
            encode(duplicated),
            encode(reordered),
            encode(extra),
            encode(injectedStructure),
            encode(extraKey),
            encode(booleanIndex),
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

    func testTranslationRequestBoundsOutputAndControlsThinking() throws {
        XCTAssertEqual(OpenAICompatibleTranslationClient.maxTokens(for: "Hello"), 128)
        XCTAssertEqual(OpenAICompatibleTranslationClient.maxTokens(for: String(repeating: "x", count: 5000)), 4096)
        let cases: [(String, String)] = [
            (#"{"data":[{"id":"qwen3-renamed","architecture":"qwen2"}]}"#, "Hello"),
            (#"{"data":[{"id":"alias","architecture":"qwen3"}]}"#, "/no_think\nHello"),
            (#"{"data":[{"id":"Qwen3-Q8_0"}]}"#, "/no_think\nHello"),
            (#"{"data":[{"id":"Hy-MT3-1.8B-Q8_0"}]}"#, "Hello"),
        ]
        for (json, expected) in cases {
            let model = try OpenAICompatibleTranslationClient.localModel(data: jsonData(json), response: response(200))
            let messages = model.prompt(for: "Hello").messages(text: "Hello", target: .automatic, protected: false)
            XCTAssertEqual(messages.compactMap { $0["role"] }, ["system", "user"])
            XCTAssertEqual(messages.last?["content"], expected)
        }
        XCTAssertThrowsError(try OpenAICompatibleTranslationClient.localModel(
            data: jsonData(#"{"data":[{"id":"one"},{"id":"two"}]}"#), response: response(200),
        ))
    }

    func testHyMTUsesOneUserMessageAndPinsAutomaticDirectionAcrossChunks() throws {
        let model = try OpenAICompatibleTranslationClient.localModel(
            data: jsonData(#"{"data":[{"id":"renamed.gguf","architecture":"hunyuan-dense"}]}"#),
            response: response(200),
        )
        let source = "https://example.com/status\n请勿在恢复完成前重启设备。"
        let client = try OpenAICompatibleTranslationClient(
            baseURL: XCTUnwrap(URL(string: "http://127.0.0.1:8311")), model: model.id, apiKey: "", timeout: 120,
            prompt: model.prompt(for: source),
        )
        let request = try client.makeRequest(text: "worker-17", target: .automatic, protected: false)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "renamed.gguf")
        XCTAssertEqual(body["messages"] as? [[String: String]], [[
            "role": "user", "content": "将以下文本翻译为英语，注意只需要输出翻译后的结果，不要额外解释：\n\nworker-17",
        ]])
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let japanese = model.prompt(for: "端末の電源を切らないでください。")
        XCTAssertEqual(japanese.messages(text: "端末", target: .automatic, protected: false), [[
            "role": "user",
            "content": "Translate the following text into Simplified Chinese. Note that you should only output the translated result without any additional explanation:\n\n端末",
        ]])
        let payload = #"[{"index":0,"text":"Status"}]"#
        let protected = model.prompt(for: source).messages(text: payload, target: .japanese, protected: true)
        XCTAssertEqual(protected.compactMap { $0["role"] }, ["user"])
        XCTAssertTrue(protected.first?["content"]?.contains("JSON array into Japanese.") == true)
        XCTAssertTrue(protected.first?["content"]?.hasSuffix("\n\n" + payload) == true)
    }

    func testDefaultTranslationModelPrefersHyMTAndKeepsExplicitOverride() throws {
        /// Directory enumeration can return /private/var for a file under /var.
        func fileIdentifier(_ url: URL) throws -> NSObject {
            let values = try url.resourceValues(forKeys: [.fileResourceIdentifierKey])
            return try XCTUnwrap(values.fileResourceIdentifier as? NSObject)
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let preferred = root.appendingPathComponent("preferred")
        let fallback = root.appendingPathComponent("fallback")
        let qwenDir = preferred.appendingPathComponent("qwen2.5-3b-instruct")
        let hyDir = fallback.appendingPathComponent("hy-mt3-1.8b")
        let hy = hyDir.appendingPathComponent("Hy-MT3-1.8B-Q8_0.gguf")
        let q4 = qwenDir.appendingPathComponent("qwen-Q4_0.gguf")
        let q8 = qwenDir.appendingPathComponent("qwen-Q8_0.gguf")
        defer { try? FileManager.default.removeItem(at: root) }
        for dir in [qwenDir, hyDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        for model in [q4, q8, qwenDir.appendingPathComponent("a-Q8_0-mmproj.gguf")] {
            try Data().write(to: model)
        }
        let dirs = [preferred, fallback]
        let defaultQwen = try MllmTranslationEngine.resolveModel(configured: "", directories: dirs)
        XCTAssertEqual(try fileIdentifier(URL(fileURLWithPath: defaultQwen)), try fileIdentifier(q8))
        try Data().write(to: hy)
        let defaultHy = try MllmTranslationEngine.resolveModel(configured: "", directories: dirs)
        XCTAssertEqual(try fileIdentifier(URL(fileURLWithPath: defaultHy)), try fileIdentifier(hy))
        XCTAssertEqual(try MllmTranslationEngine.resolveModel(configured: q4.path, directories: dirs), q4.path)
        XCTAssertThrowsError(try MllmTranslationEngine.resolveModel(configured: root.path, directories: dirs))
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
        guard let value = ProcessInfo.processInfo.environment["AURASHOT_TEST_TRANSLATION_URL"] else {
            throw XCTSkip("Set AURASHOT_TEST_TRANSLATION_URL to the origin of a real mllm server")
        }
        let baseURL = try XCTUnwrap(URL(string: value))
        let source = "本地推理引擎需要降低内存带宽开销，并避免每个令牌都同步 GPU。"
        let client = try await OpenAICompatibleTranslationClient.local(baseURL: baseURL, source: source)
        let plain = try await client.translate(text: source, target: .english, protected: false)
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

        let english = "AuraShot protects privacy."
        let englishClient = try await OpenAICompatibleTranslationClient.local(baseURL: baseURL, source: english)
        let chinese = try await englishClient.translate(text: english, target: .automatic, protected: false)
        XCTAssertTrue(chinese.range(of: "[\u{4e00}-\u{9fff}]", options: .regularExpression) != nil, chinese)

        // A maximal production chunk must not trip the engine's strict
        // prompt + max_tokens context check (unlike the abandoned 2048 budget).
        let longChunk = String(repeating: "同步完成后请检查备份状态。", count: 92)
        let longTranslation = try await client.translate(text: longChunk, target: .english, protected: false)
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

    func testOpenAICompatibleResponseRejectsTruncatedTranslation() {
        let data = jsonData(#"{"choices":[{"finish_reason":"length","message":{"content":"partial"}}]}"#)
        XCTAssertThrowsError(try OpenAICompatibleTranslationClient.parse(data: data, response: response(200))) { error in
            guard case TranslationError.outputTruncated = error else { return XCTFail("unexpected error: \(error)") }
        }
        XCTAssertThrowsError(
            try OpenAICompatibleTranslationClient.parse(data: data, response: response(200), protected: true),
        ) { error in
            guard case TranslationError.formatProtectionFailed = error else { return XCTFail("unexpected error: \(error)") }
        }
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
