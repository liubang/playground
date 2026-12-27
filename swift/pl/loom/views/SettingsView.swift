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

/// The settings panel (WebUI SettingsPanel): a modal config.yaml
/// graphical editor — header (title + config path + search + close),
/// grouped left tab nav, spec-driven content, and a footer with the
/// status line and reload/discard/close/save. Closing with unsaved edits confirms first.
struct SettingsView: View {
    @Bindable var store: SettingsStore
    let onClose: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var tabNavNamespace

    @State private var searchQuery = ""
    @FocusState private var searchFocused: Bool

    /// The destructive action waiting on the discard confirmation
    /// (WebUI confirmDialog): closing the panel, or reloading and
    /// throwing away the draft.
    private enum DiscardAction: Identifiable {
        case close
        case reload

        var id: Int {
            switch self {
            case .close: 0
            case .reload: 1
            }
        }
    }

    private static let navGroups: [(title: String, ids: [String])] = [
        ("核心与扩展", ["providers", "agent", "skills", "mcp", "kb"]),
        ("安全与系统", ["limits", "permission", "system"]),
    ]

    private var searchMatches: [SettingsSearchItem] {
        guard store.loadState == .loaded else { return [] }
        return SettingsStore.searchItems(query: searchQuery, draft: store.draft)
    }

