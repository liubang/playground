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

// The workspace explorer (right panel): git working-tree changes with
// inline diffs, and a lazy file tree with search + preview. Read-only
// by design — the review surface for what the agent (or the user)
// changed, never a file manager.
//
// The inspector's local tabs sit below the window toolbar. Its body switches
// between the tabbed list and a pushed drill-down detail (diff /
// preview) — a narrow panel reads better with one level of navigation
// than with accordion-stacked inline expansions.

// MARK: - Inspector toolbar

/// Changes/Files tabs and change count scoped to the inspector.
private struct ExplorerTabStrip: View {
    @Bindable var store: WorkspaceExplorerStore

    var body: some View {
        HStack(spacing: 4) {
            ForEach(WorkspaceExplorerStore.Tab.allCases) { tab in
                let title = tab == .changes ? "变更" : "文件"
                NavigationTab(selected: store.tab == tab, action: {
                    store.back()
                    store.tab = tab
                }) {
                    HStack(spacing: 5) {
                        Text(title)
                        if tab == .changes, store.changeCount > 0 {
                            Text(store.changeCount, format: .number)
                                .font(.system(size: Theme.textXs, weight: .medium).monospacedDigit())
                                .foregroundStyle(Theme.muted)
                        }
                    }
                }
                .accessibilityLabel(title)
                .accessibilityValue(tab == .changes ? "\(store.changeCount) 个文件" : "")
            }
        }
        .padding(.horizontal, Theme.chromeInset)
        .frame(maxWidth: .infinity, minHeight: Theme.paneToolbarHeight, alignment: .leading)
        .overlay(alignment: .bottom) { Hairline(axis: .horizontal).allowsHitTesting(false) }
    }
}

// MARK: - Panel body

struct WorkspaceExplorerView: View {
    let store: WorkspaceExplorerStore

