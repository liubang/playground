// Copyright (c) 2026 The Authors. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import AppKit
import SwiftUI

/// Block and inline caches for MarkdownText. Parsing is the hot path when
/// the transcript reevaluates rows on streaming frames.
private enum MarkdownCache {
    final class BlocksBox: NSObject {
        let value: [MarkdownText.Block]

        init(_ value: [MarkdownText.Block]) {
            self.value = value
        }
    }

    static let blocks: NSCache<NSString, BlocksBox> = {
        let cache = NSCache<NSString, BlocksBox>()
        cache.countLimit = 400
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    final class AttributedBox: NSObject {
        let value: AttributedString

        init(_ value: AttributedString) {
            self.value = value
        }
    }

    static let inline: NSCache<NSString, AttributedBox> = {
        let cache = NSCache<NSString, AttributedBox>()
        cache.countLimit = 800
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
}

/// Incremental block parser for a live (append-only) streaming source,
/// held per MarkdownText view via @State. Scan only appended bytes
/// for a fence-balanced blank-line boundary; every block type
/// terminates at a blank line, so the sealed prefix's blocks are
/// reused as-is and only the growing tail re-parses per frame. Live,
/// one-shot full-text keys never reach the shared NSCache.
final class LiveBlockCache {
    private var previousSource = ""
    private var prefixBlocks: [MarkdownText.Block] = []
    // UTF-8 offsets, never indices from an earlier String. Appending a
    // combining scalar (or LF after CR) can change Character boundaries.
    private var scannedOffset = 0
    private var lineStartOffset = 0
    private var parsedOffset = 0
    private var stableOffset = 0
    private var fence: MarkdownFence?
    private var inTable = false
    private var tableHeader = false
    private var inQuote = false

    func blocks(for source: String) -> [MarkdownText.Block] {
        let bytes = source.utf8
        // Validate the ENTIRE previous input, including the incomplete
        // tail. String.hasPrefix is canonically equivalent, not byte-exact;
        // a normalization replacement could invalidate our byte offsets.
        // This comparison remains linear: the caller supplies snapshots,
        // not trusted deltas, so skipping it would miss prefix edits.
        if !bytes.starts(with: previousSource.utf8) {
            reset()
        }
        scan(source)
        previousSource = source

        guard stableOffset > 0 else {
            return MarkdownText.splitBlocks(source)
        }
        let split = bytes.index(bytes.startIndex, offsetBy: stableOffset)
        if stableOffset > parsedOffset {
            let start = bytes.index(bytes.startIndex, offsetBy: parsedOffset)
            // Both ends follow completed blank lines outside fences.
            // Only newly sealed blocks parse, never the accumulated prefix.
            let sealed = String(decoding: bytes[start ..< split], as: UTF8.self)
            prefixBlocks.append(contentsOf: MarkdownText.splitBlocks(sealed))
            parsedOffset = stableOffset
        }
        if split == bytes.endIndex {
            return prefixBlocks
        }
        let tail = String(decoding: bytes[split...], as: UTF8.self)
        return prefixBlocks + MarkdownText.splitBlocks(tail)
    }

    private func reset() {
        prefixBlocks = []
        scannedOffset = 0
        lineStartOffset = 0
        parsedOffset = 0
        stableOffset = 0
        fence = nil
        inTable = false
        tableHeader = false
        inQuote = false
    }

    /// Scan new bytes once, retaining only the start of an incomplete
    /// line. LF is a byte delimiter, including when CR/LF arrive separately.
    private func scan(_ source: String) {
        let bytes = source.utf8
        var index = bytes.index(bytes.startIndex, offsetBy: scannedOffset)
        var lineStart = bytes.index(bytes.startIndex, offsetBy: lineStartOffset)
        while index < bytes.endIndex {
            let byte = bytes[index]
            let next = bytes.index(after: index)
            scannedOffset += 1
            if byte == 0x0A {
                let line = String(decoding: bytes[lineStart ..< index], as: UTF8.self)
                scanLine(line, endOffset: scannedOffset)
                lineStart = next
                lineStartOffset = scannedOffset
            }
            index = next
        }
    }

    private func scanLine(_ line: String, endOffset: Int) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        // A table consumes ALL pipe rows, even rows that resemble fences.
        // Use the whole parser's predicates and precedence, rather than
        // counting backticks that the parser never visits as fence lines.
        if inTable {
            if MarkdownText.isTableRow(line), !trimmed.isEmpty {
                return
            }
            inTable = false
        }
        if fence == nil, tableHeader, MarkdownText.isSeparatorRow(line) {
            tableHeader = false
            inTable = true
            inQuote = false
            return
        }
        tableHeader = false
        if let open = fence {
            if MarkdownFence(line)?.closes(open) == true {
                fence = nil
            }
            return
        }
        if let opening = MarkdownFence(line) {
            fence = opening
            inQuote = false
            return
        }
        if trimmed.isEmpty {
            stableOffset = endOffset
            inQuote = false
            return
        }
        let isQuote = MarkdownText.parseQuoteLine(line) != nil
        // Consecutive quote lines are consumed by the parser's quote loop,
        // so only the first could be considered a table header.
        if !inQuote || !isQuote {
            tableHeader = MarkdownText.isTableRow(line)
        }
        inQuote = isQuote
    }
}

/// CommonMark fences are closed only by the same marker, with at least as many
/// delimiters and no info string. Shared by the sealed and incremental parsers.
private struct MarkdownFence {
    let marker: Character
    let length: Int
    let language: String?

    init?(_ line: String) {
        var rest = Substring(line)
        for _ in 0 ..< 3 where rest.first == " " {
            rest = rest.dropFirst()
        }
        guard let marker = rest.first, marker == "`" || marker == "~" else { return nil }
        let marks = rest.prefix { $0 == marker }
        guard marks.count >= 3 else { return nil }
        let info = rest[marks.endIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard marker != "`" || !info.contains("`") else { return nil }
        self.marker = marker
        length = marks.count
        language = info.isEmpty ? nil : info
    }

    func closes(_ open: Self) -> Bool {
        marker == open.marker && length >= open.length && language == nil
    }
}

struct MarkdownText: View {
    private let source: String
    private let answerBlocks: [Block]?
    private let artifactLoader: ((ContentPart.Artifact) async -> (data: Data, mediaType: String?)?)?
    /// Live (still-streaming) text: closed code blocks highlight immediately
    /// via the shared cache, while the trailing growing code block highlights
    /// incrementally through a throttled live highlighter so syntax colors
    /// appear during streaming without re-running hljs on every token frame.
    private let live: Bool
    /// A single accent cursor rides the end of the streaming segment.
    private let streamCursor: Bool

