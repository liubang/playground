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

enum ComposerCompletionKind: Equatable, Sendable {
    case slash
    case file
}

/// Pure, UTF-16-safe detection & replacement for `@file` and `/command` triggers in the composer.
struct ComposerCompletionTrigger: Equatable, Sendable {
    let kind: ComposerCompletionKind
    let query: String
    let replaceRange: NSRange

    /// Detects an active completion token ending at `caretUTF16`:
    /// - `/` only triggers at the start of the text or start of a line (never mid-path like `a/b`).
    /// - `@` only triggers at the start of the text or after whitespace (never mid-email like `a@b.com`).
    static func detect(in text: String, caretUTF16: Int) -> Self? {
        let ns = text as NSString
        let caret = max(0, min(caretUTF16, ns.length))
        guard caret > 0 else { return nil }

        var start = caret
        while start > 0 {
            let codeUnit = ns.character(at: start - 1)
            if Self.isWhitespaceOrNewline(codeUnit) {
                break
            }
            start -= 1
        }
        guard start < caret else { return nil }

        let first = ns.character(at: start)
        let kind: ComposerCompletionKind
        if first == 0x2F { // '/'
            // Only trigger slash completion at start of buffer or start of line.
            if start > 0, !Self.isNewline(ns.character(at: start - 1)) {
                return nil
            }
            kind = .slash
        } else if first == 0x40 { // '@'
            // Only trigger file mention at start of buffer or after whitespace/newline.
            if start > 0, !Self.isWhitespaceOrNewline(ns.character(at: start - 1)) {
                return nil
            }
            kind = .file
        } else {
            return nil
        }

        let queryRange = NSRange(location: start + 1, length: caret - start - 1)
        let query = ns.substring(with: queryRange)
        return Self(
            kind: kind,
            query: query,
            replaceRange: NSRange(location: start, length: caret - start),
        )
    }

    /// Replaces `replaceRange` with `insertion` plus a trailing space (unless one already follows).
    func apply(insertion: String, to text: String) -> (text: String, caretUTF16: Int) {
        let ns = text as NSString
        let safeStart = max(0, min(replaceRange.location, ns.length))
        let safeEnd = max(safeStart, min(replaceRange.location + replaceRange.length, ns.length))
        let clampedRange = NSRange(location: safeStart, length: safeEnd - safeStart)

        let hasFollowingSpace = safeEnd < ns.length && Self.isWhitespaceOrNewline(ns.character(at: safeEnd))
        let replacement = hasFollowingSpace ? insertion : "\(insertion) "
        let updated = ns.replacingCharacters(in: clampedRange, with: replacement)
        let newCaret = safeStart + (replacement as NSString).length
        return (updated, newCaret)
    }

    private static func isNewline(_ unit: unichar) -> Bool {
        unit == 0x0A || unit == 0x0D
    }

    private static func isWhitespaceOrNewline(_ unit: unichar) -> Bool {
        unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D || unit == 0x3000
    }
}

struct ComposerCompletionItem: Identifiable, Equatable, Sendable {
    let id: String
    let kind: ComposerCompletionKind
    let title: String
    let subtitle: String?
    let icon: String
    let insertion: String

    static let builtInSlashCommands: [Self] = [
        Self(
            id: "cmd:resume-task",
            kind: .slash,
            title: "/resume-task",
            subtitle: "恢复被阻塞的执行计划并继续推进任务",
            icon: "play.circle",
            insertion: "/resume-task",
        ),
    ]

    static func slashItems(skills: [SkillsOverview.SkillInfo], query: String) -> [Self] {
        var all = builtInSlashCommands
        var seen = Set(all.map(\.insertion))
        for skill in skills where skill.disabled != true {
            let name = skill.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let cmd = "/\(name)"
            guard seen.insert(cmd).inserted else { continue }
            all.append(Self(
                id: "skill:\(name)",
                kind: .slash,
                title: cmd,
                subtitle: skill.description?.trimmingCharacters(in: .whitespacesAndNewlines),
                icon: "sparkles",
                insertion: cmd,
            ))
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return all }
        return all.filter { item in
            item.title.lowercased().contains(q)
                || (item.subtitle?.lowercased().contains(q) ?? false)
        }
    }

