import CoreGraphics
import Foundation

/// One recognized block of content. `rect` is always in image pixel
/// coordinates (CGImage space), device-independent — the output layer
/// converts to points via the screen's backingScaleFactor.
struct OcrBlock: Sendable {
    enum Kind: Sendable {
        case text
        case title
        case table
        case formula
        case figure
    }

    var rect: CGRect
    var text: String
    var kind: Kind
    var confidence: Float
}

struct OcrTextMapping {
    var blocks: [OcrBlock]
    var ranges: [NSRange]
}

/// Keeps OCR geometry attached to the right text while a model or the user
/// edits the recognized string. Ranges and diff offsets are UTF-16, matching
/// NSString/NSTextView rather than Swift Character counts.
enum OcrTextMapper {
    static func normalizeLineEndings(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    static func layout(for blocks: [OcrBlock]) -> (text: String, ranges: [NSRange]) {
        var text = ""
        var ranges: [NSRange] = []
        for (index, block) in blocks.enumerated() {
            ranges.append(NSRange(location: text.utf16.count, length: block.text.utf16.count))
            text += block.text
            if index != blocks.indices.last {
                text += "\n"
            }
        }
        return (text, ranges)
    }

    static func remap(
        blocks: [OcrBlock],
        ranges: [NSRange],
        oldText: String,
        newText: String,
    ) -> OcrTextMapping {
        guard blocks.count == ranges.count, !blocks.isEmpty else { return OcrTextMapping(blocks: [], ranges: []) }
        let newText = normalizeLineEndings(newText)
        if oldText == newText {
            return OcrTextMapping(blocks: blocks, ranges: ranges)
        }
        if newText.isEmpty {
            return OcrTextMapping(blocks: [], ranges: [])
        }

        // The common model path is one corrected line per Vision line. It is
        // exact, cheap, and avoids sending large OCR pages through a diff.
        let lines = newText.components(separatedBy: .newlines)
        if lines.count == blocks.count {
            var output = OcrTextMapping(blocks: [], ranges: [])
            var location = 0
            for (index, line) in lines.enumerated() {
                let range = NSRange(location: location, length: line.utf16.count)
                var block = blocks[index]
                block.text = line
                output.blocks.append(block)
                output.ranges.append(range)
                location += line.utf16.count + (index == lines.indices.last ? 0 : 1)
            }
            return output
        }

        let oldUnits = Array(oldText.utf16)
        let newUnits = Array(newText.utf16)
        if max(oldUnits.count, newUnits.count) > 20000 {
            return proportionalMapping(
                blocks: blocks,
                ranges: ranges,
                oldCount: oldUnits.count,
                newText: newText,
            )
        }
        let difference = newUnits.difference(from: oldUnits)
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in difference {
            switch change {
            case let .remove(offset, _, _): removed.insert(offset)
            case let .insert(offset, _, _): inserted.insert(offset)
            }
        }

        // Insertions at a block boundary belong to neither block by default;
        // replacements inside a removed block are recovered below. This keeps
        // unchanged neighboring blocks stable across ordinary text edits.
        var beforeInsertions = Array(repeating: 0, count: oldUnits.count + 1)
        var afterInsertions = beforeInsertions
        var newIndex = 0
        for oldIndex in 0 ... oldUnits.count {
            beforeInsertions[oldIndex] = newIndex
            while newIndex < newUnits.count, inserted.contains(newIndex) {
                newIndex += 1
            }
            afterInsertions[oldIndex] = newIndex
            if oldIndex < oldUnits.count, !removed.contains(oldIndex) {
                newIndex += 1
            }
        }

        var output = OcrTextMapping(blocks: [], ranges: [])
        for (index, oldRange) in ranges.enumerated() {
            guard oldRange.location >= 0, NSMaxRange(oldRange) <= oldUnits.count else { continue }
            var start = afterInsertions[oldRange.location]
            var end = beforeInsertions[NSMaxRange(oldRange)]
            let containsRemoval = removed.contains { oldRange.contains($0) }
            if containsRemoval {
                if removed.contains(oldRange.location) {
                    start = beforeInsertions[oldRange.location]
                }
                if removed.contains(NSMaxRange(oldRange) - 1) {
                    end = afterInsertions[NSMaxRange(oldRange)]
                }
            }
            start = min(max(0, start), newUnits.count)
            end = min(max(start, end), newUnits.count)
            guard end > start else { continue }
            var block = blocks[index]
            block.text = NSString(string: newText).substring(with: NSRange(location: start, length: end - start))
            output.blocks.append(block)
            output.ranges.append(NSRange(location: start, length: end - start))
        }
        return normalizedMapping(blocks: output.blocks, rawRanges: output.ranges, newText: newText)
    }

    /// Converts possibly gapped/overlapping diff ranges into complete line
    /// partitions. Joining the returned blocks therefore reproduces newText
    /// exactly, including insertions between two original blocks.
    private static func normalizedMapping(
        blocks: [OcrBlock],
        rawRanges: [NSRange],
        newText: String,
    ) -> OcrTextMapping {
        guard !blocks.isEmpty, blocks.count == rawRanges.count else {
            return OcrTextMapping(blocks: [], ranges: [])
        }
        let lines = newText.components(separatedBy: "\n")
        var lineRanges: [NSRange] = []
        var location = 0
        for (index, line) in lines.enumerated() {
            lineRanges.append(NSRange(location: location, length: line.utf16.count))
            location += line.utf16.count + (index == lines.indices.last ? 0 : 1)
        }
        var grouped: [Int: [OcrBlock]] = [:]
        for (block, range) in zip(blocks, rawRanges) {
            let offset = min(max(0, range.location), newText.utf16.count)
            let line = lineRanges.firstIndex(where: {
                offset >= $0.location && offset <= NSMaxRange($0)
            }) ?? max(0, lines.count - 1)
            grouped[line, default: []].append(block)
        }
        let starts = grouped.keys.sorted()
        var candidates: [OcrBlock] = starts.map { start in
            let group = grouped[start] ?? []
            var combined = group[0]
            for block in group.dropFirst() {
                combined.rect = combined.rect.union(block.rect)
            }
            combined.confidence = group.reduce(Float(0)) { $0 + $1.confidence } / Float(group.count)
            return combined
        }
        guard candidates.count == starts.count, candidates.count <= lines.count else {
            return OcrTextMapping(blocks: [], ranges: [])
        }

        var boundaries: [Int] = []
        for index in candidates.indices.dropFirst() {
            let previous = boundaries.last ?? 0
            let minimum = previous + 1
            let maximum = lines.count - (candidates.count - index)
            boundaries.append(min(max(starts[index], minimum), maximum))
        }
        for index in candidates.indices {
            let firstLine = index == 0 ? 0 : boundaries[index - 1]
            let lastLine = index == candidates.indices.last ? lines.count - 1 : boundaries[index] - 1
            candidates[index].text = lines[firstLine ... lastLine].joined(separator: "\n")
        }
        return OcrTextMapping(blocks: candidates, ranges: layout(for: candidates).ranges)
    }

    private static func proportionalMapping(
        blocks: [OcrBlock],
        ranges: [NSRange],
        oldCount: Int,
        newText: String,
    ) -> OcrTextMapping {
        var output = OcrTextMapping(blocks: [], ranges: [])
        let newCount = newText.utf16.count
        guard oldCount > 0, newCount > 0 else { return output }
        for (index, range) in ranges.enumerated() {
            let start = min(newCount, range.location * newCount / oldCount)
            let end = min(newCount, NSMaxRange(range) * newCount / oldCount)
            guard end > start else { continue }
            var block = blocks[index]
            block.text = NSString(string: newText).substring(with: NSRange(location: start, length: end - start))
            output.blocks.append(block)
            output.ranges.append(NSRange(location: start, length: end - start))
        }
        return normalizedMapping(blocks: output.blocks, rawRanges: output.ranges, newText: newText)
    }
}

/// The seam between the UI and any OCR implementation (see
/// docs/design.md §7). The UI programs only against this protocol from
/// M0 on; the PaddleOCR-VL engine (cpp/pl/mllm via an ObjC++ bridge)
/// slots in at M4 without touching call sites.
protocol OcrEngine: Sendable {
    /// Recognizes the whole image, returning blocks in reading order.
    func recognize(_ image: CGImage) async throws -> [OcrBlock]
}

/// M0–M3 placeholder: always empty. Replaced by PaddleOcrEngine at M4.
struct NullOcrEngine: OcrEngine {
    func recognize(_: CGImage) async throws -> [OcrBlock] {
        []
    }
}
