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
import JavaScriptCore
import SwiftUI

/// Code-block syntax highlighting, driven by the SAME engine as the
/// WebUI: the highlight.js bundle (embedded as an app resource,
/// version-matched to webui/package.json) evaluated once inside a
/// JavaScriptCore context. hljs emits a tiny, fixed HTML dialect —
/// only `<span class="hljs-*">` wraps plus five escaped entities — so
/// the HTML → attributed-string conversion is a small stack parser
/// rather than the full (and slow) AppKit HTML importer. The token classes
/// share the desktop palette with SwiftUI and the AppKit editor.
@MainActor
enum SyntaxHighlighter {
    private static let bridge = HighlightBridge()

    /// Upper size bound for live streaming code highlighting so giant
    /// generated files (>24 KB) stay instant while streaming and highlight
    /// once on completion.
    static let liveHighlightMaxBytes = 24_000

    /// `code` as attributed text: hljs-highlighted when the language
    /// is known, plain mono otherwise. Results are memoized — SwiftUI
    /// re-invokes body on every transcript frame while most blocks
    /// stay unchanged.
    static func attributed(_ code: String, language: String?) -> AttributedString {
        bridge.attributed(code, language: language)
    }

    /// Uncached highlighting for a growing streaming code block. Shares the
    /// same JavaScriptCore context without evicting finalized history blocks
    /// from the shared NSCache.
    static func attributedUncached(_ code: String, language: String?) -> AttributedString {
        bridge.attributedUncached(code, language: language)
    }

    /// The unhighlighted rendering (mono + fg). Used when the language is
    /// unknown, when a streaming block exceeds `liveHighlightMaxBytes`, or for
    /// the tiny uncolored suffix appended between throttled live highlights.
    static func plain(_ code: String) -> AttributedString {
        HighlightBridge.plain(code)
    }

    static func normalizedLanguage(_ tag: String?) -> String? {
        HighlightBridge.normalizedLanguage(tag)
    }
}

// MARK: - JavaScriptCore bridge

@MainActor
private final class HighlightBridge {
    /// JavaScriptCore contexts are single-threaded; this bridge only
    /// ever runs on the main actor (SwiftUI view bodies).
    private let context: JSContext?
    private let cache = NSCache<NSString, NSAttributedString>()

    init() {
        cache.countLimit = 200
        cache.totalCostLimit = 16 * 1024 * 1024
        guard let url = Bundle.main.url(forResource: "highlight.min", withExtension: "js"),
              let source = try? String(contentsOf: url, encoding: .utf8),
              let context = JSContext()
        else {
            context = nil
            return
        }
        context.exceptionHandler = { _, _ in } // a bad snippet must never take down rendering
        context.evaluateScript(source)
        self.context = context
    }

    func attributed(_ code: String, language: String?) -> AttributedString {
        guard code.utf8.count <= 64000,
              let context,
              let language = Self.normalizedLanguage(language)
        else {
            return Self.plain(code)
        }
        let key = "\(language)\u{1}\(code)" as NSString
        if let cached = cache.object(forKey: key) {
            return AttributedString(cached)
        }
        guard let html = highlight(code, language: language, in: context) else {
            return Self.plain(code)
        }
        let highlighted = HLJSHTMLConverter.convert(html)
        let cost = code.utf8.count + highlighted.length * 8
        cache.setObject(highlighted, forKey: key, cost: cost)
        return AttributedString(highlighted)
    }

    func attributedUncached(_ code: String, language: String?) -> AttributedString {
        guard code.utf8.count <= SyntaxHighlighter.liveHighlightMaxBytes,
              let context,
              let language = Self.normalizedLanguage(language),
              let html = highlight(code, language: language, in: context)
        else {
            return Self.plain(code)
        }
        return AttributedString(HLJSHTMLConverter.convert(html))
    }

    private func highlight(_ code: String, language: String, in context: JSContext) -> String? {
        guard let hljs = context.objectForKeyedSubscript("hljs"),
              hljs.invokeMethod("getLanguage", withArguments: [language])?.isUndefined == false,
              let result = hljs.invokeMethod(
                  "highlight",
                  withArguments: [code, ["language": language, "ignoreIllegals": true]],
              )
        else { return nil }
        return result.objectForKeyedSubscript("value")?.toString()
    }

    /// Fence tag → hljs language id (the common bundle's ids; aliases
    /// users habitually type). Unknown tags fall back to plain text.
    static func normalizedLanguage(_ tag: String?) -> String? {
        guard let tag,
              let token = tag.split(whereSeparator: { $0.isWhitespace || $0 == ":" }).first
        else { return nil }
        let lower = token.lowercased()
        switch lower {
        case "js", "jsx", "mjs", "cjs": return "javascript"
        case "ts", "tsx": return "typescript"
        case "py", "python3": return "python"
        case "sh", "shell", "zsh", "console": return "bash"
        case "c++", "cc", "cxx", "hpp", "hh": return "cpp"
        case "h": return "c"
        case "objc", "objective-c": return "objectivec"
        case "golang": return "go"
        case "rs": return "rust"
        case "rb": return "ruby"
        case "yml": return "yaml"
        case "md": return "markdown"
        case "kt": return "kotlin"
        case "cs": return "csharp"
        case "toml": return "ini"
        case "plain", "text", "txt", "plaintext": return nil
        default: return lower
        }
    }