    static func fileItems(from matches: [WorkspaceFileMatch]) -> [Self] {
        matches.prefix(16).map { match in
            let name = (match.path as NSString).lastPathComponent
            return Self(
                id: "file:\(match.path)",
                kind: .file,
                title: name.isEmpty ? match.path : name,
                subtitle: match.path,
                icon: match.kind == .dir ? "folder" : "doc.text",
                insertion: "@\(match.path)",
            )
        }
    }

    static func fileItems(from entries: [WorkspaceFileEntry], query: String) -> [Self] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = q.isEmpty ? entries : entries.filter {
            $0.name.lowercased().contains(q) || $0.path.lowercased().contains(q)
        }
        return filtered.prefix(16).map { entry in
            Self(
                id: "file:\(entry.path)",
                kind: .file,
                title: entry.name,
                subtitle: entry.path,
                icon: entry.kind == .dir ? "folder" : "doc.text",
                insertion: "@\(entry.path)",
            )
        }
    }
}

/// Floating autocomplete panel rendered right above the composer writing card.
struct ComposerCompletionPanel: View {
    let kind: ComposerCompletionKind
    let items: [ComposerCompletionItem]
    let loading: Bool
    @Binding var highlightedID: String?
    let keyboardScrollToken: Int
    let onSelect: (ComposerCompletionItem) -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: kind == .slash ? "command" : "at")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.primaryText)
                Text(kind == .slash ? "斜杠命令与技能" : "引用工作区文件")
                    .font(Theme.sectionLabelFont)
                    .foregroundStyle(Theme.heading)
                Spacer(minLength: 8)
                if loading {
                    ProgressView().controlSize(.mini)
                }
                Text("↑ ↓ 选择 · ↩ / ⇥ 插入 · ⎋ 关闭")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)

            Hairline(axis: .horizontal)

            if items.isEmpty {
                Text(loading ? "正在搜索…" : (kind == .slash ? "没有匹配的命令或技能" : "没有匹配的工作区文件"))
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(items) { item in
                                row(item, highlighted: item.id == (highlightedID ?? items.first?.id))
                                    .id(item.id)
                            }
                        }
                        .padding(5)
                    }
                    .frame(height: min(220, CGFloat(items.count) * 40 + 10))
                    .onChange(of: keyboardScrollToken) { _, _ in
                        if let id = highlightedID {
                            proxy.scrollTo(id)
                        }
                    }
                }
            }
        }
        .outlinedSurface(Theme.bg1, radius: Theme.radiusLg, border: Theme.borderStrong)
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.34 : 0.12), radius: 14, y: 4)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    private func row(_ item: ComposerCompletionItem, highlighted: Bool) -> some View {
        Button { onSelect(item) } label: {
            HStack(spacing: 9) {
                Image(systemName: item.icon)
                    .font(.system(size: 12))
                    .foregroundStyle(highlighted ? Theme.primaryText : Theme.muted)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title)
                        .font(item.kind == .slash ? Theme.monoSm : .system(size: Theme.textSm, weight: .medium))
                        .foregroundStyle(highlighted ? Theme.heading : Theme.fg)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let subtitle = item.subtitle, !subtitle.isEmpty, subtitle != item.title {
                        Text(subtitle)
                            .font(.system(size: Theme.textXs))
                            .foregroundStyle(Theme.muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 9)
            .frame(height: 36)
            .background(highlighted ? Theme.controlHighlight : .clear, in: .rect(cornerRadius: Theme.radiusMd))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                highlightedID = item.id
            }
        }
    }
}
