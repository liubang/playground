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

import SwiftUI

/// One matching transcript row for in-conversation ⌘F search.
struct TranscriptSearchMatch: Identifiable, Equatable, Sendable {
    let rowId: String
    let runIdToExpand: String?
    let snippet: String

    var id: String {
        rowId
    }
}

/// Pure text matcher across projected and unprojected transcript rows so ⌘F
/// can locate matches inside messages, tools, reasoning, and collapsed processes.
enum TranscriptSearchMatcher {
    static func matches(for rawQuery: String, in rows: [TranscriptModel.Row]) -> [TranscriptSearchMatch] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }
        var results: [TranscriptSearchMatch] = []
        for row in rows {
            if let snippet = matchSnippet(for: query, in: row) {
                let runId: String? = if case let .message(model) = row {
                    model.message.metadata?["run_id"]
                } else {
                    nil
                }
                results.append(TranscriptSearchMatch(rowId: row.id, runIdToExpand: runId, snippet: snippet))
            }
        }
        return results
    }

    private static func matchSnippet(for query: String, in row: TranscriptModel.Row) -> String? {
        switch row {
        case let .message(model):
            if let hit = firstMatch(query, in: model.message.copyText) {
                return hit
            }
            for item in model.items {
                switch item {
                case let .markdown(text):
                    if let hit = firstMatch(query, in: text) {
                        return hit
                    }
                case let .answerMarkdown(blocks):
                    for block in blocks {
                        let text: String = switch block {
                        case let .prose(s), let .heading(_, s), let .quote(s): s
                        case let .code(_, c): c
                        case let .list(items): items.map(\.text).joined(separator: " ")
                        case let .table(h, r): (h + r.flatMap(\.self)).joined(separator: " ")
                        case let .answerImage(_, caption): caption
                        case .rule: ""
                        }
                        if let hit = firstMatch(query, in: text) {
                            return hit
                        }
                    }
                case let .reasoning(r):
                    if let hit = firstMatch(query, in: r.text ?? "") {
                        return hit
                    }
                case let .tool(tool):
                    if let hit = matchTool(query, tool) {
                        return hit
                    }
                case let .toolGroup(group):
                    for tool in group.tools {
                        if let hit = matchTool(query, tool) {
                            return hit
                        }
                    }
                default:
                    break
                }
            }
            return nil
        case let .turnSummary(summary):
            let paths = (summary.changes ?? []).map(\.path).joined(separator: " ")
            return firstMatch(query, in: paths)
        case .process, .delivery:
            return nil
        }
    }

    private static func matchTool(_ query: String, _ tool: ToolRenderModel) -> String? {
        for candidate in [tool.name, tool.target ?? "", tool.output ?? "", tool.errorMessage ?? "", tool.diff ?? ""] {
            if let hit = firstMatch(query, in: candidate) {
                return hit
            }
        }
        return nil
    }

    private static func firstMatch(_ query: String, in text: String) -> String? {
        guard !text.isEmpty, text.lowercased().contains(query) else { return nil }
        return String(text.prefix(120))
    }
}

/// Floating in-conversation find bar (⌘F).
struct TranscriptSearchBar: View {
    @Binding var query: String
    let focusToken: Int
    let matchCount: Int
    let currentIndex: Int
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onClose: () -> Void

    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 6) {
            MiniSearchField(
                placeholder: "在当前会话中查找…",
                text: $query,
                width: 240,
                externalFocus: $focused,
            )
            .onSubmit(onNext)
            .onExitCommand(perform: onClose)

            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(matchCount > 0 ? "\(currentIndex + 1) / \(matchCount)" : "无匹配")
                    .font(Theme.monoXs)
                    .monospacedDigit()
                    .foregroundStyle(matchCount > 0 ? Theme.primaryText : Theme.muted)
                    .frame(minWidth: 46, alignment: .center)
            }

            GhostButton(.compact, action: onPrevious) {
                Image(systemName: "chevron.up")
            }
            .disabled(matchCount == 0)
            .help("上一处匹配")
            .accessibilityLabel("上一处匹配")

            GhostButton(.compact, action: onNext) {
                Image(systemName: "chevron.down")
            }
            .disabled(matchCount == 0)
            .help("下一处匹配（↩）")
            .accessibilityLabel("下一处匹配")

            GhostButton(.compact, action: onClose) {
                Image(systemName: "xmark")
            }
            .help("关闭查找（Esc）")
            .accessibilityLabel("关闭查找")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .outlinedSurface(Theme.bg1, radius: Theme.radiusLg, border: Theme.borderStrong)
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.3 : 0.12), radius: 10, y: 3)
        .onAppear { focused = true }
        .onChange(of: focusToken) { _, _ in focused = true }
        .transition(.opacity.combined(with: .move(edge: .top)))
    }
}