    private var showingSearchResults: Bool {
        store.loadState == .loaded && !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline(axis: .horizontal)
            bodyContent
                .overlay(alignment: .topTrailing) {
                    if showingSearchResults {
                        searchResultsPanel
                            .padding(.top, 8)
                            .padding(.trailing, Theme.moduleInset)
                    }
                }
            Hairline(axis: .horizontal)
            footer
        }
        // Wider-than-tall settings chrome: roomy enough for provider
        // meta lines (type · URL · N 个模型) without truncation. The
        // form column itself is capped below, so the extra width lands
        // as margins rather than over-stretched input rows.
        .frame(minWidth: 760, idealWidth: 1000, maxWidth: 1240,
               minHeight: 520, idealHeight: 680, maxHeight: 880)
        .background(Theme.bg0)
        .presentationBackground(Theme.bg0)
        // Toasts float above the footer (bottom-trailing) so they never occlude
        // trailing action buttons on the topmost settings card.
        .overlay(alignment: .bottomTrailing) {
            ToastHost()
                .padding(.bottom, 64)
                .padding(.trailing, 16)
        }
        // The sheet-level confirm-dialog host: it registers AFTER the
        // window root's, so it renders the dialog while the sheet is up
        // (ConfirmCenter: topmost host wins).
        .overlay { ConfirmDialogHost() }
        .interactiveDismissDisabled(store.hasUnsavedChanges || ConfirmCenter.shared.current != nil)
        .environment(
            \.secretIdentity,
            [store.revision, String(store.hasUnsavedChanges)] + store.draft.providers.flatMap { card in
                [card.id.uuidString, card.fields["name"]?.textValue ?? ""]
            },
        )
        .onReceive(NotificationCenter.default.publisher(for: .loomSettingsFind)) { _ in
            guard ConfirmCenter.shared.current == nil else { return }
            searchFocused = true
        }
        .task { await store.load() }
    }

    /// Dirty-state guard for close/reload: confirm via the in-app
    /// dialog, then run the pending action.
    private func confirmDiscard(_ action: DiscardAction) {
        ConfirmCenter.shared.ask(ConfirmRequest(
            title: "放弃未保存的修改？",
            message: "这些修改将会丢失。",
            confirmTitle: "放弃修改",
            cancelTitle: "继续编辑",
        ) {
            switch action {
            case .close:
                onClose()
            case .reload:
                Task { await store.load(manual: true) }
            }
        })
    }

    // MARK: Header (.settings-head: compact title + path + search + close)

    private var header: some View {
        HStack(spacing: 10) {
            Text("设置")
                .font(Theme.sectionTitleFont)
                .foregroundStyle(Theme.heading)
                .accessibilityAddTraits(.isHeader)
            if !store.cfgPath.isEmpty {
                HStack(spacing: 4) {
                    Text((store.cfgPath as NSString).abbreviatingWithTildeInPath)
                        .font(Theme.monoXs)
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(store.cfgPath)
                    if !store.cfgRawPath.isEmpty {
                        GhostButton(.compact) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(store.cfgRawPath, forType: .string)
                            ToastCenter.shared.post("已复制配置文件路径", info: true)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .help("复制配置文件路径")
                        .accessibilityLabel("复制配置文件路径")

                        GhostButton(.compact) {
                            revealConfigInFinder()
                        } label: {
                            Image(systemName: "folder")
                        }
                        .help(store.cfgExists ? "在 Finder 中显示配置文件" : "在 Finder 中打开配置目录")
                        .accessibilityLabel("在 Finder 中显示配置文件")
                    }
                }
            }
            if store.hasUnsavedChanges {
                StatusPill(title: "未保存", foreground: Theme.warningText)
                    .help("有尚未保存的配置修改")
            }
            Spacer(minLength: 12)
            MiniSearchField(
                placeholder: "搜索设置项 (⌘F)",
                text: $searchQuery,
                width: 210,
                externalFocus: $searchFocused,
            )
            .onSubmit {
                if let first = searchMatches.first {
                    selectSearchMatch(first)
                }
            }
            .onExitCommand {
                if !searchQuery.isEmpty {
                    searchQuery = ""
                } else {
                    searchFocused = false
                }
            }
            GhostButton(action: attemptClose) {
                Image(systemName: "xmark")
            }
            .help("关闭 (Esc)")
            .accessibilityLabel("关闭设置")
        }
        .padding(.horizontal, Theme.moduleInset)
        .padding(.vertical, Theme.chromeInset)
        .background(Theme.panelSurface)
    }

    private func revealConfigInFinder() {
        let raw = store.cfgRawPath
        guard !raw.isEmpty else { return }
        let url = URL(fileURLWithPath: raw)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            let parent = url.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: parent.path) {
                NSWorkspace.shared.open(parent)
            } else {
                ToastCenter.shared.post("配置文件与目录尚未创建，保存设置后将自动生成。", info: true)
            }
        }
    }

    private func selectSearchMatch(_ item: SettingsSearchItem) {
        searchQuery = ""
        searchFocused = false
        store.jumpToSearchItem(item)
    }

    private var searchResultsPanel: some View {
        let matches = searchMatches
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.muted)
                    .accessibilityHidden(true)
                Text(matches.isEmpty ? "没有匹配的设置项" : "找到 \(matches.count) 项设置")
                    .font(Theme.sectionLabelFont)
                    .foregroundStyle(Theme.heading)
                Spacer(minLength: 8)
                Text("↩ 跳转 · ⎋ 关闭")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.muted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if !matches.isEmpty {
                Hairline(axis: .horizontal)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(matches.prefix(40)) { item in
                            Button { selectSearchMatch(item) } label: {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.title)
                                            .font(.system(size: Theme.textSm, weight: .medium))
                                            .foregroundStyle(Theme.fg)
                                            .lineLimit(1)
                                        Text(item.subtitle)
                                            .font(Theme.monoXs)
                                            .foregroundStyle(Theme.muted)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer(minLength: 8)
                                    StatusPill(
                                        title: "\(item.tabLabel) · \(item.sectionTitle)",
                                        foreground: Theme.muted,
                                    )
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(SettingsSearchRowButtonStyle())
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 320)
            }
        }
        .frame(width: 440)
        .outlinedSurface(Theme.bg1, radius: Theme.radiusLg, border: Theme.borderStrong)
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.36 : 0.14), radius: 16, y: 6)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    // MARK: Body (tab nav + content)

    private var bodyContent: some View {
        let dirtyTabs = store.dirtyTabs
        let tabById = Dictionary(uniqueKeysWithValues: settingsTabs.map { ($0.id, $0) })
        return HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Self.navGroups, id: \.title) { group in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.title)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Theme.muted)
                                .padding(.horizontal, Theme.chromeInset)
                                .padding(.bottom, 2)
                            ForEach(group.ids, id: \.self) { id in
                                if let tab = tabById[id] {
                                    SettingsTabButton(
                                        tab: tab,
                                        active: store.activeTab == tab.id,
                                        indicator: tabIndicator(for: tab.id, dirtyTabs: dirtyTabs),
                                        namespace: tabNavNamespace,
                                    ) {
                                        searchQuery = ""
                                        searchFocused = false
                                        withAnimation(reduceMotion ? nil : Theme.springSnappy) {
                                            store.activeTab = tab.id
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Wide enough that five-character category labels and badges never wrap.
            .frame(width: 162)
            .background(Theme.panelSurface)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("设置类别")

            Hairline(axis: .vertical)

            switch store.loadState {
            case .idle, .loading:
                InlineProgressLabel(title: "正在加载配置…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case let .failed(error):
                VStack(spacing: 10) {
                    Label("配置加载失败：\(error)", systemImage: "exclamationmark.triangle")
                        .font(.system(size: Theme.textMd))
                        .foregroundStyle(Theme.errorText)
                    Button("重试") { Task { await store.load() } }
                        .buttonStyle(OutlineButtonStyle())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .loaded:
                VStack(spacing: 0) {
                    if !store.restartPendingFields.isEmpty {
                        restartBanner
                        Hairline(axis: .horizontal)
                    }
                    tabContent
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func tabIndicator(for tabId: String, dirtyTabs: Set<String>) -> SettingsTabIndicator? {
        if dirtyTabs.contains(tabId) {
            return .init(color: Theme.warningText, help: "该页有未保存的修改")
        }
        if tabId == "mcp", store.mcpFailureCount > 0 {
            return .init(color: Theme.errorText, help: "\(store.mcpFailureCount) 个 MCP 服务器连接失败")
        }
        if tabId == "providers", store.loadState == .loaded, !store.hasConfiguredProvider {
            return .init(color: Theme.warningText, help: "请至少配置一个模型提供方")
        }
        return nil
    }

    private var restartBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.warningText)
                .accessibilityHidden(true)
            Text("以下配置已保存，需重启 Loom 服务后生效：\(store.restartPendingFields.joined(separator: "、"))")
                .font(.system(size: Theme.textXs, weight: .medium))
                .foregroundStyle(Theme.fg)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            GhostButton(.compact, action: store.dismissRestartBanner) {
                Image(systemName: "xmark")
            }
            .help("关闭提醒")
            .accessibilityLabel("关闭重启提醒")
        }
        .padding(.horizontal, Theme.moduleInset)
        .padding(.vertical, 8)
        .background(Theme.warning.opacity(0.09))
    }

    /// Mount on demand: only the active tab renders (WebUI
    /// mount-on-demand; the draft lives in the store and survives).
    private var tabContent: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: Theme.sectionGap) {
                    switch store.activeTab {
                    case "providers":
                        ProvidersTabView(store: store)
                    case "mcp":
                        McpTabView(store: store)
                    case "skills":
                        SkillsTabView(store: store)
                    default:
                        if let spec = settingsTabs.first(where: { $0.id == store.activeTab }),
                           let sections = spec.sections
                        {
                            if spec.id == "system" {
                                SystemAppearanceSection(highlighted: store.searchHighlightFieldId == "client.appearance")
                                    .id("client.appearance")
                                SystemWorkspacesSection(store: store)
                                let primarySections = sections.filter { $0.0 == "开发工具链" }
                                let advancedSections = sections.filter { $0.0 != "开发工具链" }
                                SectionsTabView(tabId: "system", sections: primarySections, store: store)
                                SystemEnvironmentSection(store: store)
                                SystemAdvancedSectionsView(sections: advancedSections, store: store)
                            } else {
                                if spec.id == "permission" {
                                    PermissionPostureSummaryView(store: store)
                                }
                                SectionsTabView(tabId: spec.id, sections: sections, store: store)
                            }
                        }
                    }
                }
                // Readable form measure: cap the content column and
                // center it — past that, extra sheet width becomes side
                // margins instead of silly-long fields.
                .frame(maxWidth: 900, alignment: .leading)
                .padding(.horizontal, Theme.gridStep)
                .padding(.vertical, Theme.moduleInset)
                .frame(maxWidth: .infinity)
            }
            .id(store.activeTab)
            .task(id: store.locateNonce) {
                // WebUI locate: yield once so tab mount and card/advanced
                // expansion settle before scrolling the failing field into view.
                guard store.locateNonce > 0, let fieldId = store.invalid else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    proxy.scrollTo(fieldId, anchor: .center)
                }
            }
            .task(id: store.searchHighlightNonce) {
                guard store.searchHighlightNonce > 0, let fieldId = store.searchHighlightFieldId else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    proxy.scrollTo(fieldId, anchor: .center)
                }
            }
        }
    }

    // MARK: Footer (.settings-foot)

    private var footer: some View {
        let hasChanges = store.hasUnsavedChanges
        return HStack(spacing: 10) {
            Button {
                if hasChanges {
                    confirmDiscard(.reload)
                } else {
                    Task { await store.load(manual: true) }
                }
            } label: {
                Label("重新加载", systemImage: "arrow.clockwise")
            }
            .buttonStyle(OutlineButtonStyle())
            .disabled(store.saving || store.loadState == .loading)

            if hasChanges, store.baselineDraft != nil {
                Button {
                    store.discardDraftChanges()
                } label: {
                    Label("撤销修改", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(OutlineButtonStyle())
                .disabled(store.saving)
                .help("还原本次未保存的所有改动到上次加载或保存的状态")
            }

            Spacer(minLength: 8)
            // .settings-msg: width-capped, right-aligned against the buttons.
            if !store.msg.isEmpty {
                Text(store.msg)
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(store.msgIsError ? Theme.errorText : Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(store.msg)
                    .frame(maxWidth: 380, alignment: .trailing)
            }
            Button(hasChanges ? "取消" : "关闭", action: attemptClose)
                .buttonStyle(OutlineButtonStyle())
                .keyboardShortcut(ConfirmCenter.shared.current == nil && !searchFocused ? .cancelAction : nil)
            Button { Task { await store.save() } } label: {
                Label(store.saving ? "正在保存…" : "保存设置", systemImage: "checkmark")
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(!hasChanges || store.saving || store.loadState != .loaded)
            .keyboardShortcut(ConfirmCenter.shared.current == nil ? KeyboardShortcut("s", modifiers: .command) : nil)
            .overlay {
                if store.flashSave || hasChanges {
                    Capsule()
                        .strokeBorder(store.flashSave ? Theme.success : Theme.warningText)
                        .padding(-3)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityValue(hasChanges ? "有未保存的修改" : "无未保存修改")
            .help(hasChanges ? "保存修改到 config.yaml（⌘S）" : "当前没有未保存的修改")
        }
        .padding(.horizontal, Theme.moduleInset)
        .padding(.vertical, Theme.chromeInset)
        .background(Theme.panelSurface)
    }

    private func attemptClose() {
        guard ConfirmCenter.shared.current == nil else { return }
        if store.hasUnsavedChanges {
            confirmDiscard(.close)
        } else {
            onClose()
        }
    }
}

private struct SettingsSearchRowButtonStyle: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed ? Theme.selection : (hovered ? Theme.bg2 : .clear),
                in: .rect(cornerRadius: Theme.radiusMd),
            )
            .onHover { hovered = $0 }
    }
}

private struct SettingsTabIndicator {
    let color: Color
    let help: String
}

/// Vertical settings navigation uses the same selection and focus tokens as the sidebar.
private struct SettingsTabButton: View {
    let tab: TabSpec
    let active: Bool
    var indicator: SettingsTabIndicator?
    let namespace: Namespace.ID
    let action: () -> Void
    @State private var hovered = false
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: tab.icon)
                    .font(.system(size: Theme.textSm, weight: .medium))
                    .frame(width: 16)
                    .opacity(active || hovered ? 1 : 0.85)
                    .accessibilityHidden(true)
                Text(tab.label)
                    .font(active ? Theme.navigationTitleFont : .system(size: Theme.textMd))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let indicator {
                    Circle()
                        .fill(indicator.color)
                        .frame(width: 6, height: 6)
                        .help(indicator.help)
                        .accessibilityLabel(indicator.help)
                }
            }
            .foregroundStyle(active ? Theme.primaryText : (hovered ? Theme.fg : Theme.muted))
            .padding(.horizontal, Theme.chromeInset)
            .frame(minHeight: 32)
            .background {
                if active {
                    RoundedRectangle(cornerRadius: Theme.radiusSm)
                        .fill(Theme.selection)
                        .matchedGeometryEffect(id: "settings-tab-active", in: namespace)
                } else if hovered {
                    RoundedRectangle(cornerRadius: Theme.radiusSm)
                        .fill(Theme.bg2)
                }
            }
            .controlOutline(in: .rect(cornerRadius: Theme.radiusSm), focused: focused)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

// MARK: - Sections tab (spec-driven, WebUI SectionsTab)

struct SectionsTabView: View {
    var tabId = ""
    let sections: [(String, [FieldSpec])]
    @Bindable var store: SettingsStore

    var body: some View {
        ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
            SettingsSection(section.0) {
                sectionBody(title: section.0, fields: section.1)
            }
        }
    }

    @ViewBuilder
    func sectionBody(title: String, fields: [FieldSpec]) -> some View {
        if title == "上下文压缩" {
            ContextCompactionRulerView(store: store)
        }
        if title == "Langfuse 追踪", let warning = tracingMutexWarning {
            Label(warning, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: Theme.textXs, weight: .medium))
                .foregroundStyle(Theme.warningText)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .outlinedSurface(Theme.warning.opacity(0.08), radius: Theme.radiusMd, border: Theme.warning.opacity(0.3))
        }
        ForEach(fields, id: \.key) { spec in
            let inactiveNote = inactiveNotice(for: spec.key)
            FieldRow(
                spec: spec,
                value: store.draft.globals[spec.key] ?? spec.emptyState,
                invalid: store.invalid == spec.key,
                errorMessage: store.invalid == spec.key ? store.invalidMessage : nil,
                highlighted: store.searchHighlightFieldId == spec.key,
                suggestions: suggestions(for: spec.key),
                pathPicker: pathPicker(for: spec.key),
                quickChips: SettingsQuickChips.forKey(spec.key),
                previewPills: spec.key == "knowledge_base.collections" ? store.draftKBCollectionNames : [],
                inactiveNotice: inactiveNote,
                warningNotice: warningNotice(for: spec.key),
                overrideRequired: overrideRequired(for: spec.key),
                onChange: { store.setGlobal(spec.key, $0) },
                onReveal: spec.revealRef.map { ref in
                    { await store.reveal(ref) }
                },
            )
            .opacity(inactiveNote == nil ? 1 : 0.62)
            .id(spec.key)
        }
    }

    private static let modelRefKeys: Set<String> = [
        reviewModelField.key,
        "subagent.model",
        "memory.extract_model",
        "memory.consolidation_model",
        "sessions.title_model",
    ]

    private func text(_ key: String) -> String {
        store.draft.globals[key]?.textValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var tracingMutexWarning: String? {
        let pubBoth = !(store.draft.globals["tracing.public_key"]?.textValue.isEmpty ?? true)
            && !text("tracing.public_key_env").isEmpty
        let secBoth = !(store.draft.globals["tracing.secret_key"]?.textValue.isEmpty ?? true)
            && !text("tracing.secret_key_env").isEmpty
        if pubBoth, secBoth {
            return "Langfuse 公钥和密钥均同时配置了明文与环境变量，建议只保留其中一种方式。"
        }
        if pubBoth {
            return "Langfuse 公钥与公钥环境变量同时配置，建议只保留其中一种。"
        }
        if secBoth {
            return "Langfuse 密钥与密钥环境变量同时配置，建议只保留其中一种。"
        }
        return nil
    }

    private func inactiveNotice(for key: String) -> String? {
        if key.hasPrefix("sandbox.proxy."), text("sandbox.network") != "proxy" {
            return "仅在网络姿态为 proxy 时生效"
        }
        if key == reviewModelField.key, text("approval.mode") == SessionApprovalMode.requestApproval.rawValue {
            return "当前默认模式为「请求审批」，仅在切换为「自动审批」时使用该模型"
        }
        if key.hasPrefix("subagent."), key != "subagent.enabled", text("subagent.enabled") == "false" {
            return "子智能体已关闭，此项当前不生效"
        }
        if key.hasPrefix("memory."), key != "memory.enabled", text("memory.enabled") == "false" {
            return "长期记忆已关闭，此项当前不生效"
        }
        if key.hasPrefix("image."), key != "image.enabled", text("image.enabled") == "false" {
            return "文生图已关闭，此项当前不生效"
        }
        if key.hasPrefix("knowledge_base."), key != "knowledge_base.enabled", text("knowledge_base.enabled") == "false" {
            return "知识库已关闭，此项当前不生效"
        }
        if key == "share.listen", text("share.enabled") == "false" {
            return "局域网分享已关闭，此项当前不生效"
        }
        if key.hasPrefix("browser."), key != "browser.enabled", text("browser.enabled") == "false" {
            return "浏览器工具已关闭，此项当前不生效"
        }
        if key.hasPrefix("tracing."), key != "tracing.enabled", text("tracing.enabled") == "false" {
            return "Langfuse 追踪已关闭，此项当前不生效"
        }
        if key.hasPrefix("web_search."), key != "web_search.enabled", text("web_search.enabled") != "true" {
            return "网页搜索未开启，此项当前不生效"
        }
        return nil
    }

    private func warningNotice(for key: String) -> String? {
        if key == "sessions.gc_archived_after" {
            let v = text(key)
            if !v.isEmpty, v != "0" {
                return "高危提醒：归档超过 \(v) 的会话将被永久删除且不可恢复。"
            }
        }
        if key == "image.enabled", text(key).isEmpty {
            let hasProv = !text("image.provider").isEmpty
            let hasModel = !text("image.model").isEmpty
            if hasProv != hasModel {
                return hasProv
                    ? "自动模式还需填写「图像模型」才会启用文生图。"
                    : "自动模式还需填写「凭证提供方」才会启用文生图。"
            }
        }
        return nil
    }

    private func overrideRequired(for key: String) -> Bool? {
        if key == "knowledge_base.base_url" || key == "knowledge_base.collections",
           text("knowledge_base.enabled") == "false"
        {
            return false
        }
        return nil
    }

    private func suggestions(for key: String) -> [String] {
        if Self.modelRefKeys.contains(key) {
            return store.draftModelRefs
        }
        if key == "image.provider" {
            return store.draftOpenAIProviderNames
        }
        if key == "knowledge_base.default_collection" {
            return store.draftKBCollectionNames
        }
        return []
    }

    private func pathPicker(for key: String) -> FieldPathPickerMode? {
        switch key {
        case "browser.chrome_path": .file
        case "tools.path_extra": .appendDirectoryLine
        default: nil
        }
    }
}

