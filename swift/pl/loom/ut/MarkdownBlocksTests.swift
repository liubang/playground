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
@testable import Loom
import SwiftUI
import XCTest

/// MarkdownText block splitting: the live incremental parser
/// (LiveBlockCache) must agree with the whole-source parser at EVERY
/// append step of a stream — the transcript renders their output
/// directly, so a divergence would show up as flickering or
/// mis-parsed blocks while tokens stream in.
final class MarkdownBlocksTests: XCTestCase {
    // MARK: Whole-source splitBlocks (baseline behavior)

    func testProseAndCodeFenceSplit() {
        let blocks = MarkdownText.splitBlocks("hello\n\n```swift\nlet a = 1\n```\n\nbye")
        XCTAssertEqual(blocks, [
            .prose("hello"),
            .code(language: "swift", code: "let a = 1"),
            .prose("bye"),
        ])
    }

    func testUnterminatedFenceTreatsRestAsCode() {
        let blocks = MarkdownText.splitBlocks("intro\n\n```py\nprint(1)\nprint(2)")
        XCTAssertEqual(blocks, [
            .prose("intro"),
            .code(language: "py", code: "print(1)\nprint(2)"),
        ])
    }

    func testTableBlock() {
        let blocks = MarkdownText.splitBlocks("| a | b |\n| --- | --- |\n| 1 | 2 |")
        XCTAssertEqual(blocks, [
            .table(header: ["a", "b"], rows: [["1", "2"]]),
        ])
    }

    func testTableHeaderSeparatesUnitsWithoutRewritingInlineMarkup() {
        for (source, title, unit) in [
            ("最高 / 最低 (°C)", "最高 / 最低", "°C"),
            ("降雨（毫米）", "降雨", "毫米"),
            ("最大风 (km/h)", "最大风", "km/h"),
            ("PM2.5 (μg/m³)", "PM2.5", "μg/m³"),
            ("内存（MiB）", "内存", "MiB"),
        ] {
            let label = MarkdownTableHeader(source)
            XCTAssertEqual(String(label.title.characters), title)
            XCTAssertEqual(label.unit, unit)
        }
        let linked = MarkdownTableHeader("[降水](https://example.test/weather) (mm)")
        XCTAssertEqual(linked.unit, "mm")
        XCTAssertEqual(linked.title.runs.first?.link?.absoluteString, "https://example.test/weather")
        let untouched = [
            "状态（可选）", "API (GET)", "Latency (p95)", "版本（v2）", "单位 ()", "(mm)",
            "`time (ms)`", "[延时 (ms)](https://example.test)", "速度 **(m/s)**", "速度 (m/)",
        ]
        for source in untouched {
            let label = MarkdownTableHeader(source)
            XCTAssertNil(label.unit, source)
            XCTAssertEqual(String(label.title.characters), String(renderInlineMarkdown(source).characters))
        }
    }

    @MainActor
    func testTableUsesCanvasAndFullWidthRulesEvenWithWrappedCells() throws {
        let longText = String(repeating: "局部多云，下午可能有阵雨。", count: 6)
        // The empty first column is a stable sample point clear of glyphs and column gaps.
        let source = """
        |  | \(longText) | 降水 (mm) |
        | --- | --- | --- |
        |  | \(longText) | 0.0 |
        |  | 阴 | 2.0 |
        """
        let size = CGSize(width: 520, height: 360)
        for scheme in [ColorScheme.dark, .light] {
            try withHostedTable(source, size: size, scheme: scheme) { host in
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                func pixels(_ points: CGFloat) -> Int {
                    Int(points * CGFloat(bitmap.pixelsWide) / size.width)
                }
                func color(_ x: CGFloat, _ y: Int) throws -> NSColor {
                    try XCTUnwrap(bitmap.colorAt(x: pixels(x), y: y))
                }

                let gutter: CGFloat = 2
                let canvas = try color(gutter, pixels(350))
                let sampleColumns: [CGFloat] = [gutter, 40, 100, 170, 230, 290]
                let stripes = try (0 ..< pixels(325)).filter { try color(gutter, $0) != canvas }
                let rules = try stripes.filter { y in
                    let ink = try color(gutter, y)
                    return try sampleColumns.dropFirst().allSatisfy { try color($0, y) == ink }
                }
                let headerRule = try XCTUnwrap(rules.first, "Missing the full-width header rule in \(scheme).")
                let rowRule = try XCTUnwrap(
                    rules.first { $0 > headerRule + pixels(4) },
                    "Missing the full-width row rule in \(scheme).",
                )
                XCTAssertGreaterThan(headerRule, pixels(52), "The long header should wrap on the same canvas.")
                XCTAssertGreaterThan(rowRule - headerRule, pixels(52), "The long body cell should wrap.")
                XCTAssertNotEqual(try color(gutter, headerRule), try color(gutter, rowRule))
                for x in sampleColumns {
                    XCTAssertEqual(try color(x, headerRule - pixels(3)), canvas, "\(scheme), x=\(x)")
                }
            }
        }
    }