    init(source: String, live: Bool = false, streamCursor: Bool = false) {
        self.source = source
        self.live = live
        self.streamCursor = streamCursor
        answerBlocks = nil
        artifactLoader = nil
    }

    init(answerBlocks: [Block], artifactLoader: ((ContentPart.Artifact) async -> (data: Data, mediaType: String?)?)?) {
        self.answerBlocks = answerBlocks
        self.artifactLoader = artifactLoader
        source = ""
        live = false
        streamCursor = false
    }

    /// Per-view append-only scan state. Reuse all safely sealed blocks;
    /// only the unsealed tail parses whole, without polluting the shared
    /// block cache.
    @State private var liveCache = LiveBlockCache()

    enum Block: Equatable {
        case prose(String)
        /// Only produced by a verified transcript projection, never by the ordinary renderer.
        case answerImage(artifact: ContentPart.Artifact, caption: String)
        /// ATX heading line (# … ######); the marker is consumed by
        /// the parser, the view supplies the heading style.
        case heading(level: Int, text: String)
        /// Consecutive list lines grouped into one block so the view
        /// controls inter-item spacing.
        case list([ListItem])
        case code(language: String?, code: String)
        /// GFM pipe table: header row + body rows (the dashed separator
        /// row is consumed by the parser).
        case table(header: [String], rows: [[String]])
        /// Blockquote ("> …"): consecutive quote lines with the ">
        /// markers consumed by the parser; the view draws the leading
        /// bar. Without a real block the text parser strips the
        /// markers into a blockQuote intent SwiftUI Text IGNORES —
        /// the quote silently renders as ordinary prose.
        case quote(String)
        /// Thematic break (---, ***, ___): rendered as a full-width
        /// hairline (the WebUI's .md hr). Left in prose, Apple's inline
        /// parser would reduce it to a single ⸻ glyph — NOT a divider.
        case rule

        var isProse: Bool {
            if case .prose = self {
                return true
            }
            return false
        }
    }

    /// One list line. ordinal == nil is a bullet (-, *, +); checkbox
    /// is non-nil for GFM task items ([ ] / [x]); indent counts
    /// 2-space nesting levels.
    struct ListItem: Equatable {
        let ordinal: Int?
        let indent: Int
        let checkbox: Bool?
        let text: String
    }

    var body: some View {
        let blocks = resolvedBlocks
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                let isTail = index == blocks.count - 1
                blockView(block, cursor: streamCursor && isTail, isLiveTail: live && isTail)
                    .padding(.top, index == 0 ? 0 : blockGap(before: block, after: blocks[index - 1]))
            }
            // A non-prose tail (a growing code block) can't carry the
            // cursor inline — it takes its own line after the block.
            if streamCursor, let last = blocks.last, !last.isProse {
                StreamCursorGlyph()
                    .padding(.top, 8)
            }
        }
        .tint(Theme.primaryText)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func blockView(_ block: Block, cursor: Bool, isLiveTail: Bool) -> some View {
        switch block {
        case let .prose(markdown):
            ProseText(markdown: markdown, cursor: cursor, live: live)
                .frame(maxWidth: Theme.proseWidth, alignment: .leading)
        case let .answerImage(artifact, caption):
            VStack(alignment: .leading, spacing: 8) {
                if let artifactLoader {
                    ArtifactBlockView(artifact: artifact, loader: artifactLoader, fillsProseWidth: true)
                }
                Text(verbatim: caption)
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.muted)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(maxWidth: Theme.proseWidth, alignment: .leading)
        case let .heading(level, text):
            HeadingText(level: level, text: text)
                .frame(maxWidth: Theme.proseWidth, alignment: .leading)
        case let .list(items):
            MarkdownListView(items: items)
                .frame(maxWidth: Theme.proseWidth, alignment: .leading)
        case let .code(language, code):
            CodeBlockView(language: language, code: code, streaming: isLiveTail)
        case let .table(header, rows):
            MarkdownTableView(header: header, rows: rows)
        case let .quote(text):
            QuoteText(text: text)
                .frame(maxWidth: Theme.proseWidth, alignment: .leading)
        case .rule:
            Hairline(axis: .horizontal)
                .frame(maxWidth: Theme.proseWidth)
        }
    }

    /// More space above a heading than below it ties it to the content it introduces.
    private func blockGap(before block: Block, after previous: Block) -> CGFloat {
        if case let .heading(level, _) = block {
            return level <= 2 ? 27 : 21
        }
        if case .heading = previous {
            return 9
        }
        switch block {
        case .answerImage, .code, .table, .quote, .rule: return 20
        case .list: return 12
        default: return 16
        }
    }

    /// Sealed sources go through the shared memoization; live ones
    /// parse incrementally (append-only deltas).
    private var resolvedBlocks: [Block] {
        answerBlocks ?? (live ? liveCache.blocks(for: source) : Self.blocks(source))
    }

    /// Splits on ``` fences and GFM table blocks. An unterminated fence
    /// — the common case mid-stream — treats the rest of the input as
    /// code, so streaming code blocks render as code from the first
    /// line. AttributedString's inline parser has no table support:
    /// without this, pipe tables flatten into run-on paragraphs.
    static func blocks(_ source: String) -> [Block] {
        let key = source as NSString
        if let cached = MarkdownCache.blocks.object(forKey: key) {
            return cached.value
        }
        let blocks = splitBlocks(source)
        // Keys and parsed blocks both retain source text; NSCache's count
        // alone cannot constrain a history containing very large messages.
        let cost = source.utf8.count + blocks.reduce(0) { total, block in
            switch block {
            case let .prose(text): total + text.utf8.count
            case let .heading(_, text): total + text.utf8.count
            case let .list(items): total + items.reduce(0) { $0 + $1.text.utf8.count }
            case let .code(language, code): total + (language?.utf8.count ?? 0) + code.utf8.count
            case let .table(header, rows):
                total + (header + rows.flatMap(\.self)).reduce(0) { $0 + $1.utf8.count }
            case let .quote(text): total + text.utf8.count
            case .answerImage, .rule:
                total
            }
        }
        if cost <= 32 * 1024 * 1024 {
            MarkdownCache.blocks.setObject(MarkdownCache.BlocksBox(blocks), forKey: key, cost: cost)
        }
        return blocks
    }