/// Shared Go-duration quick preset chips across Limits, Providers, Agent, and System tabs.
enum SettingsQuickChips {
    static func forKey(_ key: String) -> [(label: String, value: String)] {
        switch key {
        case "runaway.stall_timeout":
            [("5m", "5m"), ("15m", "15m"), ("30m", "30m"), ("关闭", "0")]
        case "response_header_timeout":
            [("30s", "30s"), ("60s", "60s"), ("2m", "2m"), ("关闭", "0")]
        case "stream_idle_timeout":
            [("60s", "60s"), ("120s", "120s"), ("5m", "5m"), ("关闭", "0")]
        case "attempt_timeout":
            [("5m", "5m"), ("10m", "10m"), ("30m", "30m"), ("关闭", "0")]
        case "memory.run_interval":
            [("15m", "15m"), ("30m", "30m"), ("1h", "1h"), ("仅启动", "0")]
        case "memory.min_session_idle":
            [("30m", "30m"), ("1h", "1h"), ("4h", "4h")]
        case "memory.max_session_age", "sessions.auto_archive_after", "sessions.gc_archived_after":
            [("7天 (168h)", "168h"), ("30天 (720h)", "720h"), ("90天 (2160h)", "2160h"), ("关闭", "0")]
        case "browser.idle_ttl":
            [("3m", "3m"), ("5m", "5m"), ("15m", "15m")]
        case "browser.nav_timeout":
            [("15s", "15s"), ("30s", "30s"), ("60s", "60s"), ("2m", "2m")]
        case "knowledge_base.timeout":
            [("5s", "5s"), ("10s", "10s"), ("30s", "30s"), ("60s", "60s")]
        case "startup_timeout":
            [("15s", "15s"), ("30s", "30s"), ("60s", "60s")]
        case "tool_timeout":
            [("1m", "1m"), ("5m", "5m"), ("10m", "10m")]
        default:
            []
        }
    }
}