    /// The unhighlighted rendering: mono + fg, same as before the
    /// highlighter existed.
    static func plain(_ code: String) -> AttributedString {
        AttributedString(NSAttributedString(string: code, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: Theme.textSm, weight: .regular),
            .foregroundColor: Theme.AppKit.fg,
        ]))
    }
}

// MARK: - hljs HTML → NSAttributedString

/// hljs's output dialect is fixed: text nodes (with five escaped
/// entities) wrapped in `<span class="…">` — no other tags, no
/// attributes besides class. A stack walk suffices.
enum HLJSHTMLConverter {
    private struct Style {
        var color: NSColor?
        var italic = false
        var bold = false
    }

    static func convert(_ html: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        var stack: [Style] = []
        var rest = Substring(html)

        while let open = rest.firstIndex(of: "<") {
            append(rest[..<open], style: stack.last ?? Style(), to: out)
            let afterOpen = rest[rest.index(after: open)...]
            guard let close = afterOpen.firstIndex(of: ">") else {
                append(afterOpen, style: stack.last ?? Style(), to: out)
                return out
            }
            let tag = afterOpen[..<close]
            if tag.hasPrefix("/") {
                if !stack.isEmpty {
                    stack.removeLast()
                }
            } else {
                stack.append(style(forTag: tag, inheriting: stack.last ?? Style()))
            }
            rest = afterOpen[afterOpen.index(after: close)...]
        }
        append(rest, style: stack.last ?? Style(), to: out)
        return out
    }

    private static func style(forTag tag: Substring, inheriting parent: Style) -> Style {
        guard let classStart = tag.range(of: "class=\"")?.upperBound,
              let classEnd = tag[classStart...].firstIndex(of: "\"")
        else { return parent }
        let classes = tag[classStart ..< classEnd].split(separator: " ")
        var style = parent
        var matchedColor: NSColor?
        // hljs v11 emits e.g. class="hljs-title class_": the CSS in
        // code.css styles .hljs-title.class_ more specifically than
        // .hljs-title, so the sub-scope tokens win the first pass.
        for name in classes {
            switch name {
            case "class_": matchedColor = Theme.AppKit.warning
            case "function_": matchedColor = Theme.AppKit.primary
            default: break
            }
        }
        for name in classes where matchedColor == nil {
            switch name {
            case "hljs-comment", "hljs-quote":
                matchedColor = Theme.AppKit.codeComment
                style.italic = true
            case "hljs-keyword", "hljs-selector-tag", "hljs-meta":
                matchedColor = Theme.AppKit.purple
            case "hljs-string", "hljs-regexp":
                matchedColor = Theme.AppKit.success
            case "hljs-number", "hljs-literal":
                matchedColor = Theme.AppKit.highlight
            case "hljs-title", "hljs-section":
                matchedColor = Theme.AppKit.primary
            case "hljs-type":
                matchedColor = Theme.AppKit.warning
            case "hljs-built_in", "hljs-attr", "hljs-attribute",
                 "hljs-variable", "hljs-template-variable":
                matchedColor = Theme.AppKit.info
            case "hljs-name", "hljs-selector-id", "hljs-selector-class":
                matchedColor = Theme.AppKit.error
            case "hljs-symbol", "hljs-bullet", "hljs-link":
                matchedColor = Theme.AppKit.info
            default:
                break
            }
        }
        if let matchedColor {
            style.color = matchedColor
        }
        for name in classes {
            switch name {
            case "hljs-emphasis": style.italic = true
            case "hljs-strong": style.bold = true
            default: break
            }
        }
        return style
    }

    private static func append(_ raw: Substring, style: Style, to out: NSMutableAttributedString) {
        guard !raw.isEmpty else { return }
        let base = NSFont.monospacedSystemFont(
            ofSize: Theme.textSm,
            weight: style.bold ? .bold : .regular,
        )
        let font = style.italic
            ? NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
            : base
        out.append(NSAttributedString(string: decodeEntities(raw), attributes: [
            .font: font,
            .foregroundColor: style.color ?? Theme.AppKit.fg,
        ]))
    }

    /// hljs escapes exactly five entities; decode in ONE pass so a
    /// literal "&lt;" in the source (escaped as "&amp;lt;") survives.
    private static func decodeEntities(_ text: Substring) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var i = text.startIndex
        while i < text.endIndex {
            guard text[i] == "&", let semi = text[i...].firstIndex(of: ";") else {
                out.append(text[i])
                i = text.index(after: i)
                continue
            }
            switch text[text.index(after: i) ..< semi] {
            case "amp": out.append("&")
            case "lt": out.append("<")
            case "gt": out.append(">")
            case "quot": out.append("\"")
            case "#x27", "#39": out.append("'")
            default: out.append(contentsOf: text[i ... semi])
            }
            i = text.index(after: semi)
        }
        return out
    }
}