    private static let answerImageScheme = "loom-image:"

    /// A rejected reference still opts out of legacy placement, but a literal
    /// mention of the scheme (e.g. inside a code block) does not.
    static func containsAnswerImageReference(_ source: String) -> Bool {
        guard source.contains(answerImageScheme),
              let parsed = parseAnswerImageMarkdown(normalizeAnswerLineEndings(source), sourcePositions: false)
        else { return false }
        return parsed.runs.contains { $0.imageURL?.scheme == "loom-image" }
    }

    private static func parseAnswerImageMarkdown(_ source: String, sourcePositions: Bool) -> AttributedString? {
        try? AttributedString(
            markdown: source,
            options: .init(interpretedSyntax: .full, appliesSourcePositionAttributes: sourcePositions),
        )
    }

    static func normalizeAnswerLineEndings(_ source: String) -> String {
        // Use the same Markdown line endings for source positions and block parsing.
        // A trailing CR otherwise leaks into headings and invalidates table rows.
        source.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    static func isAnswerImageID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy { byte in
            switch byte {
            case 48 ... 57, 65 ... 90, 97 ... 122, 45, 95: true // ASCII letters, digits, hyphen, underscore.
            default: false
            }
        }
    }

    /// The wire syntax is deliberately narrower than Markdown image syntax:
    /// one top-level image, on its own line with blank-line boundaries, and
    /// a bare loom-image ID without a link title. Foundation's parsed intent
    /// excludes code, quotes, lists and HTML; the source check enforces the wire shape.
    static func projectAnswerImages(
        in source: String, resolve: (String) -> ContentPart.Artifact?,
    ) -> [Block]? {
        guard source.contains(answerImageScheme) else { return nil }
        let normalized = normalizeAnswerLineEndings(source)
        guard let parsed = parseAnswerImageMarkdown(normalized, sourcePositions: true) else { return nil }
        let lines = normalized.components(separatedBy: "\n")
        let runs = parsed.runs
        var images: [Int: Block] = [:]
        func isBlank(_ line: String) -> Bool {
            line.allSatisfy { $0 == " " || $0 == "\t" }
        }
        for index in runs.indices {
            let run = runs[index]
            guard let url = run.imageURL, let intent = run.presentationIntent,
                  intent.components.map(\.kind) == [.paragraph],
                  index == runs.startIndex || runs[runs.index(before: index)].presentationIntent != intent,
                  runs.index(after: index) == runs.endIndex || runs[runs.index(after: index)].presentationIntent != intent,
                  let position = run.markdownSourcePosition, position.startLine == position.endLine,
                  (1 ... lines.count).contains(position.startLine)
            else { continue }
            let lineNumber = position.startLine - 1
            guard lineNumber == 0 || isBlank(lines[lineNumber - 1]),
                  lineNumber == lines.count - 1 || isBlank(lines[lineNumber + 1])
            else { continue }
            let line = lines[lineNumber].trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("!["), line.hasSuffix(")"),
                  let separator = line.range(of: "](\(answerImageScheme)", options: .backwards)
            else { continue }
            let id = String(line[separator.upperBound ..< line.index(before: line.endIndex)])
            let caption = String(parsed[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
            guard isAnswerImageID(id), url.absoluteString == answerImageScheme + id, !caption.isEmpty,
                  let artifact = resolve(id)
            else { continue }
            images[lineNumber] = .answerImage(artifact: artifact, caption: caption)
        }
        return images.isEmpty ? nil : splitBlocks(lines, answerImages: images)
    }

    /// Splits on code fences, GFM table blocks, thematic breaks and
    /// block-level line structure (headings, list items, blank-line
    /// paragraph breaks). An unterminated fence — the common case
    /// mid-stream — treats the rest of the input as code, so streaming
    /// code blocks render as code from the first line. Three renderer
    /// gaps force this to be real view structure: AttributedString's
    /// inline parser has no table support, SwiftUI's Text ignores
    /// block-level presentationIntent entirely (verified empirically on
    /// macOS 26 — paragraph breaks, headers and lists all collapse into
    /// one run-on paragraph; only inline attributes apply), and a
    /// thematic break reaches Text as the bare "⸻" glyph its intent
    /// carries, not the WebUI's full-width .md hr.
    static func splitBlocks(_ source: String) -> [Block] {
        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return splitBlocks(normalized.components(separatedBy: "\n"), answerImages: [:])
    }

    private static func splitBlocks(_ lines: [String], answerImages: [Int: Block]) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var listItems: [ListItem] = []
        var code: [String] = []
        var fence: MarkdownFence?

        func flushParagraph() {
            let markdown = paragraph.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !markdown.isEmpty {
                blocks.append(.prose(markdown))
            }
            paragraph = []
        }

        func flushList() {
            if !listItems.isEmpty {
                blocks.append(.list(listItems))
                listItems = []
            }
        }

        func flushProse() {
            flushParagraph()
            flushList()
        }

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let delimiter = MarkdownFence(line)
            if let open = fence {
                if delimiter?.closes(open) == true {
                    blocks.append(.code(language: open.language, code: code.joined(separator: "\n")))
                    code = []
                    fence = nil
                } else {
                    code.append(line)
                }
                i += 1
                continue
            }
            if let delimiter {
                flushProse()
                fence = delimiter
                i += 1
                continue
            }
            // Table start: a pipe row immediately followed by the dashed
            // separator row (| --- | :---: | ---: |).
            if i + 1 < lines.count, isTableRow(line), isSeparatorRow(lines[i + 1]) {
                flushProse()
                let header = splitRow(line)
                i += 2
                var rows: [[String]] = []
                while i < lines.count, isTableRow(lines[i]), !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    rows.append(splitRow(lines[i]))
                    i += 1
                }
                blocks.append(.table(header: header, rows: rows))
                continue
            }
            if let image = answerImages[i] {
                flushProse()
                blocks.append(image)
            } else if trimmed.isEmpty {
                flushProse()
            } else if let heading = parseHeading(line) {
                flushProse()
                blocks.append(heading)
            } else if let rule = parseThematicBreak(line),
                      rule.marker != "-" || !rule.solid || paragraph.isEmpty
            {
                // A solid "-" run also reads as a setext heading
                // underline: it only breaks when no paragraph is open
                // (CommonMark). "*"/"_" rules, and spaced-out "- - -"
                // (never a setext underline), interrupt unconditionally.
                flushProse()
                blocks.append(.rule)
            } else if let quoteLine = parseQuoteLine(line) {
                flushProse()
                var quoteLines = [quoteLine]
                while i + 1 < lines.count, let next = parseQuoteLine(lines[i + 1]) {
                    quoteLines.append(next)
                    i += 1
                }
                blocks.append(.quote(quoteLines.joined(separator: "\n")))
            } else if let item = parseListItem(line) {
                flushParagraph()
                listItems.append(item)
            } else {
                flushList()
                paragraph.append(line)
            }
            i += 1
        }
        if let fence {
            blocks.append(.code(language: fence.language, code: code.joined(separator: "\n")))
        } else {
            flushProse()
        }
        return blocks
    }