    @MainActor
    func testDenseWeatherTableOnlyScrollsWhenItDoesNotFit() throws {
        let source = """
        | 日期 | 星期 | 天气 | 最高/最低 (°C) | 降水 (mm) | 降水概率 | 最大风 (km/h) | PM2.5 (μg/m³) | 等级 |
        | --- | --- | --- | --- | --- | --- | --- | --- | --- |
        | 12-20 | 周日 | 晴 | -0.6 / -10.2 | 0.0 | 0% | 7.1 | 155 | 重度污染 |
        | 12-21 | 周一 | 晴 | 1.3 / -9.1 | 0.0 | 0% | 8.7 | 172 | 重度污染 |
        | 12-22 | 周二 | 晴间多云 | 0.9 / -9.2 | 0.0 | 0% | 7.2 | 288 | 重度污染 |
        | 12-23 | 周三 | 阴 | 3.2 / -7.2 | 0.0 | 0% | 8.3 | 251 | 重度污染 |
        | 12-24 | 周四 | 阴 | -0.1 / -6.2 | 0.0 | 2% | 6.8 | 159 | 重度污染 |
        | 12-25 | 周五 | 晴 | -0.1 / -9.4 | 0.0 | 2% | 24.3 | — | 无预报 |
        | 12-26 | 周六 | 晴 | -1.3 / -9.8 | 0.0 | 0% | 7.2 | — | 无预报 |
        """
        func findScrollView(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(findScrollView).first
        }

        for scheme in [ColorScheme.dark, .light] {
            try withHostedTable(source, size: CGSize(width: 640, height: 360), scheme: scheme) { host in
                XCTAssertNil(findScrollView(host), "A table that fits the prose width should not scroll.")
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let scale = CGFloat(bitmap.pixelsWide) / 640
                let middle = Int(320 * scale)
                let left = Int(2 * scale)
                let right = Int(616 * scale)
                let canvas = try XCTUnwrap(bitmap.colorAt(x: right, y: bitmap.pixelsHigh - 2))
                let rules = (0 ..< bitmap.pixelsHigh).filter { y in
                    guard let ink = bitmap.colorAt(x: left, y: y), ink != canvas else { return false }
                    return bitmap.colorAt(x: middle, y: y) == ink && bitmap.colorAt(x: right, y: y) == ink
                }
                let headerRule = try XCTUnwrap(rules.first, "The table should use the available width in \(scheme).")
                let starts = rules.filter { !rules.contains($0 - 1) }
                XCTAssertEqual(starts.count, 7, "Expect one rule below the header and six between days.")
                for (previous, current) in zip(starts, starts.dropFirst()) {
                    XCTAssertLessThan(current - previous, Int(46 * scale), "Short values should not wrap.")
                }
                XCTAssertLessThan(headerRule, Int(52 * scale), "The header should need only two lines.")
                let lastRule = try XCTUnwrap(starts.last)
                XCTAssertTrue((lastRule + Int(8 * scale) ..< bitmap.pixelsHigh).contains { y in
                    bitmap.colorAt(x: Int(24 * scale), y: y).map { $0 != canvas } == true
                }, "The last day should still be visible below the final rule.")
            }
        }
        try withHostedTable(source, size: CGSize(width: 440, height: 360), scheme: .dark) { host in
            let scroll = try XCTUnwrap(findScrollView(host))
            let document = try XCTUnwrap(scroll.documentView)
            let visible = scroll.documentVisibleRect
            XCTAssertGreaterThan(document.bounds.width, visible.width + 40)
            XCTAssertLessThanOrEqual(visible.width, 440)
            scroll.contentView.scroll(to: CGPoint(x: document.bounds.maxX - visible.width, y: visible.minY))
            scroll.reflectScrolledClipView(scroll.contentView)
            XCTAssertEqual(scroll.documentVisibleRect.maxX, document.bounds.maxX, accuracy: 1)
        }
    }