/// Visual 0%–100% ruler for context compaction thresholds (Limits tab).
struct ContextCompactionRulerView: View {
    @Bindable var store: SettingsStore

    private func ratio(_ key: String, fallback: Double) -> Double {
        let raw = store.draft.globals[key]?.textValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty, let val = Double(raw), val.isFinite else { return fallback }
        return val
    }

    private var noticeLevels: [Double] {
        let raw = store.draft.globals["context.notice_levels"]?.textValue
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if raw.isEmpty {
            return [0.60, 0.75]
        }
        return raw.split { $0 == "," || $0.isWhitespace }.compactMap(Double.init)
    }

    var body: some View {
        let target = ratio("context.compact_target_ratio", fallback: 0.50)
        let trigger = ratio("context.compact_trigger_ratio", fallback: 0.80)
        let util = ratio("context.utilization", fallback: 0.95)
        let notices = noticeLevels
        let hasOrderConflict = target >= trigger || trigger > util || notices.contains { $0 >= trigger || $0 <= 0 }

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("上下文窗口占用标尺（实时预览）")
                    .font(.system(size: Theme.textXs, weight: .semibold))
                    .foregroundStyle(Theme.fg)
                Spacer()
                if hasOrderConflict {
                    Label("阈值顺序存在冲突", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: Theme.textXs, weight: .medium))
                        .foregroundStyle(Theme.errorText)
                }
            }

            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let clamp: (Double) -> CGFloat = { CGFloat(min(max($0, 0), 1)) * w }
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Theme.bg2)
                        .frame(height: 8)
                    // Safe usable zone up to utilization cap.
                    Capsule()
                        .fill(Theme.primary.opacity(0.16))
                        .frame(width: clamp(util), height: 8)
                    // Post-compaction target zone.
                    Capsule()
                        .fill(Theme.success.opacity(0.45))
                        .frame(width: clamp(target), height: 8)
                    // Compaction trigger-to-utilization warning band.
                    if trigger < util {
                        Rectangle()
                            .fill(Theme.warning.opacity(0.42))
                            .frame(width: max(2, clamp(util) - clamp(trigger)), height: 8)
                            .offset(x: clamp(trigger))
                    }
                    // Notice ticks.
                    ForEach(Array(notices.enumerated()), id: \.offset) { _, level in
                        Capsule()
                            .fill(Theme.infoText)
                            .frame(width: 2.5, height: 14)
                            .offset(x: max(0, clamp(level) - 1.25))
                    }
                    // Target marker.
                    Capsule()
                        .fill(Theme.successText)
                        .frame(width: 3, height: 16)
                        .offset(x: max(0, clamp(target) - 1.5))
                    // Trigger marker.
                    Capsule()
                        .fill(Theme.warningText)
                        .frame(width: 3, height: 16)
                        .offset(x: max(0, clamp(trigger) - 1.5))
                    // Utilization cap marker.
                    Capsule()
                        .fill(Theme.errorText)
                        .frame(width: 3, height: 16)
                        .offset(x: max(0, clamp(util) - 1.5))
                }
                .frame(maxHeight: .infinity)
            }
            .frame(height: 18)

            HStack(spacing: 14) {
                legendDot(Theme.successText, "目标 \(pct(target))")
                legendDot(Theme.infoText, "提醒 " + (notices.isEmpty ? "无" : notices.map(pct).joined(separator: " / ")))
                legendDot(Theme.warningText, "触发 \(pct(trigger))")
                legendDot(Theme.errorText, "上限 \(pct(util))")
            }
            .font(Theme.monoXs)
            .foregroundStyle(Theme.muted)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .outlinedSurface(Theme.cardSurface, radius: Theme.radiusMd, border: hasOrderConflict ? Theme.errorText.opacity(0.6) : Theme.borderSubtle)
    }

    private func pct(_ v: Double) -> String {
        "\(Int((v * 100).rounded()))%"
    }

    private func legendDot(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label)
        }
    }
}