    /// ATX heading line: up to 3 leading spaces, 1–6 #s, then a space
    /// or end of line (no space → plain prose, e.g. "#hashtag").
    private static func parseHeading(_ line: String) -> Block? {
        var rest = Substring(line)
        var leading = 0
        while rest.first == " ", leading < 3 {
            rest = rest.dropFirst()
            leading += 1
        }
        var level = 0
        while rest.first == "#" {
            rest = rest.dropFirst()
            level += 1
        }
        guard (1 ... 6).contains(level) else { return nil }
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        return .heading(level: level, text: rest.trimmingCharacters(in: .whitespaces))
    }

    /// List item line: optional indent (2 spaces per level), a bullet
    /// (-, *, +) or ordered (1. / 1)) marker, then the text with an
    /// optional GFM task checkbox. Lazy continuation lines are NOT
    /// folded into the previous item — they start a paragraph.
    private static func parseListItem(_ line: String) -> ListItem? {
        var rest = Substring(line)
        var spaces = 0
        while rest.first == " " {
            rest = rest.dropFirst()
            spaces += 1
        }
        var ordinal: Int?
        if let first = rest.first, first == "-" || first == "*" || first == "+" {
            let after = rest.dropFirst()
            guard after.first == " " || after.first == "\t" else { return nil }
            rest = after
        } else {
            var digits = 0
            var index = rest.startIndex
            while index < rest.endIndex, rest[index].isNumber, digits < 9 {
                index = rest.index(after: index)
                digits += 1
            }
            guard digits > 0, index < rest.endIndex,
                  rest[index] == "." || rest[index] == ")" else { return nil }
            ordinal = Int(rest[..<index])
            let after = rest[rest.index(after: index)...]
            guard after.first == " " || after.first == "\t" else { return nil }
            rest = after
        }
        var text = rest.trimmingCharacters(in: .whitespaces)
        var checkbox: Bool?
        if text.hasPrefix("[ ]") {
            checkbox = false
            text = String(text.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        } else if text.hasPrefix("[x]") || text.hasPrefix("[X]") {
            checkbox = true
            text = String(text.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        }
        return ListItem(ordinal: ordinal, indent: spaces / 2, checkbox: checkbox, text: text)
    }

    /// Blockquote line (CommonMark): up to 3 leading spaces, ">",
    /// then one optional space. The marker is consumed; nested quotes
    /// (">>") keep the inner marker as literal text.
    fileprivate static func parseQuoteLine(_ line: String) -> String? {
        var rest = Substring(line)
        var leading = 0
        while rest.first == " ", leading < 3 {
            rest = rest.dropFirst()
            leading += 1
        }
        guard rest.first == ">" else { return nil }
        rest = rest.dropFirst()
        if rest.first == " " {
            rest = rest.dropFirst()
        }
        return String(rest)
    }

    /// Thematic break line (CommonMark): up to 3 leading spaces, then
    /// 3+ of the same -, * or _ marker (spaces/tabs allowed between
    /// them). Returns the marker plus whether the run is solid (no
    /// internal whitespace — only a solid "-" run doubles as a setext
    /// heading underline), or nil for anything else. Whether a solid
    /// "-" break is a rule or a setext underline depends on an open
    /// paragraph, so the caller makes that call.
    private static func parseThematicBreak(_ line: String) -> (marker: Character, solid: Bool)? {
        var rest = Substring(line)
        var leading = 0
        while rest.first == " ", leading < 3 {
            rest = rest.dropFirst()
            leading += 1
        }
        // 4+ leading spaces = indented code, never a rule.
        guard let marker = rest.first, marker != " ", marker != "\t",
              marker == "-" || marker == "*" || marker == "_" else { return nil }
        var count = 0
        var solid = true
        var seenSpace = false
        for char in rest {
            if char == marker {
                if seenSpace {
                    solid = false
                } // marker after a gap
                count += 1
            } else if char == " " || char == "\t" {
                if count > 0 {
                    seenSpace = true
                }
            } else {
                return nil
            }
        }
        return count >= 3 ? (marker, solid) : nil
    }

    /// A line holding at least two pipes (or one leading pipe) — a
    /// candidate table row. Single-pipe prose stays prose. `\|`
    /// (a backslash-escaped pipe) is literal cell content, not a
    /// boundary, so it doesn't count.
    fileprivate static func isTableRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") {
            return true
        }
        return unescapedPipeCount(trimmed) >= 2
    }

    /// Pipes not preceded by an odd-length backslash run: `\|` is an
    /// escaped literal pipe, `\\|` is an escaped backslash then a
    /// boundary pipe.
    private static func unescapedPipeCount(_ line: String) -> Int {
        var count = 0
        var backslashes = 0
        for char in line {
            if char == "\\" {
                backslashes += 1
            } else {
                if char == "|", backslashes % 2 == 0 {
                    count += 1
                }
                backslashes = 0
            }
        }
        return count
    }