    @MainActor
    func testCodeBlockHeaderFillsBottomCornersFlushWithDivider() throws {
        let size = CGSize(width: 480, height: 180)
        let source = "```cpp\n#pragma once\n\nint main() { return 0; }\n```"
        for scheme in [ColorScheme.dark, .light] {
            try withHostedTable(source, size: size, scheme: scheme) { host in
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let scale = CGFloat(bitmap.pixelsWide) / size.width
                func px(_ pt: CGFloat) -> Int {
                    Int((pt * scale).rounded())
                }
                let canvas = try XCTUnwrap(bitmap.colorAt(x: px(1), y: px(1)))
                let headerFill = try XCTUnwrap(bitmap.colorAt(x: px(240), y: px(18)))
                let codeFill = try XCTUnwrap(bitmap.colorAt(x: px(240), y: px(42)))
                XCTAssertNotEqual(canvas, headerFill, "\(scheme): top-left outer corner should stay clipped to canvas")
                XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: px(size.width - 1) - 1, y: px(1))), canvas,
                               "\(scheme): top-right outer corner should stay clipped to canvas")
                XCTAssertNotEqual(headerFill, codeFill, "\(scheme): header and code body should remain distinct")
                // 2pt inset from left/right border, right above the 1pt divider at y = 36pt:
                // the header's bottom corners must be crisp 90-degree corners, not rounded inward.
                for y: CGFloat in [33, 35] {
                    let bottomLeft = try XCTUnwrap(bitmap.colorAt(x: px(2), y: px(y)))
                    let bottomRight = try XCTUnwrap(bitmap.colorAt(x: px(size.width - 2), y: px(y)))
                    XCTAssertEqual(bottomLeft, headerFill, "\(scheme): header bottom-left corner clipped at y=\(y)")
                    XCTAssertEqual(bottomRight, headerFill, "\(scheme): header bottom-right corner clipped at y=\(y)")
                }
                // Immediately below the divider (y = 36..37pt) sits the code surface.
                XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: px(2), y: px(42))), codeFill)
                XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: px(size.width - 2), y: px(42))), codeFill)
            }
        }
    }

    @MainActor
    private func withHostedTable(_ source: String, size: CGSize, scheme: ColorScheme, check: (NSView) throws -> Void) rethrows {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless], backing: .buffered, defer: true,
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        defer { window.close() }
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: MarkdownText(source: source)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Theme.bg0)
            .environment(\.colorScheme, scheme))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try check(host)
    }

    /// `\|` is a GFM-escaped literal pipe (cell content, not a column
    /// boundary) — the only way to write a pipe inside a code span in
    /// a table. The escape is consumed even inside code spans.
    func testTableEscapedPipe() {
        let blocks = MarkdownText.splitBlocks(
            "| key | value |\n"
                + "| --- | --- |\n"
                + "| pattern | `{x\\|y}:n` |\n"
                + "| a\\|b | c \\\\| d |",
        )
        XCTAssertEqual(blocks, [
            .table(
                header: ["key", "value"],
                // `\\` is an escaped backslash — the pipe after it
                // still separates cells.
                rows: [["pattern", "`{x|y}:n`"], ["a|b", "c \\\\", "d"]],
            ),
        ])
    }

    // MARK: Terminal answer images

    func testAnswerImageKeepsMarkdownBlockOrderAndNaturalCaption() {
        let chart = ContentPart.Artifact(id: "chart_1", size: 42, mediaType: "image/png")
        let source = "## 标题\n\n第一段。\n\n![趋势图 [℃] &amp; **降雨**](loom-image:chart_1)"
            + "\n\n| 时段 | 数值 |\n| --- | --- |\n| 明天 | 12 |\n\n末段。"
        for newline in ["\n", "\r\n", "\r"] {
            let input = source.replacingOccurrences(of: "\n", with: newline)
            XCTAssertEqual(MarkdownText.projectAnswerImages(in: input) { $0 == chart.id ? chart : nil }, [
                .heading(level: 2, text: "标题"), .prose("第一段。"),
                .answerImage(artifact: chart, caption: "趋势图 [℃] & 降雨"),
                .table(header: ["时段", "数值"], rows: [["明天", "12"]]), .prose("末段。"),
            ], newline.debugDescription)
        }
        XCTAssertEqual(String(renderInlineMarkdown("![趋势图](loom-image:chart_1)").characters), "趋势图")
        XCTAssertTrue(renderInlineMarkdown("![趋势图](loom-image:chart_1)").runs.allSatisfy { $0.imageURL == nil })
    }

    func testOnlyStandaloneTopLevelUntitledAnswerImageSyntaxIsResolved() {
        let marker = "![图注](loom-image:chart)"
        let invalid = [
            "前文 \(marker)", "前文\n\(marker)", "\(marker)\n## 后文", "\(marker)\(marker)",
            "> \(marker)", "- \(marker)", "- item\n\n  \(marker)", "    \(marker)",
            "`\(marker)`", "\\\(marker)", "<!--\n\n\(marker)\n\n-->",
            "[\(marker)](https://example.test)", "[图注](loom-image:chart)",
            "![图注](loom-image:chart \"标题\")", "![图注](<loom-image:chart>)", "![](loom-image:chart)",
            "![图注](loom-image:chart/other)", "![图注](loom-image:ch%61rt)", "![图注](https://example.test/chart)",
        ]
        for source in invalid {
            XCTAssertNil(MarkdownText.projectAnswerImages(in: source) { id in
                XCTFail("invalid syntax attempted to resolve \(id): \(source)")
                return nil
            })
        }
    }

    func testCodeExamplesStayLiteralEvenBesideAResolvedAnswerImage() {
        let marker = "![图注](loom-image:chart)"
        let chart = ContentPart.Artifact(id: "chart", size: 42, mediaType: "image/png")
        let examples = [("```markdown", "```", ""), ("~~~markdown", "~~~", "```\n\n"),
                        ("````markdown", "````", "```\n\n")]
        for (opening, closing, prefix) in examples {
            let source = "\(opening)\n\(prefix)\(marker)\n\n\(closing)"
            XCTAssertFalse(MarkdownText.containsAnswerImageReference(source))
            XCTAssertNil(MarkdownText.projectAnswerImages(in: source) { _ in chart })
            XCTAssertEqual(MarkdownText.projectAnswerImages(in: source + "\n\n" + marker) { _ in chart }, [
                .code(language: "markdown", code: prefix + marker + "\n"), .answerImage(artifact: chart, caption: "图注"),
            ])
            assertIncrementalMatchesWhole([opening + "\n", prefix, marker, "\n\n", closing + "\n\n", "正文"])
        }
        XCTAssertNil(MarkdownText.projectAnswerImages(in: "```\n\n\(marker)") { _ in chart })
        XCTAssertTrue(MarkdownText.containsAnswerImageReference(marker))
    }

    // MARK: Block-level line structure (headings, lists, paragraphs)

    func testHeadings() {
        XCTAssertEqual(MarkdownText.splitBlocks("# Title\n\n## Sub\nbody"), [
            .heading(level: 1, text: "Title"),
            .heading(level: 2, text: "Sub"),
            .prose("body"),
        ])
        // No space after #, or 4+ leading spaces: plain prose.
        XCTAssertEqual(MarkdownText.splitBlocks("#hashtag"), [.prose("#hashtag")])
        XCTAssertEqual(MarkdownText.splitBlocks("    # indented"), [.prose("# indented")])
        // Up to 3 leading spaces still count; ####### is not a heading.
        XCTAssertEqual(MarkdownText.splitBlocks("   ## ok"), [.heading(level: 2, text: "ok")])
        XCTAssertEqual(MarkdownText.splitBlocks("####### too deep"), [.prose("####### too deep")])
    }

    func testLists() {
        XCTAssertEqual(MarkdownText.splitBlocks("- a\n- b\n\n1. x\n2) y"), [
            .list([
                MarkdownText.ListItem(ordinal: nil, indent: 0, checkbox: nil, text: "a"),
                MarkdownText.ListItem(ordinal: nil, indent: 0, checkbox: nil, text: "b"),
            ]),
            .list([
                MarkdownText.ListItem(ordinal: 1, indent: 0, checkbox: nil, text: "x"),
                MarkdownText.ListItem(ordinal: 2, indent: 0, checkbox: nil, text: "y"),
            ]),
        ])
        // Task checkboxes and nesting indent.
        XCTAssertEqual(MarkdownText.splitBlocks("- [ ] todo\n  - [x] done"), [
            .list([
                MarkdownText.ListItem(ordinal: nil, indent: 0, checkbox: false, text: "todo"),
                MarkdownText.ListItem(ordinal: nil, indent: 1, checkbox: true, text: "done"),
            ]),
        ])
        // A list ends at a non-list line without needing a blank line.
        XCTAssertEqual(MarkdownText.splitBlocks("- a\ntail"), [
            .list([MarkdownText.ListItem(ordinal: nil, indent: 0, checkbox: nil, text: "a")]),
            .prose("tail"),
        ])
        // "-" alone is prose; an ordered marker needs a trailing space.
        XCTAssertEqual(MarkdownText.splitBlocks("-"), [.prose("-")])
        XCTAssertEqual(MarkdownText.splitBlocks("1.x"), [.prose("1.x")])
    }

    func testHeadingAndListInterleaveWithProse() {
        let blocks = MarkdownText.splitBlocks("intro **bold**\n## h\n- one\n- two `code`\nafter")
        XCTAssertEqual(blocks, [
            .prose("intro **bold**"),
            .heading(level: 2, text: "h"),
            .list([
                MarkdownText.ListItem(ordinal: nil, indent: 0, checkbox: nil, text: "one"),
                MarkdownText.ListItem(ordinal: nil, indent: 0, checkbox: nil, text: "two `code`"),
            ]),
            .prose("after"),
        ])
    }

    func testLiveHeadingAndListStream() {
        assertIncrementalMatchesWhole([
            "# Title", "\n\n- one", "\n- two\n\n", "tail",
        ])
        assertIncrementalMatchesWhole([
            "intro\n", "\n", "1. a\n", "2. b\n", "\n", "## h\n", "body",
        ])
    }

    // MARK: Thematic breaks (---, ***, ___)

    func testThematicBreakBetweenParagraphs() {
        XCTAssertEqual(MarkdownText.splitBlocks("前言。\n\n---\n\n**标题**"), [
            .prose("前言。"),
            .rule,
            .prose("**标题**"),
        ])
        XCTAssertEqual(MarkdownText.splitBlocks("\n---\n"), [.rule])
        // Longer runs, other markers, up to 3 leading spaces.
        XCTAssertEqual(MarkdownText.splitBlocks("-----"), [.rule])
        XCTAssertEqual(MarkdownText.splitBlocks("***"), [.rule])
        XCTAssertEqual(MarkdownText.splitBlocks("  ___"), [.rule])
        // NOT breaks: too short, mixed markers, 4-space indent (code).
        XCTAssertEqual(MarkdownText.splitBlocks("--"), [.prose("--")])
        XCTAssertEqual(MarkdownText.splitBlocks("---x"), [.prose("---x")])
        XCTAssertEqual(MarkdownText.splitBlocks("---*"), [.prose("---*")])
        XCTAssertEqual(MarkdownText.splitBlocks("    ---"), [.prose("---")])
    }

    /// A solid "-" run right after a paragraph line is a setext
    /// heading underline, NOT a rule (the inline parse styles it).
    /// "*"/"_" runs and spaced-out "- - -" interrupt unconditionally.
    func testThematicBreakVsSetextUnderline() {
        XCTAssertEqual(MarkdownText.splitBlocks("标题\n---"), [.prose("标题\n---")])
        XCTAssertEqual(MarkdownText.splitBlocks("标题  \n  ---  "), [.prose("标题  \n  ---")])
        XCTAssertEqual(MarkdownText.splitBlocks("a\n***\nb"), [.prose("a"), .rule, .prose("b")])
        XCTAssertEqual(MarkdownText.splitBlocks("a\n- - -\nb"), [.prose("a"), .rule, .prose("b")])
        // A rule can also end a list (no open paragraph).
        XCTAssertEqual(MarkdownText.splitBlocks("- a\n---"), [
            .list([MarkdownText.ListItem(ordinal: nil, indent: 0, checkbox: nil, text: "a")]),
            .rule,
        ])
    }

    /// A fence swallows rule-like lines; tables own dashed rows.
    func testThematicBreakDoesNotInvadeCodeOrTables() {
        XCTAssertEqual(MarkdownText.splitBlocks("```\n---\n```"), [
            .code(language: nil, code: "---"),
        ])
        XCTAssertEqual(MarkdownText.splitBlocks("| a |\n| --- |\n| 1 |"), [
            .table(header: ["a"], rows: [["1"]]),
        ])
    }

    func testLiveThematicBreakStream() {
        assertIncrementalMatchesWhole([
            "前言\n", "\n", "-", "-", "-\n", "\n", "标题",
        ])
        assertIncrementalMatchesWhole([
            "a\n", "***", "\nb",
        ])
    }

    // MARK: Blockquotes (> …)

    func testBlockquote() {
        XCTAssertEqual(MarkdownText.splitBlocks("intro\n\n> 注意：这是引用\n> 第二行\n\nafter"), [
            .prose("intro"),
            .quote("注意：这是引用\n第二行"),
            .prose("after"),
        ])
    }

    /// A quote ends at the first non-quote line — no blank line
    /// required (a quote cannot swallow the paragraph after it).
    func testBlockquoteInterruptedByProseAndList() {
        XCTAssertEqual(MarkdownText.splitBlocks("> quoted\nplain"), [
            .quote("quoted"),
            .prose("plain"),
        ])
        XCTAssertEqual(MarkdownText.splitBlocks("> q\n- item"), [
            .quote("q"),
            .list([MarkdownText.ListItem(ordinal: nil, indent: 0, checkbox: nil, text: "item")]),
        ])
    }

    /// Up to 3 leading spaces and a missing space after ">" are
    /// valid; a bare ">" is an empty quote line (a paragraph break
    /// inside the quote). 4+ leading spaces is indented code, and
    /// ">>" keeps the inner marker as literal text.
    func testBlockquoteMarkerVariants() {
        XCTAssertEqual(MarkdownText.splitBlocks("   > spaced\n>nospace\n>\n> after gap"), [
            .quote("spaced\nnospace\n\nafter gap"),
        ])
        XCTAssertEqual(MarkdownText.splitBlocks("> a\n>> b"), [.quote("a\n> b")])
        XCTAssertEqual(MarkdownText.splitBlocks("    > not a quote"), [.prose("> not a quote")])
    }

    func testLiveBlockquoteStream() {
        assertIncrementalMatchesWhole([
            "intro\n", "\n> 引用", "\n> 第二行\n", "\n", "after",
        ])
        assertIncrementalMatchesWhole([
            "> q", "uoted\nplain",
        ])
    }

    // MARK: Inline Markdown numeric ranges

    func testNumericRangesDoNotBecomeStrikethrough() {
        let source = "今天 32.5°C，明天 6~8°C，周五 25~27°C；PM2.5 8~92，风速 14~15 km/h。"
        XCTAssertEqual(String(renderInlineMarkdown(source).characters), source)
        XCTAssertEqual(escapeNumericRangeTildes(source),
                       "今天 32.5°C，明天 6\\~8°C，周五 25\\~27°C；PM2.5 8\\~92，风速 14\\~15 km/h。")
    }

    func testNumericTildesRespectCodeEscapesAndIntentionalStrikethrough() {
        let source = "`6~8` 和 ``25~27``，6\\~8、6\\\\~8，~~已过时~~，6～8，6~8"
        XCTAssertEqual(escapeNumericRangeTildes(source),
                       "`6~8` 和 ``25~27``，6\\~8、6\\\\\\~8，~~已过时~~，6～8，6\\~8")
        XCTAssertEqual(String(renderInlineMarkdown("~~已过时~~ 与 6~8").characters), "已过时 与 6~8")
        XCTAssertEqual(escapeNumericRangeTildes("`未闭合 6~8 与 25~27"),
                       "`未闭合 6\\~8 与 25\\~27")
        XCTAssertEqual(escapeNumericRangeTildes("\\`转义 25~27"), "\\`转义 25\\~27")
    }

    // MARK: LiveBlockCache invariants

    /// Feeds the chunks as an append-only stream; after each append
    /// the incremental parse must equal the whole-source parse.
    private func assertIncrementalMatchesWhole(
        _ chunks: [String],
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        let cache = LiveBlockCache()
        var source = ""
        for chunk in chunks {
            source += chunk
            XCTAssertEqual(
                cache.blocks(for: source),
                MarkdownText.splitBlocks(source),
                "incremental parse diverged at source: \(source.debugDescription)",
                file: file,
                line: line,
            )
        }
    }

    func testLiveMultiParagraphStream() {
        assertIncrementalMatchesWhole([
            "First para",
            "graph grows",
            "\n\nSecond ",
            "paragraph\n\nThird",
        ])
    }

    /// A blank line inside an OPEN fence is code, not a paragraph
    /// boundary — the incremental parser must not split there.
    func testLiveCodeFenceWithBlankLineInside() {
        assertIncrementalMatchesWhole([
            "intro\n\n",
            "```swift\nlet a = 1\n",
            "\nlet b = 2\n",
            "```\n\n",
            "after",
        ])
    }

    /// A blank line between a pipe header and a separator prevents a table.
    /// Check both the first blank and another blank arriving in a later frame.
    func testLiveHeaderSeparatedFromSeparatorByBlankLines() {
        assertIncrementalMatchesWhole([
            "| a |\n", "\n", "| --- |",
        ])
        assertIncrementalMatchesWhole([
            "| a |\n", "\n", "\n", "| --- |",
        ])
        // Blank lines are block boundaries now (SwiftUI Text ignores
        // presentationIntent; structure is real view structure).
        XCTAssertEqual(MarkdownText.splitBlocks("| a |\n\n| --- |"), [
            .prose("| a |"),
            .prose("| --- |"),
        ])
        XCTAssertEqual(MarkdownText.splitBlocks("| a |\n\n\n| --- |"), [
            .prose("| a |"),
            .prose("| --- |"),
        ])
        assertIncrementalMatchesWhole([
            "| a |\n", "\n", "| --- |\n", "| 1 |\n", "\n",
            "| b |\n", "| --- |\n", "| 2 |",
        ])
        assertIncrementalMatchesWhole([
            "| a |\n", "\n", "\n", "| --- |\n", "\n",
            "```swift\n", "let x = 1\n", "```\n", "\n", "tail",
        ])
    }

    func testLiveTableThenProse() {
        assertIncrementalMatchesWhole([
            "| a | b |\n| --- | --- |\n",
            "| 1 | 2 |\n\n",
            "tail text",
        ])
    }

    func testLiveUnterminatedFenceGrowsAsCode() {
        assertIncrementalMatchesWhole([
            "text\n\n```py\n",
            "print(1)\n",
            "print(2)",
        ])
    }

    /// No fence-balanced paragraph boundary yet: falls back to the
    /// whole-source parse every frame (previous behavior).
    func testLiveNoBoundaryFallsBackToWholeParse() {
        let cache = LiveBlockCache()
        let source = "a single growing paragraph without breaks"
        XCTAssertEqual(cache.blocks(for: source), MarkdownText.splitBlocks(source))
    }

    /// A source that ends exactly on a boundary must not lose or
    /// duplicate the trailing empty tail.
    func testLiveSourceEndingOnBoundary() {
        assertIncrementalMatchesWhole([
            "only paragraph",
            "\n\n",
        ])
    }

    func testLivePreservesMultipleBlankLinesAndPrefixAcrossFrames() {
        assertIncrementalMatchesWhole([
            "first\n", "\n", "second", "\n\n\n", "third",
            "\n\n```swift\n", "let x = 1\n", "\n", "```\n\n", "last",
        ])
    }

    func testLiveBoundaryAcrossPartialLinesAndReplacement() {
        let cache = LiveBlockCache()
        for source in ["first\n", "first\n ", "first\n \n", "first\n \n```py\n", "first\n \n```py\ncode"] {
            XCTAssertEqual(cache.blocks(for: source), MarkdownText.splitBlocks(source))
        }
        let replacement = "replacement\n\n| a | b |\n| --- | --- |\n| 1 | 2 |"
        XCTAssertEqual(cache.blocks(for: replacement), MarkdownText.splitBlocks(replacement))
    }

    func testLiveUnicodeAndCRLFStream() {
        assertIncrementalMatchesWhole(["你好\r\n", "\r\n", "世界\r\n", "\r\n", "```swift\n", "let 名 = 1\n", "```\n"])
    }

    func testLiveUnicodeScalarAppendsAndCombiningBoundaries() {
        let sources = [
            "e\u{301}\n\n中👩🏽‍💻\n\n🇨🇦\n\n각 tail",
            "first\n\n \u{301}\n\n```swift\nlet café = \"👨‍👩‍👧\"\n\n```\n\nlast",
            "first\n\n\u{301}tail\n\nsecond",
            "a\r\n\r\nb\r\n\r\n```\r\nx\r\n\r\n```\r\n\r\nlast",
        ]
        for source in sources {
            // Scalars, not Characters: expose appends that merge an old
            // end Character, including ZWJ, combining marks and CR + LF.
            assertIncrementalMatchesWhole(source.unicodeScalars.map { String($0) })
        }
    }

    func testLiveReplacementResetsEvenWhenCompletedPrefixIsUnchanged() {
        let cache = LiveBlockCache()
        let sources = [
            "first\n\nsecond\n\nunfinished tail",
            "first\n\nsec", // Shorter, with the same sealed prefix.
            "first\n\nsecond replacement grows beyond the previous source\n\nlast",
            "first\n\nsecond replacement grows beyond the previous source\n\nchanged tail",
            "first\n\n```swift\ncode\n\n", // Replace an unsealed tail with a fence.
            "first\n\nplain\n\nlast", // Remove the open fence.
            "FIRST\n\nplain\n\nlast", // Edit already sealed content.
            "", "x", "x\n\n", "x\n\nagain",
            "é\n\ntail",
            "e\u{301}\n\ntail grows", // Canonically equal, different UTF-8 offsets.
            "é\n\ntail grows further\n\nlast",
        ]
        for source in sources {
            XCTAssertEqual(cache.blocks(for: source), MarkdownText.splitBlocks(source), source.debugDescription)
            XCTAssertEqual(cache.blocks(for: source), MarkdownText.splitBlocks(source), "repeated snapshot")
        }
    }

    func testLiveSealsMultipleRegionsInOneAppend() {
        assertIncrementalMatchesWhole([
            "first\n\n",
            "second\n\nthird\n\n- one\n- two\n\n> quote\n> more\n\n",
            "| a | b |\n| --- | --- |\n| 1 | 2 |\n\n```swift\ncode\n\n```\n\n",
            "last\n\n\n",
        ])
    }

    func testLiveFenceTableAndListBoundaryPrecedence() {
        let sources = [
            // Pipe rows inside a table are NOT parsed as fences.
            "| a | b |\n| --- | --- |\n``` | body |\n\n```swift\ncode\n\n```\n\nafter",
            // Only the first consecutive quote line can start a table.
            "> quote\n> a | b |\n| --- | --- |\n```\n\ncode\n```\n\nafter",
            "> a | b |\n| --- | --- |\n``` | row |\n\nafter",
            "- a | b |\n| --- | --- |\n| 1 | 2 |\n\n- item\n  - nested\n\nafter",
            "first\n\n\u{00A0}```swift\ncode\n\n```\n\nafter",
            "first\n\n```\n\n```\n\n```py\n\nopen tail",
            "first\n\n| header |\n\n| --- |\n\n---\n\nlast",
        ]
        for source in sources {
            assertIncrementalMatchesWhole(source.unicodeScalars.map { String($0) })
        }
    }

    func testLiveSingleLongTailWithAndWithoutSealedPrefix() {
        let chunks = (0 ..< 64).map { "segment \($0) café 👩🏽‍💻 " + String(repeating: "x", count: 96) }
        assertIncrementalMatchesWhole(chunks)
        assertIncrementalMatchesWhole(["sealed\n\n"] + chunks + ["\n\n", "last"])
        assertIncrementalMatchesWhole(["sealed\n\n```swift\n"] + chunks + ["\n\n", "```\n\nlast"])
    }

    /// No production instrumentation: run the previous cache in the test
    /// itself. Prebuilt snapshots keep stream construction out of timing.
    /// Report median cumulative/worst/p95 costs, without noisy speed gates.
    func testBenchLiveNewlySealedPrefixAgainstPreviousCache() {
        let benchmarkStart = ProcessInfo.processInfo.systemUptime
        /// Keep the matrix bounded: 32 frames per growing tail, 64 repeated
        /// frames, one warmup and three measured rounds. No nanosecond gates.
        func snapshots(_ chunks: [String]) -> [String] {
            var source = ""
            return chunks.map {
                source += $0
                return source
            }
        }
        func stream(_ source: String) -> [String] {
            // Scalar chunks are valid UTF-8, but may split grapheme clusters.
            let scalars = Array(source.unicodeScalars)
            let step = max(1, (scalars.count + 31) / 32)
            return snapshots(stride(from: 0, to: scalars.count, by: step).map { start in
                String(String.UnicodeScalarView(scalars[start ..< min(start + step, scalars.count)]))
            })
        }
        func ascii(_ bytes: Int) -> String {
            String(String(repeating: "ordinary text ", count: bytes / 14 + 1).prefix(bytes))
        }
        func unicode(_ bytes: Int) -> String {
            let unit = "中 e\u{301} 👩🏽‍💻 🇨🇦 "
            return String(repeating: unit, count: bytes / unit.utf8.count)
        }
        var cases: [(name: String, snapshots: [String], useOld: Bool)] = []
        for paragraphs in [160, 320] {
            var chunks: [String] = []
            for index in 0 ..< paragraphs {
                chunks += ["Paragraph \(index): " + ascii(112), "\n", "\n"]
            }
            cases.append(("sealed-prefix-\(paragraphs)", snapshots(chunks), true))
        }
        cases += [
            ("single-paragraph-short-4KB", stream(ascii(4096)), true),
            ("single-paragraph-long-24KB", stream(ascii(24576)), true),
            ("open-fence-24KB", stream("```swift\n" + ascii(24576)), true),
            ("repeat-sealed-1KB", Array(repeating: ascii(1022) + "\n\n", count: 64), true),
            ("unicode-single-paragraph-4KB", stream(unicode(4096)), false),
            ("unicode-single-paragraph-24KB", stream(unicode(24576)), false),
            ("unicode-open-fence-24KB", stream("```swift\n" + unicode(24576)), false),
            ("unicode-repeat-sealed-1KB", Array(repeating: unicode(1022) + "\n\n", count: 64), false),
        ]
        let mixedChunks = [
            "## Result\n", "\nIntro with **bold** and `code`", ".\n", "\n",
            "- first", " item\n- [ ] second\n", "  - nested\n", "\n",
            "```swift", "\nlet value = 1\n", "\nlet next = 2\n", "```", "\n", "\n",
            "| key | value |\n", "| --- | --- |\n", "| a | 1 |\n", "| b | 2 |", "\n\n",
            "> quote\n", "> continuation\n", "\n", "Final paragraph", ".\n\n",
        ]
        cases.append(("mixed-chunk-stream", snapshots(Array(repeating: mixedChunks, count: 3).flatMap(\.self)), true))
        let unicodeMixed = mixedChunks.map {
            $0.replacingOccurrences(of: "first", with: "中 e\u{301} 👩🏽‍💻")
                .replacingOccurrences(of: "value", with: "值")
                .replacingOccurrences(of: "paragraph", with: "段落 🇨🇦")
        }
        cases.append(("unicode-mixed-chunk-stream", snapshots(Array(repeating: unicodeMixed, count: 3).flatMap(\.self)), false))

        /// Content-sensitive checksum, not just block counts: all text and
        /// structural fields participate. Hashing and assertions are OUTSIDE
        /// the timed parse. The same process uses the same Hasher seed.
        func checksum(_ blocks: [MarkdownText.Block]) -> Int {
            var hash = Hasher()
            hash.combine(blocks.count)
            for block in blocks {
                switch block {
                case let .prose(text):
                    hash.combine(0); hash.combine(text)
                case let .heading(level, text):
                    hash.combine(1); hash.combine(level); hash.combine(text)
                case let .list(items):
                    hash.combine(2); hash.combine(items.count)
                    for item in items {
                        hash.combine(item.ordinal); hash.combine(item.indent)
                        hash.combine(item.checkbox); hash.combine(item.text)
                    }
                case let .code(language, code):
                    hash.combine(3); hash.combine(language); hash.combine(code)
                case let .table(header, rows):
                    hash.combine(4); hash.combine(header); hash.combine(rows)
                case let .quote(text):
                    hash.combine(5); hash.combine(text)
                case .rule:
                    hash.combine(6)
                case let .answerImage(artifact, caption):
                    hash.combine(7); hash.combine(artifact.id); hash.combine(artifact.size)
                    hash.combine(artifact.mediaType); hash.combine(artifact.modelOnly); hash.combine(artifact.presentOnly)
                    hash.combine(caption)
                }
            }
            return hash.finalize()
        }
        func median(_ values: [Double]) -> Double {
            values.sorted()[values.count / 2]
        }
        for benchmark in cases {
            let expected = benchmark.snapshots.map { checksum(MarkdownText.splitBlocks($0)) }
            func timed(_ parse: (String) -> [MarkdownText.Block]) -> (total: Double, worst: Double, p95: Double) {
                var times: [Double] = []
                times.reserveCapacity(benchmark.snapshots.count)
                for (index, snapshot) in benchmark.snapshots.enumerated() {
                    let start = ProcessInfo.processInfo.systemUptime
                    let blocks = parse(snapshot)
                    times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                    XCTAssertEqual(checksum(blocks), expected[index], "\(benchmark.name), frame \(index)")
                }
                let sorted = times.sorted()
                return (times.reduce(0, +), sorted.last ?? 0, sorted[(sorted.count * 95 + 99) / 100 - 1])
            }
            func reference() -> (total: Double, worst: Double, p95: Double) {
                benchmark.useOld
                    ? timed(PreviousLiveBlockCache().blocks(for:))
                    : timed(MarkdownText.splitBlocks)
            }
            // Warm BOTH paths. Fresh caches reproduce the entire stream.
            _ = reference()
            _ = timed(LiveBlockCache().blocks(for:))
            var old: [(total: Double, worst: Double, p95: Double)] = []
            var new: [(total: Double, worst: Double, p95: Double)] = []
            for round in 0 ..< 3 {
                // Alternate order to reduce systematic thermal/order bias.
                if round.isMultiple(of: 2) {
                    old.append(reference())
                    new.append(timed(LiveBlockCache().blocks(for:)))
                } else {
                    new.append(timed(LiveBlockCache().blocks(for:)))
                    old.append(reference())
                }
            }
            let oldTotal = median(old.map(\.total))
            let newTotal = median(new.map(\.total))
            print(String(
                format: "LiveBlockCache %@: bytes=%d frames=%d reference=%@ rounds=3 median total/worst/p95(ms) old=%.3f/%.3f/%.3f new=%.3f/%.3f/%.3f new/old=%.3fx",
                benchmark.name, benchmark.snapshots.last?.utf8.count ?? 0, benchmark.snapshots.count,
                benchmark.useOld ? "old-cache" : "whole-Unicode",
                oldTotal, median(old.map(\.worst)), median(old.map(\.p95)),
                newTotal, median(new.map(\.worst)), median(new.map(\.p95)),
                newTotal / max(oldTotal, Double.leastNonzeroMagnitude),
            ))
        }
        print(String(format: "LiveBlockCache benchmark matrix wall=%.3fs (target <3s, not a timing assertion)",
                     ProcessInfo.processInfo.systemUptime - benchmarkStart))
    }

    /// Frozen pre-optimization implementation, used only for the ASCII
    /// benchmark; Unicode and replacement correctness use splitBlocks.
    private final class PreviousLiveBlockCache {
        private var parsedPrefix = ""
        private var prefixBlocks: [MarkdownText.Block] = []
        private var scannedSource = ""
        private var scannedFences = 0
        private var stableOffset = 0

        func blocks(for source: String) -> [MarkdownText.Block] {
            guard let split = stableBoundary(of: source) else {
                return MarkdownText.splitBlocks(source)
            }
            let prefix = source[..<split]
            if prefix != parsedPrefix[...] {
                prefixBlocks = MarkdownText.splitBlocks(String(prefix))
                parsedPrefix = String(prefix)
            }
            let tail = String(source[split...])
            return tail.isEmpty ? prefixBlocks : prefixBlocks + MarkdownText.splitBlocks(tail)
        }

        private func stableBoundary(of source: String) -> String.Index? {
            if !source.hasPrefix(scannedSource) {
                scannedSource = ""
                scannedFences = 0
                stableOffset = 0
                parsedPrefix = ""
                prefixBlocks = []
            }
            let suffix = source.dropFirst(scannedSource.count)
            let scannedBytes = scannedSource.utf8.count
            var completeBytes = 0
            for line in suffix.split(separator: "\n", omittingEmptySubsequences: false).dropLast() {
                let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
                if trimmed.hasPrefix("```") {
                    scannedFences += 1
                }
                completeBytes += line.utf8.count + 1
                if line.allSatisfy({ $0 == " " || $0 == "\t" || $0 == "\r" }), scannedFences % 2 == 0 {
                    stableOffset = scannedBytes + completeBytes
                }
            }
            if completeBytes > 0 {
                let end = source.utf8.index(source.startIndex, offsetBy: scannedBytes + completeBytes)
                scannedSource = String(source[..<end])
            }
            guard stableOffset > 0 else { return nil }
            return source.utf8.index(source.startIndex, offsetBy: stableOffset)
        }
    }

    // MARK: Live prose incremental rendering (LiveInlineCache)

    /// The live incremental render must produce the SAME characters
    /// AND the same attributes as the whole-block parse at every
    /// append step of a prose stream — the transcript displays its
    /// output directly, so any divergence would flicker while tokens
    /// stream in. (Paragraph breaks ride presentationIntent
    /// identities; a naive prefix+tail concat merges the boundary
    /// paragraphs into one run and the break is lost.)
    func testLiveProseSplitRenderMatchesWholeAtEveryStep() {
        let chunks = [
            "First paragraph with `code` and **bold**",
            " keeps growing",
            "\n\nSecond para",
            "graph with a [link](https://example.com) and 6~8°C",
            "\n\n\nThird\nspanning lines\n\nFourth tail",
        ]
        let cache = LiveInlineCache()
        var source = ""
        for chunk in chunks {
            source += chunk
            let live = cache.render(source)
            let whole = renderInlineMarkdown(source)
            XCTAssertEqual(
                String(live.characters), String(whole.characters),
                "characters diverged at: \(source.debugDescription)",
            )
            XCTAssertEqual(live, whole, "attributes diverged at: \(source.debugDescription)")
        }
    }

    func testProseParagraphBoundaries() {
        XCTAssertEqual(MarkdownText.splitBlocks("a\n\nb\n\nc"), [.prose("a"), .prose("b"), .prose("c")])
        XCTAssertEqual(MarkdownText.splitBlocks("a\n \t\nb"), [.prose("a"), .prose("b")])
        XCTAssertEqual(MarkdownText.splitBlocks("one\ngrowing paragraph"), [.prose("one\ngrowing paragraph")])
        XCTAssertEqual(MarkdownText.splitBlocks("a\n\n"), [.prose("a")])
        XCTAssertEqual(MarkdownText.splitBlocks(""), [])
    }

    /// Multiple blank lines between paragraphs survive the split render
    /// exactly (splitBlocks preserves them; the render must too).
    func testLiveProseSplitRenderPreservesBlankRuns() {
        let source = "first\n\n\n\nsecond\n\n\nthird"
        let cache = LiveInlineCache()
        XCTAssertEqual(
            String(cache.render(source).characters),
            String(renderInlineMarkdown(source).characters),
        )
        XCTAssertEqual(cache.render(source), renderInlineMarkdown(source))
    }

    func testInlineLinkKeepsDestinationAndVisibleLinkStyle() throws {
        for label in ["file.swift", "`file.swift`"] {
            let source = "Before [\(label)](https://example.com/file.swift) after"
            let rendered = renderInlineMarkdown(source)
            let link = try XCTUnwrap(rendered.runs.first { $0.link != nil })
            XCTAssertEqual(link.link?.absoluteString, "https://example.com/file.swift")
            XCTAssertEqual(String(rendered[link.range].characters), "file.swift")
            XCTAssertNotNil(link[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self])
            XCTAssertNotNil(link[AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self])
            XCTAssertEqual(rendered, LiveInlineCache().render(source))
        }
    }

    @MainActor
    func testCodeHighlightColorsResolveForBothAppearances() throws {
        let spans: [(String, String, Color)] = [
            ("hljs-keyword", "let", Theme.purpleText),
            ("hljs-title function_", "render", Theme.primaryText),
            ("hljs-title class_", "Palette", Theme.warningText),
            ("hljs-string", "\"forest\"", Theme.successText),
            ("hljs-number", "42", Theme.highlightText),
            ("hljs-attr", "theme", Theme.infoText),
            ("hljs-name", "tag", Theme.errorText),
            ("hljs-comment", "// note", Color(nsColor: Theme.AppKit.codeComment)),
        ]
        let html = spans.map { "<span class=\"\($0.0)\">\($0.1)</span>" }.joined(separator: " | ")
        // Reuse the same parsed runs: switching appearance must not require invalidating the highlighter cache.
        let text = AttributedString(HLJSHTMLConverter.convert(html))
        let plain = SyntaxHighlighter.plain("plain")
        let plainInk = try XCTUnwrap(plain.runs.first?.appKit.foregroundColor)
        var samples = try spans.map { _, token, expected in
            let run = try XCTUnwrap(text.runs.first { String(text[$0.range].characters) == token })
            let ink = try XCTUnwrap(run.appKit.foregroundColor)
            return (token, ink, expected)
        }
        samples.append(("plain", plainInk, Theme.fg))

        var environment = EnvironmentValues()
        func luminance(_ rgb: Color.Resolved) -> Double {
            0.2126 * Double(rgb.linearRed) + 0.7152 * Double(rgb.linearGreen) + 0.0722 * Double(rgb.linearBlue)
        }
        for scheme in [ColorScheme.dark, .light] {
            environment.colorScheme = scheme
            let background = luminance(Theme.codeSurface.resolve(in: environment))
            for (token, ink, expected) in samples {
                let color = Color(nsColor: ink).resolve(in: environment)
                XCTAssertEqual(color, expected.resolve(in: environment), "\(scheme): \(token)")
                let foreground = luminance(color)
                let contrast = (max(foreground, background) + 0.05) / (min(foreground, background) + 0.05)
                XCTAssertGreaterThanOrEqual(contrast, 4.5, "\(scheme): \(token)")
            }
        }
    }

    func testInlineCodeInheritsTextColorButKeepsLinkStyle() throws {
        typealias Style = AttributeScopes.SwiftUIAttributes
        let source = "打开 `local.swift` 或 [`remote.swift`](https://example.com/remote.swift)。"
        let rendered = renderInlineMarkdown(source)
        let local = try XCTUnwrap(rendered.runs.first { String(rendered[$0.range].characters) == "local.swift" })
        XCTAssertTrue(local.inlinePresentationIntent?.contains(.code) == true)
        XCTAssertNil(local[Style.ForegroundColorAttribute.self])
        XCTAssertNotNil(local[Style.BackgroundColorAttribute.self])
        XCTAssertNotNil(local[Style.FontAttribute.self])

        // Foundation can expose a linked code label as just a link run.
        let linked = try XCTUnwrap(rendered.runs.first { $0.link != nil })
        XCTAssertEqual(linked.link?.absoluteString, "https://example.com/remote.swift")
        XCTAssertEqual(String(rendered[linked.range].characters), "remote.swift")
        XCTAssertNotNil(linked[Style.ForegroundColorAttribute.self])
        XCTAssertNotNil(linked[Style.UnderlineStyleAttribute.self])
        XCTAssertNil(linked[Style.BackgroundColorAttribute.self])
        XCTAssertEqual(LiveInlineCache().render(source), rendered)
    }

    /// Regression test: MarkdownCache.inline must preserve SwiftUIAttributes
    /// (especially SwiftUI.Font on inline code and bold text) on cache hits.
    func testInlineMarkdownCachePreservesSwiftUIFontAttributes() throws {
        let source = "Check `inline_code` and **strong** text."
        let first = renderInlineMarkdown(source)
        let second = renderInlineMarkdown(source)
        XCTAssertEqual(first, second)
        for label in ["inline_code", "strong"] {
            let run = try XCTUnwrap(second.runs.first { String(second[$0.range].characters) == label })
            XCTAssertNotNil(run[AttributeScopes.SwiftUIAttributes.FontAttribute.self], "cache hit dropped font on \(label)")
        }
    }

    @MainActor
    func testLiveCodeHighlighterHighlightsImmediatelyAndThrottlesMidLineDeltas() throws {
        var now = ContinuousClock.now
        var highlightCalls: [String] = []
        let highlighter = LiveCodeHighlighter(
            now: { now },
            highlight: { code, _ in
                highlightCalls.append(code)
                return AttributedString(NSAttributedString(string: code, attributes: [
                    .foregroundColor: Theme.AppKit.purple,
                ]))
            },
        )
        defer { highlighter.cancel() }

        // First chunk highlights immediately.
        let first = highlighter.render(code: "let a = 1", language: "swift") {}
        XCTAssertEqual(highlightCalls, ["let a = 1"])
        XCTAssertEqual(String(first.characters), "let a = 1")
        XCTAssertEqual(first.runs.first?.appKit.foregroundColor, Theme.AppKit.purple)

        // Identical redraw hits cache with zero extra highlight calls.
        _ = highlighter.render(code: "let a = 1", language: "swift") {}
        XCTAssertEqual(highlightCalls.count, 1)

        // Rapid same-line append within <120ms reuses highlighted prefix + plain suffix.
        now = now.advanced(by: .milliseconds(20))
        let mid = highlighter.render(code: "let a = 123", language: "swift") {}
        XCTAssertEqual(highlightCalls.count, 1)
        XCTAssertEqual(String(mid.characters), "let a = 123")
        let midRuns = Array(mid.runs)
        XCTAssertEqual(midRuns.count, 2)
        XCTAssertEqual(String(mid[midRuns[0].range].characters), "let a = 1")
        XCTAssertEqual(midRuns[0].appKit.foregroundColor, Theme.AppKit.purple)
        XCTAssertEqual(String(mid[midRuns[1].range].characters), "23")
        XCTAssertEqual(midRuns[1].appKit.foregroundColor, Theme.AppKit.fg)

        // Newline arriving after >=50ms re-highlights immediately.
        now = now.advanced(by: .milliseconds(35))
        let nextLine = highlighter.render(code: "let a = 123\nlet b = 2", language: "swift") {}
        XCTAssertEqual(highlightCalls.count, 2)
        XCTAssertEqual(String(nextLine.characters), "let a = 123\nlet b = 2")
        XCTAssertEqual(nextLine.runs.first?.appKit.foregroundColor, Theme.AppKit.purple)

        // Same-line append after >=120ms also re-highlights immediately.
        now = now.advanced(by: .milliseconds(120))
        let settled = highlighter.render(code: "let a = 123\nlet b = 20", language: "swift") {}
        XCTAssertEqual(highlightCalls.count, 3)
        XCTAssertEqual(String(settled.characters), "let a = 123\nlet b = 20")

        // Plain/unknown language or oversized blocks bypass highlighting cleanly.
        let plain = highlighter.render(code: "raw text", language: "plain") {}
        XCTAssertEqual(highlightCalls.count, 3)
        XCTAssertEqual(plain.runs.first?.appKit.foregroundColor, Theme.AppKit.fg)

        let huge = String(repeating: "x", count: SyntaxHighlighter.liveHighlightMaxBytes + 1)
        let degraded = highlighter.render(code: huge, language: "swift") {}
        XCTAssertEqual(highlightCalls.count, 3)
        XCTAssertEqual(degraded.runs.first?.appKit.foregroundColor, Theme.AppKit.fg)
    }
}