    var body: some View {
        VStack(spacing: 0) {
            ExplorerTabStrip(store: store)
            Group {
                switch store.route {
                case .list:
                    listContent
                case let .diff(path):
                    ExplorerDiffDetail(store: store, path: path)
                case let .preview(path):
                    ExplorerPreviewDetail(store: store, path: path)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.panelSurface)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("工作区面板")
    }

    @ViewBuilder
    private var listContent: some View {
        switch store.tab {
        case .changes:
            ChangesListView(store: store)
        case .files:
            FilesListView(store: store)
        }
    }
}

// MARK: - Changes tab

private struct ChangesListView: View {
    let store: WorkspaceExplorerStore

    var body: some View {
        Group {
            if store.workspaceId == nil {
                ExplorerPlaceholder(
                    systemImage: "folder", title: "未选择工作区",
                    detail: "选择会话以查看其工作区的变更。",
                )
            } else if let git = store.git, !git.isGit {
                ExplorerPlaceholder(
                    systemImage: "arrow.triangle.branch", title: "不是 Git 仓库",
                    detail: "只有 Git 工作区会显示文件变更。",
                )
            } else if let git = store.git {
                if git.files?.isEmpty ?? true {
                    ExplorerPlaceholder(
                        systemImage: "checkmark.circle", title: "暂无未提交的变更",
                        detail: git.branch.map { "当前分支：\($0)" },
                        retryAction: { Task { await store.refreshGit() } },
                    )
                } else {
                    changesList(git)
                }
            } else if let error = store.gitError {
                ExplorerPlaceholder(
                    systemImage: "exclamationmark.triangle", title: "无法加载变更",
                    detail: error,
                    retryAction: { Task { await store.refreshGit() } },
                )
            } else {
                ExplorerLoading(title: "正在加载变更…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func changesList(_ git: WorkspaceGitStatus) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Label(git.branch ?? "HEAD", systemImage: "arrow.triangle.branch")
                    .foregroundStyle(Theme.fg)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(git.branch ?? "HEAD")
                    .accessibilityLabel("当前分支：\(git.branch ?? "HEAD")")
                Spacer(minLength: 6)
                DiffChangeCounts(added: git.adds ?? 0, removed: git.dels ?? 0, showsZero: true)
                GhostButton(.compact) {
                    Task { await store.refreshGit() }
                } label: {
                    if store.gitLoading {
                        ProgressView().controlSize(.mini).frame(width: 12, height: 12)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(store.gitLoading)
                .help("刷新变更")
                .accessibilityLabel("刷新变更")
            }
            .font(Theme.monoXs)
            .padding(.leading, Theme.chromeInset)
            .padding(.trailing, 6)
            .frame(minHeight: 32)
            if let error = store.gitError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(Theme.warningText)
                    Text(error)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
                .padding(.horizontal, Theme.chromeInset)
                .padding(.vertical, 5)
                .background(Theme.warning.opacity(0.08))
            }
            Hairline(axis: .horizontal)
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(git.files ?? []) { file in
                        ChangeRow(file: file) { store.openDiff(file.path) }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }
        }
    }
}

/// One changed file: status-letter badge, name over directory, merged
/// +/− counts. Tapping pushes the diff detail.
private struct ChangeRow: View {
    let file: WorkspaceGitFile
    let action: () -> Void
    var body: some View {
        RowButton(action: action) {
            HStack(spacing: 8) {
                Text(file.status)
                    .font(Theme.monoXs)
                    .foregroundStyle(statusColor)
                    .frame(minWidth: 18, minHeight: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(fileName)
                        .font(.system(size: Theme.textSm, weight: .medium))
                        .foregroundStyle(Theme.fg)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !dirName.isEmpty {
                        Text(dirName)
                            .font(.system(size: Theme.textXs))
                            .foregroundStyle(Theme.muted)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                Spacer(minLength: 6)
                if !(file.noStat ?? false) {
                    DiffChangeCounts(added: file.adds ?? 0, removed: file.dels ?? 0, showsZero: true)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        }
        .help(file.path)
        .accessibilityLabel(file.path)
        .accessibilityValue(accessibilityStatus)
    }

    private var fileName: String {
        (file.path as NSString).lastPathComponent
    }

    private var dirName: String {
        (file.path as NSString).deletingLastPathComponent
    }

    private var statusColor: Color {
        explorerGitColor(file.status)
    }

    private var accessibilityStatus: String {
        let status = "Git 状态：\(file.status)"
        guard file.noStat != true else { return status }
        return "\(status)，新增 \(file.adds ?? 0) 行，删除 \(file.dels ?? 0) 行"
    }
}

// MARK: - Files tab

private struct FilesListView: View {
    @Bindable var store: WorkspaceExplorerStore

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                MiniSearchField(placeholder: "搜索文件", text: $store.searchQuery, width: nil)
                    .disabled(store.workspaceId == nil)
                GhostButton(.compact) {
                    store.refreshFiles()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(store.workspaceId == nil)
                .help("刷新文件列表")
                .accessibilityLabel("刷新文件列表")
            }
            .padding(.leading, Theme.chromeInset)
            .padding(.trailing, 6)
            .padding(.vertical, 8)
            Hairline(axis: .horizontal)
            if store.workspaceId != nil, searching {
                searchResultsList
            } else {
                treeList
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var searching: Bool {
        !store.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty
    }

    // MARK: Tree

    @ViewBuilder
    private var treeList: some View {
        if store.workspaceId == nil {
            ExplorerPlaceholder(
                systemImage: "folder", title: "未选择工作区",
                detail: "选择会话以浏览其工作区的文件。",
            )
        } else if let root = store.entries(for: "") {
            if root.entries.isEmpty {
                ExplorerPlaceholder(systemImage: "folder", title: "工作区为空")
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(store.visibleNodes) { node in
                                TreeRow(store: store, node: node)
                                    .id(node.id)
                            }
                            if root.truncated {
                                Text("目录项过多，仅显示部分文件")
                                    .font(.system(size: Theme.textXs))
                                    .foregroundStyle(Theme.muted)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 8)
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                    }
                    .onChange(of: store.revealToken) { _, _ in
                        scrollToRevealedIfVisible(proxy)
                    }
                    .onChange(of: store.visibleNodes) { _, _ in
                        scrollToRevealedIfVisible(proxy)
                    }
                    .onAppear {
                        scrollToRevealedIfVisible(proxy)
                    }
                }
            }
        } else if let error = store.rootError {
            ExplorerPlaceholder(
                systemImage: "exclamationmark.triangle",
                title: "无法加载文件列表",
                detail: error,
                retryAction: { store.loadDir("") },
            )
        } else {
            ExplorerLoading(title: "正在加载文件…")
        }
    }

    private func scrollToRevealedIfVisible(_ proxy: ScrollViewProxy) {
        guard let path = store.revealedPath,
              store.visibleNodes.contains(where: { $0.id == path })
        else { return }
        proxy.scrollTo(path, anchor: .center)
        store.clearRevealedPath()
    }

    // MARK: Search results

    @ViewBuilder
    private var searchResultsList: some View {
        if store.searching, store.searchResults.isEmpty {
            ExplorerLoading(title: "正在搜索文件…")
        } else if let error = store.searchError, store.searchResults.isEmpty {
            ExplorerPlaceholder(
                systemImage: "exclamationmark.triangle", title: "搜索失败",
                detail: error,
            )
        } else if store.searchResults.isEmpty {
            ExplorerPlaceholder(
                systemImage: "magnifyingglass", title: "没有匹配的文件",
                detail: store.searchQuery,
            )
        } else {
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(store.searchResults) { match in
                        SearchResultRow(store: store, match: match)
                    }
                    if store.searchTruncated {
                        Text("仅显示前 50 项匹配结果")
                            .font(.system(size: Theme.textXs))
                            .foregroundStyle(Theme.muted)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 8)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
        }
    }
}

/// One tree row: disclosure chevron + type icon + git-coloured name.
/// Directories toggle (lazy-loading on first expand); files push the
/// preview detail.
private struct TreeRow: View {
    let store: WorkspaceExplorerStore
    let node: WorkspaceExplorerStore.TreeNode

    private var isDirectory: Bool {
        node.entry.kind == .dir
    }

    private var isExpanded: Bool {
        store.expanded.contains(node.entry.path)
    }

    private var isLoading: Bool {
        isDirectory && store.isLoading(node.entry.path)
    }

    var body: some View {
        RowButton(action: {
            if isDirectory {
                store.toggleDir(node.entry.path)
            } else {
                store.openPreview(node.entry.path)
            }
        }) {
            HStack(spacing: 5) {
                if isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(Theme.muted)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 10)
                        .accessibilityHidden(true)
                } else {
                    Color.clear.frame(width: 10, height: 1)
                }
                ExplorerFileGlyph(name: node.entry.name, kind: node.entry.kind)
                Text(node.entry.name)
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(nameColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 10, height: 10)
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, 4 + CGFloat(min(node.depth, 10)) * 13)
            .padding(.trailing, 6)
            .frame(minHeight: 26)
        }
        .help(node.entry.path)
        .accessibilityLabel(node.entry.name)
        .accessibilityValue(accessibilityStatus)
        .accessibilityHint(isDirectory ? (isExpanded ? "收起目录" : "展开目录") : "预览文件")
    }

    private var accessibilityStatus: String {
        if isLoading {
            return "正在加载目录"
        }
        if isDirectory {
            return isExpanded ? LoomCopy.expanded : LoomCopy.collapsed
        }
        return store.statusByPath[node.entry.path].map { "Git 状态：\($0)" } ?? ""
    }

    /// Git working-tree colouring (VS Code idiom): modified warns,
    /// added/untracked succeeds, deleted errors — quiet otherwise.
    private var nameColor: Color {
        guard let letter = store.statusByPath[node.entry.path] else {
            return Theme.fg
        }
        return explorerGitColor(letter)
    }
}

/// One fuzzy-search hit. Files open the preview; directories reveal
/// themselves in the tree (ancestors expanded) and leave search.
private struct SearchResultRow: View {
    @Bindable var store: WorkspaceExplorerStore
    let match: WorkspaceFileMatch
    var body: some View {
        RowButton(action: {
            if match.kind == .dir {
                store.revealInTree(match)
            } else {
                store.openPreview(match.path)
            }
        }) {
            HStack(spacing: 6) {
                ExplorerFileGlyph(name: match.name, kind: match.kind)
                VStack(alignment: .leading, spacing: 1) {
                    Text(match.name)
                        .font(.system(size: Theme.textSm, weight: .medium))
                        .foregroundStyle(Theme.fg)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(match.path)
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        }
        .help(match.path)
        .accessibilityLabel(match.path)
        .accessibilityHint(match.kind == .dir ? "在文件树中显示目录" : "预览文件")
    }
}

// MARK: - Diff detail (drill-down)

private struct ExplorerDiffDetail: View {
    let store: WorkspaceExplorerStore
    let path: String

    var body: some View {
        VStack(spacing: 0) {
            ExplorerDetailHeader(
                title: (path as NSString).lastPathComponent,
                subtitle: path,
                onBack: { store.back() },
            ) {
                if let diff = store.diff {
                    if diff.untracked == true {
                        StatusPill(title: "未跟踪", foreground: Theme.successText)
                    }
                    if diff.truncated == true {
                        StatusPill(title: "已截断", foreground: Theme.warningText)
                    }
                }
            }
            Hairline(axis: .horizontal)
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        if store.diffLoading {
            ExplorerLoading(title: "正在读取文件差异…")
        } else if let error = store.diffError {
            ExplorerPlaceholder(
                systemImage: "exclamationmark.triangle", title: "无法加载文件差异",
                detail: error,
                retryAction: { store.openDiff(path) },
            )
        } else if let diff = store.diff {
            if diff.isDir == true {
                ExplorerPlaceholder(
                    systemImage: "folder", title: "未跟踪的目录",
                    detail: "在「文件」中展开此目录可查看内容。",
                )
            } else if (diff.diff ?? "").isEmpty {
                ExplorerPlaceholder(systemImage: "doc.text", title: "没有可显示的文本差异")
            } else {
                diffBody(DiffParseCache.parse(diff.diff ?? ""))
            }
        }
    }

    private func diffBody(_ parsed: ParsedDiff) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("\(parsed.lines.count) 行")
                    .foregroundStyle(Theme.muted)
                Spacer(minLength: 6)
                DiffChangeCounts(added: parsed.adds, removed: parsed.dels)
                GhostButton(.compact) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(store.diff?.diff ?? "", forType: .string)
                    ToastCenter.shared.post("已复制差异内容", info: true)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .help("复制差异内容")
                .accessibilityLabel("复制差异内容")
            }
            .font(Theme.monoXs)
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .frame(height: 26)
            Hairline(axis: .horizontal)
            DiffLines(lines: parsed.lines[...], scrollsVertically: true)
        }
    }
}

// MARK: - File preview detail (drill-down)

private struct ExplorerPreviewDetail: View {
    let store: WorkspaceExplorerStore
    let path: String
    /// Markdown previews render by default (reading docs is the
    /// common intent); the header toggle falls back to highlighted
    /// source. App-level preference, remembered across files.
    @AppStorage("loom.explorer.renderMarkdown") private var renderMarkdown = true

    private var isMarkdown: Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ext == "md" || ext == "markdown"
    }

    var body: some View {
        VStack(spacing: 0) {
            ExplorerDetailHeader(
                title: (path as NSString).lastPathComponent,
                subtitle: path,
                onBack: { store.back() },
            ) {
                if isMarkdown, let preview = store.preview, preview.binary != true {
                    PreviewModeToggle(rendered: $renderMarkdown)
                }
                if let size = store.previewImageSize {
                    Text("\(Int(size.width)) × \(Int(size.height))")
                        .font(Theme.monoXs)
                        .foregroundStyle(Theme.muted)
                        .fixedSize()
                }
                if let preview = store.preview {
                    Text(explorerFormatBytes(preview.size))
                        .font(Theme.monoXs)
                        .foregroundStyle(Theme.muted)
                        .fixedSize()
                }
                GhostButton(.compact) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(path, forType: .string)
                    ToastCenter.shared.post("已复制路径", info: true)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .help("复制相对于工作区的路径")
                .accessibilityLabel("复制路径")
            }
            Hairline(axis: .horizontal)
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        if store.previewLoading {
            ExplorerLoading(title: "正在读取文件…")
        } else if let error = store.previewError {
            ExplorerPlaceholder(
                systemImage: "exclamationmark.triangle", title: "无法读取文件",
                detail: error,
                retryAction: { store.openPreview(path) },
            )
        } else if let preview = store.preview {
            if preview.binary == true {
                if explorerIsImagePath(preview.path) {
                    imageBody(preview)
                } else {
                    ExplorerPlaceholder(
                        systemImage: "doc.questionmark", title: "二进制文件",
                        detail: explorerFormatBytes(preview.size),
                    )
                }
            } else {
                textBody(preview)
            }
        }
    }

    /// Raster image preview: raw bytes via the store (cached), fit to
    /// the panel, click to zoom in the window-level lightbox (the
    /// transcript's InlineImage idiom).
    @ViewBuilder
    private func imageBody(_ preview: WorkspaceFileContent) -> some View {
        if let image = store.previewImage {
            Button {
                NotificationCenter.default.post(name: .loomZoomImage, object: image)
            } label: {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(12)
            }
            .buttonStyle(.plain)
            .help("点击放大")
            .accessibilityLabel("\(preview.path)，点击放大")
        } else if store.previewImageFailed {
            ExplorerPlaceholder(
                systemImage: "photo", title: "无法加载图片",
                detail: explorerFormatBytes(preview.size),
            )
        } else {
            ExplorerLoading(title: "正在加载图片…")
                .task(id: preview.path) { store.loadPreviewImage(preview.path) }
        }
    }

    private func textBody(_ preview: WorkspaceFileContent) -> some View {
        VStack(spacing: 0) {
            if preview.truncated == true {
                Text("仅预览前 256 KB，文件共 \(explorerFormatBytes(preview.size))")
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.warningText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Theme.warning.opacity(0.08))
                Hairline(axis: .horizontal)
            }
            if isMarkdown, renderMarkdown {
                ScrollView(.vertical) {
                    MarkdownText(source: preview.content ?? "")
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }
            } else {
                ScrollView([.horizontal, .vertical]) {
                    Text(PreviewHighlight.attributed(
                        preview.content ?? "", path: preview.path,
                    ))
                    .textSelection(.enabled)
                    .lineSpacing(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                .background(Theme.codeSurface)
            }
        }
    }
}

/// Rendered/source mode switch for previews with two representations
/// (markdown today; the same control shape fits an image preview
/// later). Two compact segments with independent keyboard focus.
private struct PreviewModeToggle: View {
    @Binding var rendered: Bool
    @FocusState private var focusedSegment: Bool?

    var body: some View {
        HStack(spacing: 0) {
            segment(isRendered: true, systemImage: "eye", help: "渲染预览")
            segment(
                isRendered: false,
                systemImage: "chevron.left.forwardslash.chevron.right", help: "查看源文本",
            )
        }
        .background(Theme.cardSurface, in: .rect(cornerRadius: Theme.radiusSm))
    }

    private func segment(isRendered value: Bool, systemImage: String, help: String) -> some View {
        let selected = rendered == value
        let shape = RoundedRectangle(cornerRadius: Theme.radiusSm)
        return Button {
            rendered = value
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: ControlDensity.compact.glyphSize))
                .foregroundStyle(selected ? Theme.primaryText : Theme.muted)
                .frame(width: ControlDensity.inline.minWidth, height: ControlDensity.compact.minHeight)
                .background(selected ? Theme.selection : .clear, in: shape)
                .controlOutline(in: shape, focused: focusedSegment == value)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focusedSegment, equals: value)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Shared detail chrome

/// Drill-down header: back chevron, name over the workspace-relative
/// path, trailing accessories (pills, size, actions).
private struct ExplorerDetailHeader<Trailing: View>: View {
    let title: String
    let subtitle: String
    let onBack: () -> Void
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: 4) {
            GhostButton(.compact, action: onBack) {
                Image(systemName: "chevron.left")
            }
            .help("返回")
            .accessibilityLabel("返回")
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.system(size: Theme.textSm, weight: .medium))
                    .foregroundStyle(Theme.fg)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(Theme.monoXs)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(subtitle)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(subtitle)
            .accessibilityAddTraits(.isHeader)
            trailing
        }
        .padding(.leading, 6)
        .padding(.trailing, Theme.chromeInset)
        .padding(.vertical, 8)
        .background(Theme.cardSurface)
    }
}

private struct ExplorerLoading: View {
    let title: String

    var body: some View {
        InlineProgressLabel(title: title)
            .padding(Theme.moduleInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Empty and error states share the panel's typography and readable detail ink.
private struct ExplorerPlaceholder: View {
    let systemImage: String
    let title: String
    var detail: String?
    var retryAction: (() -> Void)?

    init(
        systemImage: String,
        title: String,
        detail: String? = nil,
        retryAction: (() -> Void)? = nil,
    ) {
        self.systemImage = systemImage
        self.title = title
        self.detail = detail
        self.retryAction = retryAction
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(title)
                    .font(Theme.sectionTitleFont)
                    .foregroundStyle(Theme.heading)
            } icon: {
                Image(systemName: systemImage)
                    .foregroundStyle(Theme.muted)
                    .accessibilityHidden(true)
            }
            .accessibilityAddTraits(.isHeader)
            if let detail {
                let detailText = Text(detail)
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.muted)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ViewThatFits(in: .vertical) {
                    detailText.fixedSize(horizontal: false, vertical: true)
                    ScrollView { detailText }
                }
                .frame(maxHeight: 100)
            }
            if let retryAction {
                CompactActionButton(title: "重试", systemImage: "arrow.clockwise", action: retryAction)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.moduleInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Helpers

/// Git status letters and file names need the foreground variants in both appearances.
private func explorerGitColor(_ letter: String) -> Color {
    switch letter {
    case "M": Theme.warningText
    case "A", "U": Theme.successText
    case "D": Theme.errorText
    case "R", "T": Theme.purpleText
    default: Theme.muted
    }
}

private struct ExplorerFileGlyph: View {
    let name: String
    let kind: WorkspaceFileEntry.Kind

    var body: some View {
        Image(systemName: explorerFileIcon(name: name, kind: kind))
            .font(.system(size: ControlDensity.compact.glyphSize))
            .foregroundStyle(kind == .dir ? Theme.hint : Theme.muted)
            .frame(width: 15)
            .accessibilityHidden(true)
    }
}

/// SF Symbol per file kind/extension — quiet monochrome glyphs, so the
/// tree stays typographic rather than turning into Finder.
private func explorerFileIcon(name: String, kind: WorkspaceFileEntry.Kind) -> String {
    if kind == .dir {
        return "folder"
    }
    return switch (name as NSString).pathExtension.lowercased() {
    case "swift": "swift"
    case "png", "jpg", "jpeg", "gif", "webp", "svg", "icns", "heic": "photo"
    case "md", "markdown", "adoc": "doc.richtext"
    case "json", "yaml", "yml", "toml", "xml", "proto": "curlybraces"
    case "zip", "gz", "tgz", "tar", "xz", "bz2", "jar": "doc.zipper"
    case "lock", "sum", "mod": "lock.doc"
    default: "doc.text"
    }
}

private let explorerByteFormatter: ByteCountFormatter = {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    return formatter
}()

private func explorerFormatBytes(_ size: Int64) -> String {
    explorerByteFormatter.string(fromByteCount: size)
}

/// Raster image extensions the preview renders as images. SVG is
/// deliberately absent: the server classifies it as text (looksBinary
/// whitelists image/svg), so SVGs already preview as highlighted
/// source — and NSImage's SVG decoding is unreliable anyway.
func explorerIsImagePath(_ path: String) -> Bool {
    switch (path as NSString).pathExtension.lowercased() {
    case "png", "jpg", "jpeg", "gif", "webp", "ico", "bmp", "tiff", "tif", "heic", "heif": true
    default: false
    }
}

/// Memoized preview highlighting. Highlighting runs the hljs JSContext
/// synchronously (SyntaxHighlighter is main-actor confined), so beyond
/// a size ceiling the preview falls back to plain mono text rather
/// than stalling the panel on a 256 KB file.
@MainActor
private enum PreviewHighlight {
    private static let highlightByteLimit = 128 * 1024

    private final class Box: NSObject {
        let value: AttributedString

        init(_ value: AttributedString) {
            self.value = value
        }
    }

    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 24
        return cache
    }()

    static func attributed(_ content: String, path: String) -> AttributedString {
        guard content.utf8.count <= highlightByteLimit else {
            return SyntaxHighlighter.plain(content)
        }
        let key = "\(path)#\(content.hashValue)" as NSString
        if let hit = cache.object(forKey: key) {
            return hit.value
        }
        let ext = (path as NSString).pathExtension
        let rendered = SyntaxHighlighter.attributed(content, language: ext.isEmpty ? nil : ext)
        cache.setObject(Box(rendered), forKey: key)
        return rendered
    }
}