    /// The GFM separator row: only pipes, dashes, colons and spaces,
    /// with at least one dash (| --- | :--- |).
    fileprivate static func isSeparatorRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-"), trimmed.contains("|") else { return false }
        return trimmed.allSatisfy { $0 == "|" || $0 == "-" || $0 == ":" || $0 == " " }
    }

    /// Splits a pipe row into trimmed cells, dropping the edge pipes.
    /// GFM escapes a literal in-cell pipe as `\|` — the only way to
    /// put a pipe inside a code span in a table — so splitting must
    /// skip it AND consume the backslash (the GFM spec strips the
    /// escape even inside code spans, unlike normal inline parsing).
    private static func splitRow(_ line: String) -> [String] {
        var row = line.trimmingCharacters(in: .whitespaces)
        if row.hasPrefix("|") {
            row = String(row.dropFirst())
        }
        var cells: [String] = []
        var cell = ""
        var backslashes = 0
        for char in row {
            if char == "\\" {
                backslashes += 1
                cell.append(char)
                continue
            }
            if char == "|" {
                if backslashes % 2 == 0 {
                    cells.append(cell)
                    cell = ""
                } else {
                    // Odd backslashes: the escape pairs with this pipe —
                    // drop the escaping backslash, keep the literal pipe.
                    cell.removeLast()
                    cell.append(char)
                }
            } else {
                cell.append(char)
            }
            backslashes = 0
        }
        cells.append(cell)
        // A trailing edge pipe leaves a final empty cell; drop it.
        if cells.count > 1, cells.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            cells.removeLast()
        }
        return cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

// MARK: - Prose

private let proseLineSpacing: CGFloat = 7

private struct ProseText: View {
    let markdown: String
    /// Append the streaming cursor at the end of this paragraph.
    var cursor = false
    /// Live prose keeps its last render per paragraph instead of caching every partial token sequence.
    var live = false

    /// Per-view render state (same pattern as MarkdownText.liveCache).
    @State private var liveInlineCache = LiveInlineCache()

    var body: some View {
        var text = Text(live ? liveInlineCache.render(markdown) : renderInlineMarkdown(markdown))
        if cursor {
            text = text + Text(" ▍").foregroundStyle(Theme.primaryText)
        }
        return text
            .font(Theme.proseFont)
            .foregroundStyle(Theme.fg)
            .lineSpacing(proseLineSpacing)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The standalone cursor animates only when it isn't part of a Text run.
private struct StreamCursorGlyph: View {
    @State private var dim = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Text("▍")
            .font(Theme.proseFont)
            .foregroundStyle(Theme.primaryText)
            .accessibilityHidden(true)
            .opacity(dim && !reduceMotion ? 0.4 : 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                    dim = true
                }
            }
    }
}

/// The block parser already splits prose at blank lines. Reuse a paragraph's
/// inline rendering across stream frames; only the changing paragraph reparses.
final class LiveInlineCache {
    private var last: (source: String, size: CGFloat, rendered: AttributedString)?

    func render(_ markdown: String, size: CGFloat = Theme.proseSize) -> AttributedString {
        if let last, last.size == size, last.source.utf8.elementsEqual(markdown.utf8) {
            return last.rendered
        }
        let rendered = parseInlineMarkdown(markdown, size: size)
        last = (markdown, size, rendered)
        return rendered
    }
}

/// Inline Markdown shared by prose, headings and table cells. Use the
/// surrounding point size to keep inline code and strong emphasis in scale.
func renderInlineMarkdown(_ source: String, size: CGFloat = Theme.proseSize) -> AttributedString {
    let key = "\(size)|\(source)" as NSString
    if let cached = MarkdownCache.inline.object(forKey: key) {
        return cached.value
    }
    let rendered = parseInlineMarkdown(source, size: size)
    // Include the full key and the attributed characters. Runs and
    // attributes add overhead, so charge a conservative multiple.
    let cost = source.utf8.count + rendered.characters.count * 8
    if cost <= 64 * 1024 * 1024 {
        MarkdownCache.inline.setObject(MarkdownCache.AttributedBox(rendered), forKey: key, cost: cost)
    }
    return rendered
}

/// Single tildes in numeric ranges (e.g. 6~8°C) are prose, not GFM
/// strikethrough delimiters. Leave escaped text, code spans and ~~ pairs
/// alone so intentional Markdown keeps its original meaning.
func escapeNumericRangeTildes(_ source: String) -> String {
    guard source.contains("~") else { return source }
    let chars = Array(source)
    var result = ""
    result.reserveCapacity(source.utf8.count)
    var codeDelimiter = 0
    var i = 0
    while i < chars.count {
        let char = chars[i]
        if char == "`" {
            var end = i + 1
            while end < chars.count, chars[end] == "`" {
                end += 1
            }
            let count = end - i
            var slashes = 0
            var j = i
            while j > 0, chars[j - 1] == "\\" {
                slashes += 1
                j -= 1
            }
            if slashes.isMultiple(of: 2) {
                if codeDelimiter == count {
                    codeDelimiter = 0
                } else if codeDelimiter == 0 {
                    // An unmatched backtick is literal text, not a code span.
                    var closing = end
                    while closing < chars.count {
                        if chars[closing] != "`" {
                            closing += 1
                            continue
                        }
                        var next = closing + 1
                        while next < chars.count, chars[next] == "`" {
                            next += 1
                        }
                        if next - closing == count {
                            break
                        }
                        closing = next
                    }
                    if closing < chars.count {
                        codeDelimiter = count
                    }
                }
            }
            result.append(contentsOf: chars[i ..< end])
            i = end
            continue
        }
        if char == "~", codeDelimiter == 0, i + 1 < chars.count {
            // Skip backslash escapes to find the actual preceding character.
            var j = i
            while j > 0, chars[j - 1] == "\\" {
                j -= 1
            }
            if j > 0, chars[j - 1].isNumber, chars[i + 1].isNumber,
               j < 2 || chars[j - 2] != "~",
               i + 2 == chars.count || chars[i + 2] != "~",
               (i - j).isMultiple(of: 2)
            {
                result.append("\\")
            }
        }
        result.append(char)
        i += 1
    }
    return result
}

