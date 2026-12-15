import CoreGraphics
import Foundation
import Vision

/// Reading-order heuristics for screenshots. Vision already returns useful
/// lines; this layer keeps ordinary pages in visual row order and only switches
/// to column-major order when several rows share a stable two-column gutter.
enum OcrReadingOrder {
    private struct Line {
        var blocks: [OcrBlock]

        var bounds: CGRect {
            blocks.dropFirst().reduce(blocks[0].rect) { $0.union($1.rect) }
        }
    }

    static func sort(_ blocks: [OcrBlock], imageWidth: CGFloat) -> [OcrBlock] {
        guard blocks.count > 1 else { return blocks }
        let lines = makeLines(from: blocks)
        guard let separator = columnSeparator(in: lines, imageWidth: imageWidth) else {
            return lines.flatMap(\.blocks)
        }
        let contentMinY = separator.rows.map { lines[$0].bounds.minY }.min() ?? 0
        var headers: [OcrBlock] = []
        var left: [OcrBlock] = []
        var right: [OcrBlock] = []
        for block in blocks {
            let isCrossColumnHeader = block.rect.maxY <= contentMinY + 2
                && block.rect.minX < separator.x && block.rect.maxX > separator.x
            if isCrossColumnHeader {
                headers.append(block)
            } else if block.rect.midX < separator.x {
                left.append(block)
            } else {
                right.append(block)
            }
        }
        return rowMajor(headers) + rowMajor(left) + rowMajor(right)
    }

    private static func rowMajor(_ blocks: [OcrBlock]) -> [OcrBlock] {
        makeLines(from: blocks).flatMap(\.blocks)
    }

    private static func makeLines(from blocks: [OcrBlock]) -> [Line] {
        var lines: [Line] = []
        for block in blocks.sorted(by: { $0.rect.minY < $1.rect.minY }) {
            if var previous = lines.last {
                let bounds = previous.bounds
                let tolerance = max(4, min(bounds.height, block.rect.height) * 0.65)
                if abs(bounds.midY - block.rect.midY) <= tolerance {
                    previous.blocks.append(block)
                    previous.blocks.sort { $0.rect.minX < $1.rect.minX }
                    lines[lines.count - 1] = previous
                    continue
                }
            }
            lines.append(Line(blocks: [block]))
        }
        return lines
    }

    private static func columnSeparator(
        in lines: [Line],
        imageWidth: CGFloat,
    ) -> (x: CGFloat, rows: [Int])? {
        guard lines.count >= 4, imageWidth > 0 else { return nil }
        var candidates: [(x: CGFloat, row: Int)] = []
        for (row, line) in lines.enumerated() where line.blocks.count >= 2 {
            let sorted = line.blocks.sorted { $0.rect.minX < $1.rect.minX }
            for (left, right) in zip(sorted, sorted.dropFirst()) {
                let gutter = right.rect.minX - left.rect.maxX
                let x = (right.rect.minX + left.rect.maxX) / 2
                if gutter > 32, x > imageWidth * 0.2, x < imageWidth * 0.8 {
                    candidates.append((x, row))
                }
            }
        }
        let tolerance = max(24, imageWidth * 0.025)
        for candidate in candidates {
            let rows = candidates.filter { abs($0.x - candidate.x) <= tolerance }.map(\.row)
            let uniqueRows = Array(Set(rows)).sorted()
            guard uniqueRows.count >= 2 else { continue }
            let leftCount = lines.flatMap(\.blocks).filter { $0.rect.midX < candidate.x }.count
            let rightCount = lines.flatMap(\.blocks).filter { $0.rect.midX >= candidate.x }.count
            guard leftCount >= 2, rightCount >= 2 else { continue }
            // Tables tend to have every cell populated on every row. Prose
            // columns normally have at least one asymmetric wrapped line.
            let hasAsymmetricRow = uniqueRows.contains { row in
                lines[row].blocks.count == 1 || lines.indices.contains(row + 1) && lines[row + 1].blocks.count == 1
            }
            guard hasAsymmetricRow else { continue }
            let xs = candidates.filter { uniqueRows.contains($0.row) }.map(\.x)
            return (xs.reduce(0, +) / CGFloat(xs.count), uniqueRows)
        }
        return nil
    }
}

/// Groups Vision text boxes into visual rows, without depending on OCR
/// reading order. A table should have repeating column anchors in a large
/// fraction of the crop, not just two accidentally aligned rows.
struct OcrTableLayout {
    private struct Cell {
        var rect: CGRect
        var fragments: [String]
    }

    /// Nonempty only when the capture has stable geometric table evidence.
    let rows: [[String]]
    var hasAlignedColumns: Bool {
        !rows.isEmpty
    }