/// Live security posture overview card at the top of the Permissions tab.
struct PermissionPostureSummaryView: View {
    @Bindable var store: SettingsStore

    private func text(_ key: String) -> String {
        store.draft.globals[key]?.textValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    var body: some View {
        let autoReview = text("approval.mode") == SessionApprovalMode.autoReview.rawValue
        let requireIso = store.draft.globals["sandbox.require_isolation"]?.flagValue == true
        let net = text("sandbox.network")
        let netInfo: (label: String, tint: Color) = switch net {
        case "proxy": ("代理过滤", Theme.infoText)
        case "full": ("完全放行（高风险）", Theme.errorText)
        default: ("逐次审批联网", Theme.successText)
        }

        HStack(spacing: 12) {
            postureItem(
                icon: autoReview ? "sparkles" : "hand.raised",
                title: "默认审批",
                value: autoReview ? "自动审批" : "请求审批",
                tint: autoReview ? Theme.warningText : Theme.successText,
            )
            Hairline(axis: .vertical).frame(height: 28)
            postureItem(
                icon: requireIso ? "lock.shield.fill" : "shield",
                title: "沙箱策略",
                value: requireIso ? "强制沙箱隔离" : "允许按会话调整",
                tint: requireIso ? Theme.successText : Theme.muted,
            )
            Hairline(axis: .vertical).frame(height: 28)
            postureItem(
                icon: "network",
                title: "出站网络",
                value: netInfo.label,
                tint: netInfo.tint,
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .outlinedSurface(Theme.cardSurface, radius: Theme.radiusLg, border: Theme.borderSubtle)
    }

    private func postureItem(icon: String, title: String, value: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.muted)
                Text(value)
                    .font(.system(size: Theme.textSm, weight: .semibold))
                    .foregroundStyle(Theme.fg)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Collapsible container for lower-frequency System integrations (Langfuse, Share, Browser, Logs, TUI).
struct SystemAdvancedSectionsView: View {
    let sections: [(String, [FieldSpec])]
    @Bindable var store: SettingsStore

    @State private var expandedTitles: Set<String> = []

    var body: some View {
        SettingsSection("集成与高级系统设置") {
            let helper = SectionsTabView(tabId: "system", sections: sections, store: store)
            ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
                let isOpen = expandedTitles.contains(section.0)
                let summary = sectionSummary(for: section.0, fields: section.1)
                SettingsCard(
                    isOpen: isOpen,
                    onToggle: {
                        if isOpen {
                            expandedTitles.remove(section.0)
                        } else {
                            expandedTitles.insert(section.0)
                        }
                    },
                ) {
                    HStack(spacing: 8) {
                        Text(section.0)
                            .font(.system(size: Theme.textMd, weight: .semibold))
                            .foregroundStyle(Theme.fg)
                        if let badge = summary.badge {
                            StatusPill(title: badge.text, foreground: badge.tint)
                        }
                        if !summary.meta.isEmpty {
                            Text(summary.meta)
                                .font(.system(size: Theme.textXs))
                                .foregroundStyle(Theme.muted)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                } content: {
                    helper.sectionBody(title: section.0, fields: section.1)
                }
            }
        }
        .onAppear {
            seedInitialExpansion()
            revealTargetedSection()
        }
        .onChange(of: store.locateNonce) { _, _ in revealTargetedSection() }
        .onChange(of: store.searchHighlightNonce) { _, _ in revealTargetedSection() }
    }

    private func seedInitialExpansion() {
        for (title, fields) in sections {
            if isSectionConfigured(fields) {
                expandedTitles.insert(title)
            }
        }
    }

    private func revealTargetedSection() {
        let targets = [store.invalid, store.searchHighlightFieldId].compactMap(\.self)
        guard !targets.isEmpty else { return }
        for (title, fields) in sections {
            if fields.contains(where: { targets.contains($0.key) }) {
                expandedTitles.insert(title)
            }
        }
    }

    private func isSectionConfigured(_ fields: [FieldSpec]) -> Bool {
        fields.contains { spec in
            let state = store.draft.globals[spec.key] ?? spec.emptyState
            switch state {
            case let .flag(b): return b
            case let .text(s): return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
    }

    private func sectionSummary(
        for title: String, fields: [FieldSpec],
    ) -> (badge: (text: String, tint: Color)?, meta: String) {
        let configuredCount = fields.count { spec in
            let state = store.draft.globals[spec.key] ?? spec.emptyState
            switch state {
            case let .flag(b): return b
            case let .text(s): return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
        switch title {
        case "Langfuse 追踪":
            let v = store.draft.globals["tracing.enabled"]?.textValue ?? ""
            if v == "false" {
                return (("已关闭", Theme.warningText), "")
            }
            return (nil, configuredCount > 0 ? "已配置 \(configuredCount) 项" : "沿用默认")
        case "局域网分享":
            let v = store.draft.globals["share.enabled"]?.textValue ?? ""
            if v == "true" {
                return (("已启用", Theme.successText), store.draft.globals["share.listen"]?.textValue ?? "")
            }
            return (("默认关", Theme.muted), configuredCount > 0 ? "已自定义 \(configuredCount) 项" : "")
        case "网页搜索（可选）":
            let v = store.draft.globals["web_search.enabled"]?.textValue ?? ""
            return v == "true" ? (("已启用", Theme.successText), "") : (("默认关", Theme.muted), "")
        case "浏览器":
            let v = store.draft.globals["browser.enabled"]?.textValue ?? ""
            if v == "false" {
                return (("已关闭", Theme.warningText), "")
            }
            return (("默认开", Theme.successText), configuredCount > 0 ? "已自定义 \(configuredCount) 项" : "")
        default:
            return (nil, configuredCount > 0 ? "已配置 \(configuredCount) 项" : "沿用默认")
        }
    }
}

extension FieldSpec {
    /// Initial control state (SettingsPanel emptyState).
    var emptyState: ControlState {
        type == .bool || type == .flagList ? .flag(false) : .text("")
    }
}

enum FieldPathPickerMode: Equatable, Sendable {
    case directory
    case file
    case appendDirectoryLine
}

private extension EnvironmentValues {
    @Entry var secretIdentity: [String] = []
}

struct FieldRow: View {
    @Environment(\.secretIdentity) private var secretIdentity
    let spec: FieldSpec
    let value: ControlState
    var invalid = false
    var errorMessage: String?
    var highlighted = false
    var suggestions: [String] = []
    var pathPicker: FieldPathPickerMode?
    var quickChips: [(label: String, value: String)] = []
    var multiSelectOptions: [(value: String, label: String)] = []
    var previewPills: [String] = []
    var inactiveNotice: String?
    var warningNotice: String?
    var overrideRequired: Bool?
    let onChange: (ControlState) -> Void
    var onReveal: (() async -> String?)?

    @State private var revealedSecret: String?
    @State private var revealedValue: ControlState?
    @State private var revealedIdentity: [String] = []
    @State private var revealGeneration = 0
    @State private var revealPending = false
    @State private var multilineFocused = false

    private var revealed: String? {
        guard revealedValue == value, revealedIdentity == secretIdentity else { return nil }
        return revealedSecret
    }

    static let labelWidth: CGFloat = 172
    static let columnSpacing: CGFloat = 12

    var body: some View {
        HStack(alignment: .top, spacing: Self.columnSpacing) {
            if let label = spec.label {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(label)
                            .foregroundStyle(Theme.fg)
                        if overrideRequired ?? spec.required {
                            Text("*")
                                .foregroundStyle(Theme.errorText)
                        }
                    }
                    .font(.system(size: Theme.textMd, weight: .medium))
                    if let def = spec.def {
                        Text("默认：\(def)")
                            .font(.system(size: Theme.textXs))
                            .foregroundStyle(Theme.muted)
                    }
                }
                .frame(width: Self.labelWidth, alignment: .leading)
                .padding(.top, 6)
            }
            VStack(alignment: .leading, spacing: 5) {
                control
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !quickChips.isEmpty {
                    quickChipBar
                }
                if !previewPills.isEmpty {
                    previewPillBar
                }
                if invalid, let errorMessage, !errorMessage.isEmpty {
                    Label(errorMessage, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: Theme.textXs, weight: .medium))
                        .foregroundStyle(Theme.errorText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let warningNotice, !warningNotice.isEmpty {
                    Label(warningNotice, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: Theme.textXs, weight: .medium))
                        .foregroundStyle(Theme.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let inactiveNotice, !inactiveNotice.isEmpty {
                    Text(inactiveNotice)
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let hint = effectiveHint {
                    Text(hint)
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, highlighted ? 6 : 0)
        .padding(.horizontal, highlighted ? 8 : 0)
        .background(highlighted ? Theme.selection.opacity(0.6) : .clear, in: .rect(cornerRadius: Theme.radiusMd))
        .overlay {
            if highlighted {
                RoundedRectangle(cornerRadius: Theme.radiusMd)
                    .strokeBorder(Theme.focusRing, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: value) { _, _ in hideSecret() }
        .onChange(of: secretIdentity) { _, _ in hideSecret() }
        .onDisappear { hideSecret() }
    }

    /// The select type's per-option explanation wins over the static
    /// hint (WebUI optionHints).
    private var effectiveHint: String? {
        if spec.type == .select, let hints = spec.optionHints {
            return hints[value.textValue] ?? spec.hint
        }
        return spec.hint
    }

    @ViewBuilder private var control: some View {
        switch spec.type {
        case .bool, .flagList:
            Toggle(spec.label ?? spec.key, isOn: flagBinding)
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(Theme.primaryText)
        case .tristate:
            Picker(spec.label ?? spec.key, selection: textBinding) {
                Text("开").tag("true")
                Text("关").tag("false")
                Text("自动").tag("")
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 210)
        case .select:
            // .set-input.sel: dropdowns don't span the full row.
            Picker(spec.label ?? spec.key, selection: textBinding) {
                ForEach(spec.options ?? [], id: \.0) { option in
                    Text(option.1).tag(option.0)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: 320, alignment: .leading)
        case .textarea, .listText, .kvText, .pairList:
            if spec.type == .listText, !multiSelectOptions.isEmpty {
                multiSelectChipBar
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    multiline(text: textBinding, rows: spec.rows ?? (spec.type == .textarea ? 4 : 3))
                    if pathPicker == .appendDirectoryLine {
                        Button {
                            pickPath(.appendDirectoryLine)
                        } label: {
                            Label("添加目录…", systemImage: "folder.badge.plus")
                        }
                        .buttonStyle(OutlineButtonStyle(compact: true))
                    }
                }
            }
        case .password:
            passwordControl
        default:
            HStack(spacing: 6) {
                input(TextField(spec.ph ?? "", text: textBinding).accessibilityLabel(fieldTitle))
                if !suggestions.isEmpty {
                    Menu {
                        if !value.textValue.isEmpty {
                            Button("清空（使用默认）") { onChange(.text("")) }
                            Divider()
                        }
                        ForEach(suggestions, id: \.self) { option in
                            Button {
                                onChange(.text(option))
                            } label: {
                                if value.textValue.trimmingCharacters(in: .whitespaces) == option {
                                    Label(option, systemImage: "checkmark")
                                } else {
                                    Text(option)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Theme.muted)
                            .frame(width: 28, height: 28)
                            .outlinedSurface(Theme.bg2, radius: Theme.radiusSm, border: Theme.borderStrong)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("从当前配置的模型/提供方中选择")
                    .accessibilityLabel("快速选择\(fieldTitle)")
                }
                if let pathPicker, pathPicker != .appendDirectoryLine {
                    Button {
                        pickPath(pathPicker)
                    } label: {
                        Image(systemName: pathPicker == .directory ? "folder" : "doc")
                    }
                    .buttonStyle(OutlineButtonStyle(compact: true))
                    .help(pathPicker == .directory ? "选择目录…" : "选择文件…")
                    .accessibilityLabel(pathPicker == .directory ? "选择目录" : "选择文件")
                }
            }
        }
    }

    private var quickChipBar: some View {
        let current = value.textValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return HStack(spacing: 6) {
            ForEach(quickChips, id: \.value) { chip in
                let selected = current == chip.value
                Button {
                    onChange(.text(selected ? "" : chip.value))
                } label: {
                    Text(chip.label)
                        .font(Theme.monoXs)
                        .foregroundStyle(selected ? Theme.primaryText : Theme.muted)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(selected ? Theme.selection : Theme.bg2, in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(selected ? Theme.primary.opacity(0.55) : Theme.borderSubtle)
                                .allowsHitTesting(false)
                        }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var multiSelectChipBar: some View {
        let selectedLines = value.textValue
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let selectedSet = Set(selectedLines)
        let knownSet = Set(multiSelectOptions.map(\.value))
        let extras = selectedLines.filter { !knownSet.contains($0) }
        return HStack(spacing: 6) {
            ForEach(multiSelectOptions, id: \.value) { option in
                let active = selectedSet.contains(option.value)
                Button {
                    var nextSet = selectedSet
                    if active {
                        nextSet.remove(option.value)
                    } else {
                        nextSet.insert(option.value)
                    }
                    let ordered = multiSelectOptions.map(\.value).filter { nextSet.contains($0) } + extras
                    onChange(.text(ordered.joined(separator: "\n")))
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: active ? "checkmark" : "plus")
                            .font(.system(size: 9, weight: .semibold))
                        Text(option.label)
                            .font(Theme.monoXs)
                    }
                    .foregroundStyle(active ? Theme.primaryText : Theme.muted)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(active ? Theme.selection : Theme.bg2, in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(active ? Theme.primary.opacity(0.6) : Theme.borderStrong)
                            .allowsHitTesting(false)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
            if !selectedLines.isEmpty {
                Button("默认") { onChange(.text("")) }
                    .buttonStyle(.borderless)
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.muted)
                    .help("清空并沿用适配器默认推理档位")
            }
        }
    }

    private var previewPillBar: some View {
        HStack(spacing: 6) {
            Text("已解析 \(previewPills.count) 个集合：")
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
            ForEach(previewPills.prefix(8), id: \.self) { name in
                StatusPill(title: name, foreground: Theme.infoText)
            }
            if previewPills.count > 8 {
                Text("+\(previewPills.count - 8)")
                    .font(Theme.monoXs)
                    .foregroundStyle(Theme.muted)
            }
        }
    }

    private func pickPath(_ mode: FieldPathPickerMode) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        switch mode {
        case .directory, .appendDirectoryLine:
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.prompt = "选择目录"
        case .file:
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            panel.prompt = "选择文件"
        }
        let existing = value.textValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if mode != .appendDirectoryLine, !existing.isEmpty {
            let expanded = (existing as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            panel.directoryURL = mode == .directory ? url : url.deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        switch mode {
        case .directory, .file:
            onChange(.text(selected.path))
        case .appendDirectoryLine:
            let existingLines = value.textValue
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if !existingLines.contains(selected.path) {
                let updated = (existingLines + [selected.path]).joined(separator: "\n")
                onChange(.text(updated))
            }
        }
    }

    private var fieldTitle: String {
        spec.label ?? spec.key
    }

    /// Masked secret field: the eye button fetches the plaintext on
    /// demand and swaps the editor for a selectable reveal (WebUI
    /// reveal button).
    private var passwordControl: some View {
        HStack(spacing: 6) {
            if let revealed {
                input(Text(revealed).textSelection(.enabled).lineLimit(1))
                GhostButton {
                    guard let revealed = self.revealed else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(revealed, forType: .string)
                    ToastCenter.shared.post("已复制密钥", info: true)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11))
                }
                .help("复制已保存的密钥")
                .accessibilityLabel("复制已保存的密钥")
            } else {
                input(SecureField(spec.ph ?? "", text: textBinding).accessibilityLabel(fieldTitle))
            }
            if onReveal != nil {
                GhostButton {
                    if revealed != nil || revealPending {
                        hideSecret()
                    } else {
                        revealPending = true
                        revealGeneration += 1
                        let generation = revealGeneration
                        let requestedValue = value
                        let requestedIdentity = secretIdentity
                        let reveal = onReveal
                        Task {
                            let secret = await reveal?()
                            guard generation == revealGeneration else { return }
                            revealPending = false
                            guard requestedValue == value, requestedIdentity == secretIdentity else {
                                return
                            }
                            revealedValue = requestedValue
                            revealedIdentity = requestedIdentity
                            revealedSecret = secret
                        }
                    }
                } label: {
                    Image(systemName: revealed == nil ? "eye" : "eye.slash")
                        .font(.system(size: 11))
                }
                .help(revealed == nil ? "查看已保存的密钥" : "隐藏")
                .accessibilityLabel(revealed == nil ? "查看已保存的密钥" : "隐藏密钥")
            }
        }
    }

    private func hideSecret() {
        revealGeneration += 1
        revealPending = false
        revealedSecret = nil
        revealedValue = nil
    }

    private func input(_ field: some View) -> some View {
        SettingsControlShell(invalid: invalid) {
            field
                .textFieldStyle(.plain)
        }
    }

    private func multiline(text: Binding<String>, rows: Int) -> some View {
        SettingsControlShell(invalid: invalid, externalFocused: multilineFocused) {
            ZStack(alignment: .topLeading) {
                if text.wrappedValue.isEmpty, let placeholder = spec.ph, !placeholder.isEmpty {
                    Text(placeholder)
                        .foregroundStyle(Theme.muted)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .allowsHitTesting(false)
                }
                SettingsPlainTextView(
                    text: text,
                    accessibilityLabel: fieldTitle,
                    onFocusChange: { multilineFocused = $0 },
                )
                .frame(height: CGFloat(rows) * 20 + 10)
            }
        }
    }

    private var textBinding: Binding<String> {
        Binding(
            get: { value.textValue },
            set: { onChange(.text($0)) },
        )
    }

    private var flagBinding: Binding<Bool> {
        Binding(
            get: { value.flagValue },
            set: { onChange(.flag($0)) },
        )
    }
}

/// Plain-text AppKit editor for multiline config fields: disables macOS smart quotes,
/// smart dashes, and text substitutions so YAML/env/prompt inputs are never silently mangled.
private struct SettingsPlainTextView: NSViewRepresentable {
    @Binding var text: String
    var accessibilityLabel: String
    var onFocusChange: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        textStorage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(textContainer)

        let textView = NSTextView(frame: .zero, textContainer: textContainer)
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textContainer.widthTracksTextView = true
        textContainer.lineFragmentPadding = 2
        textView.textContainerInset = NSSize(width: 2, height: 2)
        textView.font = .systemFont(ofSize: Theme.textMd)
        textView.textColor = Theme.AppKit.fg
        textView.insertionPointColor = Theme.AppKit.primary
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.delegate = context.coordinator
        textView.setAccessibilityLabel(accessibilityLabel)
        textView.string = text

        scrollView.documentView = textView
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = nsView.documentView as? NSTextView else { return }
        textView.textColor = Theme.AppKit.fg
        textView.insertionPointColor = Theme.AppKit.primary
        if textView.string != text, !textView.hasMarkedText() {
            textView.string = text
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: SettingsPlainTextView

        init(_ parent: SettingsPlainTextView) {
            self.parent = parent
        }

        func textDidBeginEditing(_: Notification) {
            parent.onFocusChange(true)
        }

        func textDidEndEditing(_: Notification) {
            parent.onFocusChange(false)
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView, !textView.hasMarkedText() else { return }
            if parent.text != textView.string {
                parent.text = textView.string
            }
        }
    }
}

// MARK: - Card chrome shared by the custom tabs

/// Shared settings field chrome; validation stays visible while editing.
struct SettingsControlShell<Content: View>: View {
    var invalid = false
    var externalFocused = false
    @ViewBuilder var content: Content
    @FocusState private var focused: Bool

    var body: some View {
        content
            .font(.system(size: Theme.textMd))
            .foregroundStyle(Theme.fg)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.fieldSurface, in: .rect(cornerRadius: Theme.radiusSm))
            .controlOutline(
                in: .rect(cornerRadius: Theme.radiusSm), focused: focused || externalFocused,
                border: invalid ? Theme.errorText : Theme.borderStrong,
                focusTint: invalid ? Theme.errorText : Theme.focusRing,
            )
            .focused($focused)
    }
}

/// Group fields under an in-flow heading so individual modules never stack inside another card.
struct SettingsSection<Content: View, Trailing: View>: View {
    let title: String
    @ViewBuilder var content: Content
    @ViewBuilder var trailing: Trailing

    init(_ title: String, @ViewBuilder content: () -> Content) where Trailing == EmptyView {
        self.title = title
        self.content = content()
        trailing = EmptyView()
    }

    init(
        _ title: String,
        @ViewBuilder content: () -> Content,
        @ViewBuilder trailing: () -> Trailing,
    ) {
        self.title = title
        self.content = content()
        self.trailing = trailing()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.moduleGap) {
            HStack(spacing: 8) {
                Text(title)
                    .font(Theme.sectionTitleFont)
                    .foregroundStyle(Theme.heading)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                trailing
            }
            Hairline(axis: .horizontal)
            VStack(alignment: .leading, spacing: Theme.moduleGap) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension View {
    func settingsCardSurface() -> some View {
        outlinedSurface(Theme.cardSurface, radius: Theme.radiusLg, border: Theme.borderSubtle)
    }
}

/// Collapsible summary and fields used by providers, models, and MCP servers.
struct SettingsCard<Header: View, Trailing: View, Content: View>: View {
    let isOpen: Bool
    var nested = false
    let onToggle: () -> Void
    @ViewBuilder var header: Header
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var headerHovered = false
    @FocusState private var headerFocused: Bool

    init(
        isOpen: Bool,
        nested: Bool = false,
        onToggle: @escaping () -> Void,
        @ViewBuilder header: () -> Header,
        @ViewBuilder content: () -> Content,
    ) where Trailing == EmptyView {
        self.isOpen = isOpen
        self.nested = nested
        self.onToggle = onToggle
        self.header = header()
        trailing = EmptyView()
        self.content = content()
    }

    init(
        isOpen: Bool,
        nested: Bool = false,
        onToggle: @escaping () -> Void,
        @ViewBuilder header: () -> Header,
        @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder content: () -> Content,
    ) {
        self.isOpen = isOpen
        self.nested = nested
        self.onToggle = onToggle
        self.header = header()
        self.trailing = trailing()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button(action: onToggle) {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(headerHovered ? Theme.fg : Theme.muted)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                            .animation(reduceMotion ? nil : Theme.springSnappy, value: isOpen)
                            .accessibilityHidden(true)
                        header
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: ControlDensity.inline.minHeight)
                    .controlOutline(in: .rect(cornerRadius: Theme.radiusSm), focused: headerFocused)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focused($headerFocused)
                .accessibilityValue(isOpen ? LoomCopy.expanded : LoomCopy.collapsed)
                trailing
            }
            .padding(.horizontal, nested ? 0 : Theme.moduleInset)
            .padding(.vertical, nested ? 6 : Theme.chromeInset)
            .onHover { headerHovered = $0 }

            if isOpen {
                if !nested {
                    Hairline(axis: .horizontal)
                        .padding(.horizontal, Theme.moduleInset)
                }
                VStack(alignment: .leading, spacing: Theme.moduleGap) {
                    content
                }
                .padding(.horizontal, nested ? 0 : Theme.moduleInset)
                .padding(.vertical, Theme.chromeInset)
            }
        }
        .background(nested ? .clear : Theme.cardSurface, in: .rect(cornerRadius: Theme.radiusLg))
        .overlay {
            if !nested {
                RoundedRectangle(cornerRadius: Theme.radiusLg)
                    .strokeBorder(Theme.borderSubtle)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) {
            if nested {
                Hairline(axis: .horizontal).allowsHitTesting(false)
            }
        }
    }
}

/// Muted metadata on module headers.
struct SettingsCardTag: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        StatusPill(title: text, foreground: Theme.muted)
    }
}

/// "+ 添加 xxx" secondary button (WebUI .btn-secondary.btn-sm.set-add).
struct SettingsAddButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: "plus")
        }
        .buttonStyle(OutlineButtonStyle(compact: true))
    }
}