private func parseInlineMarkdown(_ source: String, size: CGFloat) -> AttributedString {
    typealias SwiftUIAttrs = AttributeScopes.SwiftUIAttributes

    guard var parsed = try? AttributedString(
        markdown: escapeNumericRangeTildes(source),
        options: .init(interpretedSyntax: .full),
    ) else {
        return AttributedString(source)
    }
    for run in parsed.runs {
        // Raw prose (including live text and unresolved references) can show the
        // alt text, but only a verified artifact block may display a Loom image.
        if run.imageURL?.scheme == "loom-image" {
            parsed[run.range].imageURL = nil
        }
        if run.link?.scheme == "loom-image" {
            parsed[run.range].link = nil
        }
        // A link stays recognizable without letting system blue dominate the response.
        if run.link != nil, run.link?.scheme != "loom-image" {
            parsed[run.range][SwiftUIAttrs.ForegroundColorAttribute.self] = Theme.primaryText
            parsed[run.range][SwiftUIAttrs.UnderlineStyleAttribute.self] = .single
        }
        // Let paths and commands inherit the surrounding text color.
        // A code span that is also a link uses the link's underline and tint instead of a fill.
        if run.inlinePresentationIntent?.contains(.code) == true {
            if run.link == nil {
                parsed[run.range][SwiftUIAttrs.BackgroundColorAttribute.self] = Theme.inlineCodeBackground
            }
            parsed[run.range][SwiftUIAttrs.FontAttribute.self] =
                Font.system(size: max(Theme.textXs, size - 1.5), design: .monospaced)
            continue
        }
        if let intent = run.presentationIntent,
           let level = (1 ... 6).first(where: { level in
               intent.components.contains { $0.kind == .header(level: level) }
           })
        {
            parsed[run.range][SwiftUIAttrs.FontAttribute.self] =
                Font.system(size: markdownHeadingSize(level), weight: .semibold)
            continue
        }
        // Strong emphasis stays clearly above regular-weight prose while preserving italics.
        if let intent = run.inlinePresentationIntent, intent.contains(.stronglyEmphasized) {
            let font = Font.system(size: size, weight: .semibold)
            parsed[run.range][SwiftUIAttrs.FontAttribute.self] = intent.contains(.emphasized) ? font.italic() : font
        }
    }
    return parsed
}

// MARK: - Heading / list blocks

/// Shared prose hierarchy: h1 22, h2 18, h3 16, h4–h6 15.
func markdownHeadingSize(_ level: Int) -> CGFloat {
    switch level {
    case 1: 22
    case 2: 18
    case 3: 16
    default: 15
    }
}

/// Inline code keeps its explicit mono font inside headings.
private struct HeadingText: View {
    let level: Int
    let text: String

    var body: some View {
        let size = markdownHeadingSize(level)
        Text(renderInlineMarkdown(text, size: size))
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(Theme.heading)
            .lineSpacing(5)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityHeading(level == 1 ? .h1 : (level == 2 ? .h2 : (level == 3 ? .h3 : .h4)))
    }
}

/// Give quotations their own surface rather than coloring their text as an accent.
private struct QuoteText: View {
    let text: String

    var body: some View {
        Text(renderInlineMarkdown(text))
            .font(Theme.proseFont)
            .foregroundStyle(Theme.muted)
            .lineSpacing(proseLineSpacing)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Theme.cardSurface, in: .rect(cornerRadius: Theme.radiusMd))
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(Theme.borderStrong)
                    .frame(width: 2)
                    .padding(.vertical, 8)
                    .allowsHitTesting(false)
            }
    }
}

/// Give a list one marker column so the text stays aligned when the ordinal gains a digit.
private struct MarkdownListView: View {
    let items: [MarkdownText.ListItem]

    var body: some View {
        let markerWidth = markerWidth
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    marker(item)
                        .frame(width: markerWidth, alignment: .trailing)
                    Text(renderInlineMarkdown(item.text))
                        .font(Theme.proseFont)
                        .foregroundStyle(Theme.fg)
                        .lineSpacing(proseLineSpacing)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, CGFloat(item.indent) * 16)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var markerWidth: CGFloat {
        guard let largest = items.lazy.compactMap(\.ordinal).max() else { return 16 }
        let font = NSFont.monospacedDigitSystemFont(ofSize: Theme.textSm, weight: .medium)
        return max(16, ceil(("\(largest)." as NSString).size(withAttributes: [.font: font]).width))
    }

    @ViewBuilder
    private func marker(_ item: MarkdownText.ListItem) -> some View {
        if let checked = item.checkbox {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: 12))
                .foregroundStyle(checked ? Theme.successText : Theme.muted)
                .accessibilityLabel(checked ? "已勾选" : "未勾选")
        } else if let ordinal = item.ordinal {
            Text(verbatim: "\(ordinal).")
                .font(.system(size: Theme.textSm, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.muted)
                .fixedSize()
        } else {
            Text("•")
                .font(.system(size: Theme.textSm))
                .foregroundStyle(Theme.muted)
        }
    }
}

// MARK: - Table (.md table)

/// Give a trailing measurement unit its own line without reinterpreting
/// ordinary parentheses or taking text out of code spans and links.
struct MarkdownTableHeader {
    let title: AttributedString
    let unit: String?

    init(_ source: String) {
        let text = renderInlineMarkdown(source.isEmpty ? " " : source, size: Theme.textSm)
        if let (title, unit) = Self.splitUnit(in: text) {
            self.title = title
            self.unit = unit
        } else {
            title = text
            unit = nil
        }
    }

    private static func splitUnit(in text: AttributedString) -> (AttributedString, String)? {
        let characters = text.characters
        let open: Character
        switch characters.last {
        case ")": open = "("
        case "）": open = "（"
        default: return nil
        }
        guard let start = characters.lastIndex(of: open),
              let titleEnd = characters[..<start].lastIndex(where: { !$0.isWhitespace })
        else { return nil }

        let unit = String(characters[characters.index(after: start) ..< characters.index(before: characters.endIndex)])
            .trimmingCharacters(in: .whitespaces)
        guard !unit.isEmpty, isMeasurementUnit(unit), text[start...].runs.allSatisfy({ run in
            run.inlinePresentationIntent == nil && run.link == nil && run.imageURL == nil
        }) else { return nil }
        return (AttributedString(text[..<characters.index(after: titleEnd)]), unit)
    }