    init(_ blocks: [OcrBlock]) {
        guard blocks.count >= 4 else {
            rows = []
            return
        }
        let sorted = blocks.filter { !$0.rect.isEmpty && $0.rect.midX.isFinite && $0.rect.midY.isFinite }
            .sorted { $0.rect.midY < $1.rect.midY }
        var row: [OcrBlock] = []
        var grouped: [[Cell]] = []
        for block in sorted {
            if let first = row.first,
               abs(block.rect.midY - first.rect.midY) > max(2, min(block.rect.height, first.rect.height) * 0.55)
            {
                grouped.append(Self.cells(in: row))
                row.removeAll(keepingCapacity: true)
            }
            row.append(block)
        }
        if !row.isEmpty {
            grouped.append(Self.cells(in: row))
        }
        rows = Self.hasTableRows(grouped) ? grouped.map { $0.map { $0.fragments.joined(separator: " ") } } : []
    }

    private static func cells(in row: [OcrBlock]) -> [Cell] {
        var cells: [Cell] = []
        for block in row.sorted(by: { $0.rect.minX < $1.rect.minX }) {
            let box = block.rect
            if let index = cells.indices.last,
               box.minX - cells[index].rect.maxX < max(3, min(box.height, cells[index].rect.height) * 0.65)
            {
                // Adjacent words are not separate cells.
                cells[index].rect = cells[index].rect.union(box)
                cells[index].fragments.append(block.text)
            } else {
                cells.append(Cell(rect: box, fragments: [block.text]))
            }
        }
        return cells
    }

    private static func hasTableRows(_ rows: [[Cell]]) -> Bool {
        var recent: [(index: Int, boxes: [CGRect])] = []
        var aligned = Set<Int>()
        for (index, row) in rows.enumerated() where row.count >= 2 {
            let boxes = row.map(\.rect)
            for (previousIndex, previous) in recent {
                let textHeight = max(boxes[0].height, previous[0].height)
                if boxes[0].midY - previous[0].midY <= 6 * textHeight,
                   sharesAlignedColumns(boxes, previous, tolerance: max(3, 0.75 * textHeight))
                {
                    aligned.insert(previousIndex)
                    aligned.insert(index)
                }
            }
            // Allow a sparse or merged row between matched rows without
            // scanning all prior rows for every new candidate.
            recent.append((index, boxes))
            if recent.count > 2 {
                recent.removeFirst()
            }
        }
        return aligned.count >= 2 && aligned.count * 3 >= rows.count * 2 && (rows.count < 4 || aligned.count >= 3)
    }

    private static func sharesAlignedColumns(_ lhs: [CGRect], _ rhs: [CGRect], tolerance: CGFloat) -> Bool {
        var i = 0
        var j = 0
        var rightEdge: CGFloat?
        while i < lhs.count, j < rhs.count {
            let a = lhs[i]
            let b = rhs[j]
            let aligns = abs(a.minX - b.minX) <= tolerance || abs(a.midX - b.midX) <= tolerance
                || abs(a.maxX - b.maxX) <= tolerance
            if aligns {
                // Match nonadjacent columns too: an empty cell can be
                // missing from one row's Vision boxes entirely.
                if let rightEdge, rightEdge < min(a.minX, b.minX) {
                    return true
                }
                rightEdge = max(a.maxX, b.maxX)
                i += 1
                j += 1
            } else if a.midX < b.midX {
                i += 1
            } else {
                j += 1
            }
        }
        return false
    }
}

/// Zero-setup, on-device OCR backed by Apple's Vision framework. Long captures
/// are recognized in overlapping bands so preprocessing never shrinks an entire
/// scrolling screenshot into one short-edge-limited bitmap.
final class VisionOcrEngine: OcrEngine {
    private static let maximumSegmentHeight = 2000
    private static let segmentOverlap = 160
    private static let segmentationThreshold = 2600

    static func segmentRects(width: Int, height: Int) -> [CGRect] {
        guard width > 0, height > 0 else { return [] }
        guard height > segmentationThreshold else {
            return [CGRect(x: 0, y: 0, width: width, height: height)]
        }
        var rects: [CGRect] = []
        var y = 0
        while y < height {
            let length = min(maximumSegmentHeight, height - y)
            rects.append(CGRect(x: 0, y: y, width: width, height: length))
            if y + length == height {
                break
            }
            y += length - segmentOverlap
        }
        return rects
    }

    func recognize(_ image: CGImage) async throws -> [OcrBlock] {
        let blocks = try await recognizeGeometry(image)
        return OcrReadingOrder.sort(blocks, imageWidth: CGFloat(image.width))
    }

    /// Table validation groups the boxes spatially; it does not need the
    /// document-reading-order heuristic unless the result stays plain text.
    func recognizeGeometry(_ image: CGImage) async throws -> [OcrBlock] {
        try Task.checkCancellation()
        let segments = Self.segmentRects(width: image.width, height: image.height)
        if segments.count == 1 {
            return try await recognizeBand(image)
        }
        var recognizedSegments: [[OcrBlock]] = []
        for segment in segments {
            try Task.checkCancellation()
            guard let band = image.cropping(to: segment) else {
                throw OcrError.processFailed("长图分段裁剪失败：\(segment)")
            }
            let recognized = try await recognizeBand(band).map { block in
                var copy = block
                copy.rect = copy.rect.offsetBy(dx: 0, dy: segment.minY)
                return copy
            }
            recognizedSegments.append(recognized)
        }
        return Self.stitch(recognizedSegments, segments: segments, imageHeight: CGFloat(image.height))
    }