    private static func isMeasurementUnit(_ unit: String) -> Bool {
        // Compound units such as km/h and μg/m³ are still only one caption.
        unit.split(omittingEmptySubsequences: false) { "/·⋅".contains($0) }.allSatisfy { factor in
            var symbol = factor.trimmingCharacters(in: .whitespaces)[...]
            if let last = symbol.last, "²³23".contains(last) {
                symbol = symbol.dropLast()
                if symbol.hasSuffix("^") {
                    symbol = symbol.dropLast()
                }
            }
            return unitSymbols.contains(symbol)
        }
    }

    private static let unitSymbols: Set<Substring> = [
        "%", "‰", "°", "°C", "°F", "℃", "℉", "K",
        "μm", "µm", "mm", "cm", "m", "km", "in", "ft", "mi",
        "μg", "µg", "ug", "mg", "g", "kg", "t", "lb", "mL", "ml", "L",
        "ns", "μs", "µs", "us", "ms", "s", "min", "h", "d", "Hz", "kHz", "MHz", "GHz",
        "B", "KB", "MB", "GB", "TB", "KiB", "MiB", "GiB", "TiB", "bit", "bps", "Mbps", "Gbps",
        "V", "A", "W", "kW", "Wh", "kWh", "Pa", "hPa", "kPa", "MPa", "bar", "dB",
        "毫米", "厘米", "米", "千米", "公里", "微克", "毫克", "克", "千克", "吨", "毫升", "升",
        "毫秒", "秒", "分钟", "小时", "天", "元", "万元", "亿元", "次", "人", "个", "条",
    ]
}

/// Prose-like table with quiet rules. Fall back to horizontal scrolling rather than squeezing data.
private struct MarkdownTableView: View {
    let header: [String]
    let rows: [[String]]

    private var columnCount: Int {
        max(header.count, rows.map(\.count).max() ?? 0)
    }

    /// One flag per column: every non-empty body cell is numeric-ish.
    /// Missing-data placeholders ("—", "无数据", …) don't disqualify
    /// a column, but at least one real value must exist.
    private var numericColumns: [Bool] {
        (0 ..< columnCount).map { col in
            var sawValue = false
            for row in rows where col < row.count {
                let cell = row[col].trimmingCharacters(in: .whitespaces)
                if cell.isEmpty || Self.missingMarkers.contains(cell) {
                    continue
                }
                guard Self.isNumericCell(cell) else { return false }
                sawValue = true
            }
            return sawValue
        }
    }

    private static let missingMarkers: Set<String> = [
        "—", "–", "-", "N/A", "n/a", "无数据", "暂无", "未知", "无预报",
    ]

    /// A leading digit or sign, then only digits, separators, units
    /// and ASCII letters: "24.0 / 11.9", "10%", "116", "10°C+".
    private static func isNumericCell(_ text: String) -> Bool {
        guard let first = text.first else { return false }
        guard first.isNumber || "-+~−".contains(first) else { return false }
        return text.allSatisfy {
            $0.isNumber || ".,/ %°~:+-−()".contains($0) || ($0.isASCII && $0.isLetter)
        }
    }

    var body: some View {
        let numeric = numericColumns
        let compact = table(numeric: numeric, spacing: 16)
        return ViewThatFits(in: .horizontal) {
            if numeric.count >= 4 {
                table(numeric: numeric, spacing: 26)
            }
            compact
            HScrollFade(color: Theme.bg0) { compact }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func table(numeric: [Bool], spacing: CGFloat) -> some View {
        Grid(alignment: .leading, horizontalSpacing: spacing, verticalSpacing: 0) {
            tableRow(header, numeric: numeric, isHeader: true)
            separator(isHeader: true)
            ForEach(rows.indices, id: \.self) { row in
                tableRow(rows[row], numeric: numeric, isHeader: false)
                if row != rows.indices.last {
                    separator(isHeader: false)
                }
            }
        }
    }

    private func separator(isHeader: Bool) -> some View {
        // Span the proposed canvas width; the cells still keep their readable widths.
        Rectangle()
            .fill(isHeader ? Theme.primaryText.opacity(0.42) : Theme.fg.opacity(0.11))
            .frame(height: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func tableRow(_ cells: [String], numeric: [Bool], isHeader: Bool) -> some View {
        let cellMaxWidth: CGFloat = numeric.count <= 2 ? 380 : 260
        return GridRow(alignment: .firstTextBaseline) {
            ForEach(numeric.indices, id: \.self) { col in
                cell(
                    text: col < cells.count ? cells[col] : "", numeric: numeric[col],
                    isHeader: isHeader, isFirst: col == 0, maxWidth: cellMaxWidth,
                )
            }
        }
    }

    private func cell(text: String, numeric: Bool, isHeader: Bool, isFirst: Bool, maxWidth: CGFloat) -> some View {
        let size = isHeader ? Theme.textSm : Theme.proseSize
        let weight: Font.Weight = isHeader || isFirst ? .medium : .regular
        let font = Font.system(size: size, weight: weight)
        let color = if isHeader {
            Theme.hint
        } else if Self.missingMarkers.contains(text) {
            Theme.muted
        } else {
            isFirst ? Theme.heading : Theme.fg
        }
        return CellTextWidthLimit(maxWidth: maxWidth) {
            Text(isHeader ? headerLabel(text) : renderInlineMarkdown(text.isEmpty ? " " : text, size: size))
                .font(numeric && !isHeader ? font.monospacedDigit() : font)
                .foregroundStyle(color)
                .lineSpacing(isHeader ? 2 : 4)
                .multilineTextAlignment(numeric ? .trailing : .leading)
                .textSelection(.enabled)
        }
        .padding(.top, isHeader ? 2 : 10)
        .padding(.bottom, isHeader ? 11 : 10)
        .gridColumnAlignment(numeric ? .trailing : .leading)
        .accessibilityAddTraits(isHeader ? .isHeader : [])
    }

    private func headerLabel(_ source: String) -> AttributedString {
        let header = MarkdownTableHeader(source)
        guard let unit = header.unit else { return header.title }
        var label = header.title
        var caption = AttributedString("\n\(unit)")
        caption.swiftUI.font = .system(size: Theme.textXs)
        label.append(caption)
        return label
    }

    /// Reserve each cell's readable width; Grid may propose less than its ideal width
    /// even when the table has room. Long text wraps at the cap, not at arbitrary column widths.
    private struct CellTextWidthLimit: Layout {
        let maxWidth: CGFloat

        private var textProposal: ProposedViewSize {
            ProposedViewSize(width: maxWidth, height: nil)
        }

        func sizeThatFits(proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
            subviews.first?.sizeThatFits(textProposal) ?? .zero
        }

        func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
            subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: textProposal)
        }

        func explicitAlignment(
            of guide: VerticalAlignment, in _: CGRect, proposal _: ProposedViewSize,
            subviews: Subviews, cache _: inout (),
        ) -> CGFloat? {
            guard guide == .firstTextBaseline, let text = subviews.first else { return nil }
            return text.dimensions(in: textProposal)[guide]
        }
    }
}

// MARK: - Code block (.md pre)

/// Throttled live syntax highlighter for a growing streaming code block.
/// Highlights immediately on the first chunk and after each short throttle
/// window (50ms after a newline, 120ms mid-line). Between highlights, newly
/// streamed characters append seamlessly as plain mono to the already-colored
/// prefix, with a trailing refresh task ensuring mid-line pauses still color.
@MainActor
final class LiveCodeHighlighter {
    static let sameLineInterval: Duration = .milliseconds(120)
    static let newlineInterval: Duration = .milliseconds(50)

    private var lastLanguage: String?
    private var lastCode = ""
    private var lastHighlighted: AttributedString?
    private var lastRunAt: ContinuousClock.Instant?
    private var pendingRefresh: Task<Void, Never>?
    private let nowProvider: () -> ContinuousClock.Instant
    private let highlightFn: @MainActor (String, String?) -> AttributedString

    init(
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
        highlight: @escaping @MainActor (String, String?) -> AttributedString = {
            SyntaxHighlighter.attributedUncached($0, language: $1)
        },
    ) {
        nowProvider = now
        highlightFn = highlight
    }

    func render(
        code: String,
        language: String?,
        onRefresh: @escaping @MainActor () -> Void,
    ) -> AttributedString {
        guard SyntaxHighlighter.normalizedLanguage(language) != nil,
              code.utf8.count <= SyntaxHighlighter.liveHighlightMaxBytes
        else {
            cancel()
            lastLanguage = language
            lastCode = code
            lastHighlighted = nil
            lastRunAt = nil
            return SyntaxHighlighter.plain(code)
        }
        if language == lastLanguage, code == lastCode, let cached = lastHighlighted {
            return cached
        }
        let now = nowProvider()
        let isAppend = language == lastLanguage
            && !lastCode.isEmpty
            && code.utf8.starts(with: lastCode.utf8)
        if isAppend, let prefix = lastHighlighted, let lastRunAt {
            let split = code.utf8.index(code.utf8.startIndex, offsetBy: lastCode.utf8.count)
            let suffix = String(decoding: code.utf8[split...], as: UTF8.self)
            let interval = suffix.contains("\n") ? Self.newlineInterval : Self.sameLineInterval
            let elapsed = now - lastRunAt
            if elapsed < interval {
                scheduleRefresh(after: interval - elapsed, onRefresh: onRefresh)
                var combined = prefix
                combined.append(SyntaxHighlighter.plain(suffix))
                return combined
            }
        }
        cancel()
        let highlighted = highlightFn(code, language)
        lastLanguage = language
        lastCode = code
        lastHighlighted = highlighted
        lastRunAt = now
        return highlighted
    }

    func cancel() {
        pendingRefresh?.cancel()
        pendingRefresh = nil
    }

    private func scheduleRefresh(after delay: Duration, onRefresh: @escaping @MainActor () -> Void) {
        guard pendingRefresh == nil else { return }
        pendingRefresh = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.pendingRefresh = nil
            onRefresh()
        }
    }
}

struct CodeBlockView: View {
    let language: String?
    let code: String
    /// Active streaming tail code block: uses throttled uncached highlighting.
    var streaming = false

    @State private var copyFeedbackID: UUID?
    @State private var liveHighlighter = LiveCodeHighlighter()
    @State private var liveHighlightTick = 0

    private var copied: Bool {
        copyFeedbackID != nil
    }

    private var highlightedCode: AttributedString {
        let displayCode = code.isEmpty ? " " : code
        if streaming {
            _ = liveHighlightTick
            return liveHighlighter.render(code: displayCode, language: language) {
                liveHighlightTick &+= 1
            }
        }
        return SyntaxHighlighter.attributed(displayCode, language: language)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline(axis: .horizontal)
            HScrollFade(color: Theme.codeWellSurface) {
                Text(highlightedCode)
                    .lineSpacing(5)
                    .textSelection(.enabled)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
            }
        }
        .outlinedSurface(Theme.codeWellSurface, radius: Theme.radiusLg, clipped: true)
        .onChange(of: streaming) { _, isStreaming in
            if !isStreaming {
                liveHighlighter.cancel()
            }
        }
        .onDisappear {
            liveHighlighter.cancel()
        }
        .task(id: copyFeedbackID) {
            guard let feedbackID = copyFeedbackID else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled, copyFeedbackID == feedbackID {
                copyFeedbackID = nil
            }
        }
    }

    private var header: some View {
        let name = language?.split(whereSeparator: \.isWhitespace).first.map(String.init)
        let copyLabel = name.map { "复制 \($0) 代码" } ?? "复制代码"
        return HStack(spacing: 8) {
            Image(systemName: "chevron.left.forwardslash.chevron.right")
                .font(.system(size: Theme.textSm, weight: .medium))
                .foregroundStyle(Theme.muted)
                .accessibilityHidden(true)
            Text(name ?? "代码")
                .font(Theme.monoSm.weight(.medium))
                .foregroundStyle(Theme.hint)
                .lineLimit(1)
            Spacer(minLength: 6)

            GhostButton(.inline, hoverBackground: Theme.controlHighlight, action: copy) {
                Label(copied ? LoomCopy.copied : LoomCopy.copy, systemImage: copied ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(copied ? Theme.successText : Theme.hint)
                    .frame(minWidth: 50)
            }
            .fixedSize()
            .help(copied ? LoomCopy.copied : copyLabel)
            .accessibilityLabel(copyLabel)
            .accessibilityValue(copied ? LoomCopy.copied : "")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 36)
        .background(Theme.bg2)
    }

    private func copy() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        copyFeedbackID = pasteboard.setString(code, forType: .string) ? UUID() : nil
    }
}