    /// Merges overlapping bands before applying ownership boundaries. Vision
    /// can move a line's center across a boundary when the crop changes; a
    /// center-only filter then either emits both copies or drops both.
    static func stitch(
        _ recognized: [[OcrBlock]],
        segments: [CGRect],
        imageHeight: CGFloat,
    ) -> [OcrBlock] {
        struct Candidate {
            var block: OcrBlock
            let segment: Int
            var primary: Bool
            var matched = false
        }

        var candidates: [Candidate] = []
        for (index, blocks) in recognized.enumerated() where segments.indices.contains(index) {
            let segment = segments[index]
            let minimumY = index == 0 ? 0 : segment.minY + CGFloat(segmentOverlap) / 2
            let maximumY = index == segments.count - 1
                ? imageHeight
                : segment.maxY - CGFloat(segmentOverlap) / 2
            for block in blocks {
                let centerY = block.rect.midY
                let primary = centerY >= minimumY
                    && (centerY < maximumY || centerY == maximumY && index == segments.count - 1)
                let candidate = Candidate(block: block, segment: index, primary: primary)
                if let match = candidates.indices.first(where: {
                    candidates[$0].segment != index && isDuplicate(candidates[$0].block, block)
                }) {
                    let previous = candidates[match]
                    candidates[match] = Candidate(
                        block: preferred(previous.block, block),
                        segment: previous.segment,
                        primary: previous.primary || primary,
                        matched: true,
                    )
                } else {
                    candidates.append(candidate)
                }
            }
        }
        return candidates.filter { $0.primary || $0.matched }.map(\.block)
    }

    private static func isDuplicate(_ lhs: OcrBlock, _ rhs: OcrBlock) -> Bool {
        let intersection = lhs.rect.intersection(rhs.rect)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { return false }
        let horizontalOverlap = intersection.width / min(lhs.rect.width, rhs.rect.width)
        let verticalOverlap = intersection.height / min(lhs.rect.height, rhs.rect.height)
        guard horizontalOverlap >= 0.55, verticalOverlap >= 0.45 else { return false }
        let left = normalized(lhs.text)
        let right = normalized(rhs.text)
        if left == right {
            return true
        }
        let unionArea = lhs.rect.width * lhs.rect.height + rhs.rect.width * rhs.rect.height
            - intersection.width * intersection.height
        let iou = unionArea > 0 ? intersection.width * intersection.height / unionArea : 0
        if min(left.count, right.count) >= 2, iou >= 0.25, left.contains(right) || right.contains(left) {
            return true
        }
        guard !left.isEmpty, !right.isEmpty, iou >= 0.3 else { return false }
        let maximumLength = max(left.count, right.count)
        let allowance = maximumLength >= 12 ? max(2, maximumLength / 8) : 1
        return editDistance(left, right) <= allowance
    }

    private static func editDistance(_ lhs: String, _ rhs: String) -> Int {
        let source = Array(lhs)
        let target = Array(rhs)
        var previous = Array(0 ... target.count)
        for (row, left) in source.enumerated() {
            var current = [row + 1] + Array(repeating: 0, count: target.count)
            for (column, right) in target.enumerated() {
                current[column + 1] = min(
                    previous[column + 1] + 1,
                    current[column] + 1,
                    previous[column] + (left == right ? 0 : 1),
                )
            }
            previous = current
        }
        return previous[target.count]
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
    }

    private static func preferred(_ lhs: OcrBlock, _ rhs: OcrBlock) -> OcrBlock {
        if lhs.text.count != rhs.text.count {
            return lhs.text.count > rhs.text.count ? lhs : rhs
        }
        if lhs.confidence != rhs.confidence {
            return lhs.confidence > rhs.confidence ? lhs : rhs
        }
        return lhs.rect.width * lhs.rect.height >= rhs.rect.width * rhs.rect.height ? lhs : rhs
    }

    private func recognizeBand(_ image: CGImage) async throws -> [OcrBlock] {
        try Task.checkCancellation()
        let prepared = OcrImagePreprocessor.prepare(image)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try VNImageRequestHandler(cgImage: prepared.image, options: [:]).perform([request])
        } onCancel: {
            request.cancel()
        }
        try Task.checkCancellation()
        return (request.results ?? []).compactMap { observation -> OcrBlock? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let normalized = prepared.mapBoxToSource(observation.boundingBox)
            return OcrBlock(
                rect: CGRect(
                    x: normalized.minX * CGFloat(image.width),
                    y: (1 - normalized.maxY) * CGFloat(image.height),
                    width: normalized.width * CGFloat(image.width),
                    height: normalized.height * CGFloat(image.height),
                ),
                text: text,
                kind: .text,
                confidence: candidate.confidence,
            )
        }
    }
}
