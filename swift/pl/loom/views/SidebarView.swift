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

import Network
import SwiftUI
import UniformTypeIdentifiers

/// Quick actions, a project-grouped session list, and secondary utilities.
/// Filtering expands matching groups; ⌘-click marks rows for batch actions.
struct SidebarView: View {
    @Bindable var list: SessionListStore
    @Binding var selection: String?
    let destination: Workspace?
    @Binding var appearance: LoomAppearance
    @Binding var searchFocusRequested: Bool
    let onNewSession: (Workspace?) -> Void
    let onDisconnect: () -> Void
    let onOpenSettings: () -> Void

    /// Collapse state, persisted as a JSON string through AppStorage —
    /// the canonical SwiftUI path (a @State + manual UserDefaults
    /// round-trip proved unreliable across relaunches).
    @AppStorage("loom.collapsedGroups") private var collapsedGroupsJSON = "[]"
    /// Batch selection (⌘-click toggles rows; the batch bar above the
    /// footer acts on the set). Sidebar-local: `selection` stays the
    /// single session shown in the main column.
    @State private var markedSessions: Set<String> = []
    /// Session filter (title / id substring), focused with ⌥⌘F.
    @State private var filter = ""
    @FocusState private var filterFocused: Bool
    @State private var newSessionHovered = false
    @FocusState private var newSessionFocused: Bool
    @State private var showsAddWorkspace = false
    @State private var addedWorkspace: Workspace?
    @State private var workspaceToReveal: String?
    @State private var batchBusy = false
    @State private var revealedWorkspaceId: String?
    /// Periodic clock reference so "刚刚" / "HH:mm" / "昨天" roll over automatically.
    @State private var dateReference = Date()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var filterQuery: String {
        filter.trimmingCharacters(in: .whitespaces)
    }

    private var filtering: Bool {
        !filterQuery.isEmpty
    }

    private func matchesFilter(_ session: SessionSummary) -> Bool {
        (session.title ?? "").localizedCaseInsensitiveContains(filterQuery)
            || session.id.localizedCaseInsensitiveContains(filterQuery)
    }

    /// The workspace's sessions, narrowed by the filter.
    private func visibleSessions(for workspaceId: String) -> [SessionSummary] {
        let sessions = list.sessions(for: workspaceId)
        guard filtering else { return sessions }
        return sessions.filter(matchesFilter)
    }

    private var collapsedGroups: Set<String> {
        (try? JSONDecoder().decode(Set<String>.self, from: Data(collapsedGroupsJSON.utf8))) ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                newSessionControl
                MiniSearchField(
                    placeholder: "搜索会话",
                    text: $filter,
                    width: nil,
                    prominent: true,
                    trailingHint: "⌥⌘F",
                    externalFocus: $filterFocused,
                )
            }
            .padding(.horizontal, Theme.chromeInset)
            .padding(.vertical, Theme.chromeInset)

            workspaceBar
                .padding(.horizontal, Theme.chromeInset)
                .frame(height: Theme.paneToolbarHeight)
                .overlay(alignment: .top) {
                    Hairline(axis: .horizontal).padding(.horizontal, Theme.chromeInset).allowsHitTesting(false)
                }
            sessionTree

            if !markedSessions.isEmpty {
                batchBar
            }

            footBar
        }
        .background(Theme.panelSurface)
        .task(id: searchFocusRequested) {
            guard searchFocusRequested else { return }
            filterFocused = true
            searchFocusRequested = false
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if !Task.isCancelled {
                    dateReference = Date()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            dateReference = Date()
        }
        .onExitCommand {
            if filterFocused {
                filter = ""
                filterFocused = false
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: markedSessions.isEmpty)
        // Prune marks for sessions that vanished (deleted elsewhere,
        // archived out of the listing); switching views clears them.
        .onChange(of: list.sessions.map(\.id)) { _, ids in
            markedSessions.formIntersection(ids)
        }
        .onChange(of: list.showArchived) { _, _ in
            markedSessions.removeAll()
            workspaceToReveal = nil
            revealedWorkspaceId = nil
        }
        .sheet(isPresented: $showsAddWorkspace, onDismiss: revealAddedWorkspace) {
            AddWorkspaceView(list: list) { addedWorkspace = $0 }
        }
    }

    // MARK: Delete confirmations (window-level dialog via ConfirmCenter)

    private func postConfirm(_ request: ConfirmRequest) {
        ConfirmCenter.shared.ask(request)
    }

    private func confirmDelete(_ target: SessionSummary) {
        // The backend cascades the delete to every sub-agent session the
        // target spawned; reflect that in the confirmation (the count is a
        // lower bound — pagination may not have loaded every child).
        let doomed = list.descendantIds(of: target.id)
        let childCount = doomed.count - 1
        postConfirm(ConfirmRequest(
            title: "删除此会话？",
            message: childCount > 0
                ? "将删除此会话及其历史记录，并一并删除至少 \(childCount) 个子代理会话及其历史记录。"
                : "此会话及其历史记录将被删除。",
            confirmTitle: "删除",
        ) {
            Task {
                await list.deleteSession(target.id) { liveDoomed in
                    if let selected = selection, liveDoomed.contains(selected) {
                        selection = nil
                        list.setActive(nil)
                    }
                    markedSessions.subtract(liveDoomed)
                }
            }
        })
    }

    private func confirmBatchDelete() {
        // Cascade awareness: children of marked sessions are deleted too,
        // even when not themselves marked.
        var extra = Set<String>()
        for id in markedSessions {
            extra.formUnion(list.descendantIds(of: id))
        }
        extra.subtract(markedSessions)
        postConfirm(ConfirmRequest(
            title: "删除选中的会话？",
            message: extra.isEmpty
                ? "选中的会话及其历史记录将被删除。"
                : "还会删除这些会话生成的至少 \(extra.count) 个未选中的子代理会话及其历史记录。",
            confirmTitle: "删除 \(markedSessions.count) 个会话",
        ) {
            Task { await batchDelete() }
        })
    }

    private func confirmDeleteWorkspace(_ target: Workspace) {
        postConfirm(ConfirmRequest(
            title: "删除此工作区及其全部会话？",
            message: "磁盘上的目录和文件不会被删除。",
            confirmTitle: "删除工作区",
        ) {
            var affectedSessionIds = Set(list.sessions(for: target.id).map(\.id))
            if let selection, list.workspaceId(forSession: selection) == target.id {
                affectedSessionIds.insert(selection)
            }
            Task {
                guard await list.deleteWorkspace(target.id) else { return }
                if let selected = selection, affectedSessionIds.contains(selected) {
                    selection = nil
                }
                markedSessions.subtract(affectedSessionIds)
            }
        })
    }

    // MARK: Navigation

    private var newSessionControl: some View {
        let workspaceName = destination?.name ?? LoomCopy.defaultWorkspace
        return HStack(spacing: 4) {
            newSessionButton
            if list.workspaces.count > 1 {
                WorkspaceCreationMenu(
                    list: list, title: workspaceName, excluding: destination?.id,
                    placement: .sidebar, onSelect: onNewSession,
                )
            } else {
                SidebarWorkspaceName(name: workspaceName)
                    .foregroundStyle(Theme.muted)
                    .padding(.horizontal, SidebarRowLayout.horizontalInset)
                    .help(workspaceName)
                    .accessibilityHidden(true)
            }
        }
    }

    private var workspaceBar: some View {
        HStack {
            // The archived view swaps the bar's title so the listing is
            // unmistakably the read-only history, not the live tree.
            Text(list.showArchived ? "已归档会话" : "工作区")
                .font(Theme.sectionLabelFont)
                .foregroundStyle(Theme.muted)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if !list.showArchived {
                GhostButton(.inline) {
                    workspaceToReveal = nil
                    revealedWorkspaceId = nil
                    showsAddWorkspace = true
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .help("添加工作区…")
                .accessibilityLabel("添加工作区")
            }
        }
    }

    private var newSessionButton: some View {
        Button {
            onNewSession(destination)
        } label: {
            HStack(spacing: SidebarRowLayout.labelSpacing) {
                Group {
                    if list.isCreatingSession {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: Theme.textSm, weight: .medium))
                    }
                }
                .frame(width: SidebarRowLayout.iconWidth, height: SidebarRowLayout.iconWidth)
                .accessibilityHidden(true)

                Text(LoomCopy.newSession)
                    .font(Theme.navigationTitleFont)
                    .lineLimit(1)
            }
            .foregroundStyle(Theme.heading)
            .padding(.horizontal, SidebarRowLayout.horizontalInset)
            .frame(maxWidth: .infinity, minHeight: SidebarRowLayout.minHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverFillButtonStyle(
            hovered: !list.isCreatingSession && (newSessionHovered || newSessionFocused),
            idleBackground: .clear,
            hoverBackground: Theme.bg2,
            cornerRadius: Theme.radiusSm,
        ))
        .controlOutline(in: .rect(cornerRadius: Theme.radiusSm), focused: newSessionFocused)
        .focused($newSessionFocused)
        .onHover { newSessionHovered = $0 }
        .disabled(list.isCreatingSession)
        .help(LoomCopy.newSessionHint(in: destination?.name))
        .accessibilityLabel(list.isCreatingSession ? LoomCopy.creatingSession : LoomCopy.newSession)
        .accessibilityValue(destination?.name ?? LoomCopy.defaultWorkspace)
    }

    // MARK: Session tree (.ws-group / .ws-node / .ws-sessions)

    private var sessionTree: some View {
        let collapsed = collapsedGroups
        let loading = list.isLoading && (list.showArchived != list.sessionsAreArchived || list.sessions.isEmpty)
        let showsGroups = !loading && list.showArchived == list.sessionsAreArchived
        let workspaces = showsGroups ? visibleWorkspaces : []
        let orphans = showsGroups ? orphanGroups : []
        // Use the unfiltered listing so a query doesn't move the current workspace marker.
        let currentWorkspaceId = selection.flatMap { id in
            list.sessions.first { $0.id == id }?.workspaceId
        }
        let revealId = workspaceToReveal.flatMap { id in
            workspaces.contains { $0.id == id } ? id : nil
        }
        return ScrollViewReader { proxy in
            ScrollView {
                // WorkspaceGroup owns its bottom spacing, even while collapsed.
                LazyVStack(spacing: 0) {
                    if let error = list.loadError {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .font(.system(size: Theme.textXs))
                                .foregroundStyle(Theme.errorText)
                            if !showsGroups {
                                CompactActionButton(title: "重试", systemImage: "arrow.clockwise") {
                                    Task { await list.loadSessions() }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                    }
                    if loading {
                        ProgressView(LoomCopy.loadingSessions)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 20)
                    } else if showsGroups {
                        ForEach(workspaces) { workspace in
                            workspaceGroup(
                                for: workspace, sessions: visibleSessions(for: workspace.id), collapsed: collapsed,
                                isCurrentWorkspace: workspace.id == currentWorkspaceId,
                            )
                        }
                        ForEach(orphans, id: \.id) { group in
                            orphanGroup(group, collapsed: collapsed, isCurrentWorkspace: group.id == currentWorkspaceId)
                        }
                        if filtering || list.showArchived, workspaces.isEmpty, orphans.isEmpty {
                            Text(filtering ? "没有匹配的会话" : "暂无已归档会话")
                                .font(.system(size: Theme.textXs))
                                .foregroundStyle(Theme.muted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 2)
                .padding(.bottom, 8)
            }
            .scrollIndicators(.never)
            .task(id: revealId) {
                guard let id = revealId else { return }
                await Task.yield()
                guard !Task.isCancelled, workspaceToReveal == id else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                    proxy.scrollTo(id, anchor: .top)
                }
                workspaceToReveal = nil
                revealedWorkspaceId = id
            }
            .task(id: revealedWorkspaceId) {
                guard let id = revealedWorkspaceId else { return }
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, revealedWorkspaceId == id else { return }
                revealedWorkspaceId = nil
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var visibleWorkspaces: [Workspace] {
        guard filtering || list.showArchived else { return list.workspaces }
        return list.workspaces.filter { workspace in
            workspace.id == workspaceToReveal || workspace.id == revealedWorkspaceId
                || !visibleSessions(for: workspace.id).isEmpty
        }
    }

    private func revealAddedWorkspace() {
        guard let workspace = addedWorkspace else { return }
        addedWorkspace = nil
        // Show the target briefly even under a session filter, without clearing the query.
        workspaceToReveal = workspace.id
        ToastCenter.shared.post("工作区「\(workspace.name)」已就绪", info: true)
    }

    /// A registered workspace's group (broken out of the tree builder —
    /// the full call-site expression blew the type-checker's budget).
    private func workspaceGroup(
        for workspace: Workspace,
        sessions: [SessionSummary],
        collapsed: Set<String>,
        isCurrentWorkspace: Bool,
    ) -> some View {
        WorkspaceGroup(
            name: workspace.name,
            sessions: sessions,
            selection: $selection,
            // Filtering force-expands: collapsed groups would swallow
            // their own matches.
            isCollapsed: collapsed.contains(workspace.id) && !filtering,
            isCurrentWorkspace: isCurrentWorkspace,
            onToggle: { toggleGroup(workspace.id) },
            onNewSession: { onNewSession(workspace) },
            isCreatingSession: list.isCreatingSession,
            // The default workspace is deletable too: the server
            // re-pins the default to the newest remaining workspace.
            onDeleteWorkspace: { confirmDeleteWorkspace(workspace) },
            archivedView: list.showArchived,
            isRevealed: revealedWorkspaceId == workspace.id,
            emptyMessage: filtering ? "没有匹配的会话" : LoomCopy.noSessions,
            onArchiveSession: archiveOrUnarchive,
            onDeleteSession: { confirmDelete($0) },
            marked: markedSessions,
            onToggleMark: toggleMark,
            onMarkAll: { mark in markAll(sessions, mark) },
            onClearMarks: { markedSessions.removeAll() },
            now: dateReference,
        )
    }

    private func orphanGroup(
        _ group: (id: String, sessions: [SessionSummary]),
        collapsed: Set<String>,
        isCurrentWorkspace: Bool,
    ) -> some View {
        WorkspaceGroup(
            name: "已删除的工作区",
            sessions: group.sessions,
            selection: $selection,
            isCollapsed: collapsed.contains(group.id) && !filtering,
            isCurrentWorkspace: isCurrentWorkspace,
            onToggle: { toggleGroup(group.id) },
            onNewSession: nil,
            onDeleteWorkspace: nil,
            archivedView: list.showArchived,
            onArchiveSession: archiveOrUnarchive,
            onDeleteSession: { confirmDelete($0) },
            marked: markedSessions,
            onToggleMark: toggleMark,
            onMarkAll: { mark in markAll(group.sessions, mark) },
            onClearMarks: { markedSessions.removeAll() },
            now: dateReference,
        )
    }

    /// Sessions whose workspace id is not in the registry (including empty/nil),
    /// bucketed by that id (the bucket order follows first appearance).
    private var orphanGroups: [(id: String, sessions: [SessionSummary])] {
        let known = Set(list.workspaces.map(\.id))
        var order: [String] = []
        var buckets: [String: [SessionSummary]] = [:]
        for session in list.sessions {
            let key = session.workspaceId ?? ""
            guard !known.contains(key) else { continue }
            if filtering, !matchesFilter(session) {
                continue
            }
            if buckets[key] == nil {
                order.append(key)
            }
            buckets[key, default: []].append(session)
        }
        return order.map { (id: $0, sessions: buckets[$0] ?? []) }
    }

    private func toggleGroup(_ id: String) {
        var groups = collapsedGroups
        if groups.contains(id) {
            groups.remove(id)
        } else {
            groups.insert(id)
        }
        collapsedGroupsJSON = String(
            decoding: (try? JSONEncoder().encode(groups)) ?? Data("[]".utf8),
            as: UTF8.self,
        )
    }

    // MARK: Batch selection

    private func toggleMark(_ session: SessionSummary) {
        if markedSessions.contains(session.id) {
            markedSessions.remove(session.id)
        } else {
            markedSessions.insert(session.id)
        }
    }

    private func markAll(_ sessions: [SessionSummary], _ mark: Bool) {
        let ids = sessions.map(\.id)
        if mark {
            markedSessions.formUnion(ids)
        } else {
            markedSessions.subtract(ids)
        }
    }

    private func batchArchive() async {
        guard !batchBusy else { return }
        batchBusy = true
        defer { batchBusy = false }
        let ids = Array(markedSessions)
        let archived = list.sessionsAreArchived
        var anyChanged = false
        var failedCount = 0
        for id in ids {
            let changed = archived
                ? await list.unarchiveSession(id, reload: false)
                : await list.archiveSession(id, reload: false)
            if changed {
                anyChanged = true
                markedSessions.remove(id)
                if selection == id {
                    selection = nil
                    list.setActive(nil)
                }
            } else {
                failedCount += 1
            }
        }
        if anyChanged {
            await list.loadSessions()
        }
        if failedCount > 0 {
            ToastCenter.shared.post("有 \(failedCount) 个会话\(archived ? "取消归档" : "归档")失败。")
        }
    }

    private func batchDelete() async {
        guard !batchBusy else { return }
        batchBusy = true
        defer { batchBusy = false }
        var remaining = Set(markedSessions)
        var anyDeleted = false
        var failedCount = 0
        for id in Array(markedSessions) {
            // An earlier delete in this loop may already have cascaded
            // over this session.
            guard remaining.contains(id) else { continue }
            let deleted = await list.deleteSession(id, reload: false) { doomed in
                if let selected = selection, doomed.contains(selected) {
                    selection = nil
                    list.setActive(nil)
                }
                remaining.subtract(doomed)
                markedSessions.subtract(doomed)
            }
            if deleted {
                anyDeleted = true
            } else {
                failedCount += 1
            }
        }
        if anyDeleted {
            await list.loadSessions()
        }
        if failedCount > 0 {
            ToastCenter.shared.post("有 \(failedCount) 个会话删除失败。")
        }
    }

    /// Row archive action: archives in the active view, unarchives in
    /// the archived (read-only history) view.
    private func archiveOrUnarchive(_ session: SessionSummary) {
        let archived = list.sessionsAreArchived
        Task { await changeArchiveState(session.id, unarchive: archived) }
    }

    private func changeArchiveState(_ id: String, unarchive: Bool) async {
        let changed = if unarchive {
            await list.unarchiveSession(id)
        } else {
            await list.archiveSession(id)
        }
        if changed, selection == id {
            selection = nil
        }
    }

    // MARK: Sidebar utilities

    private var footBar: some View {
        HStack(spacing: 3) {
            GhostButton(font: .system(size: Theme.textSm), minHeight: 30) {
                Task { await list.toggleArchivedView() }
            } label: {
                Label(list.showArchived ? "返回会话" : "归档记录", systemImage: list.showArchived ? "arrow.left" : "archivebox")
                    .foregroundStyle(list.showArchived ? Theme.primaryText : Theme.hint)
            }
            .help(list.showArchived ? "返回会话列表" : "查看已归档会话")

            Spacer(minLength: 0)

            GhostButton(action: onOpenSettings) {
                Image(systemName: "gearshape")
            }
            .help("设置（⌘,）")
            .accessibilityLabel("设置")

            ToolbarOverflowMenu(title: "更多应用操作") {
                Button("刷新工作区和会话", systemImage: "arrow.clockwise") {
                    Task {
                        await list.loadWorkspaces()
                        await list.loadSessions()
                    }
                }
                .disabled(list.isLoading)
                Picker("外观", selection: $appearance) {
                    ForEach(LoomAppearance.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                Divider()
                Button("断开连接", systemImage: "network.slash", action: onDisconnect)
            }
            .menuOrder(.fixed)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .overlay(alignment: .top) { Hairline(axis: .horizontal) }
    }

    // MARK: Batch bar (visible while marks exist)

    /// Pinned above the footer whenever sessions are marked: count +
    /// archive/delete/clear for the batch.
    private var batchBar: some View {
        HStack(spacing: 10) {
            Text("已选 \(markedSessions.count) 个")
                .font(.system(size: Theme.textXs, weight: .medium))
                .foregroundStyle(Theme.fg)

            Spacer()

            Button(list.showArchived ? "取消归档" : "归档") {
                Task { await batchArchive() }
            }
            .buttonStyle(BatchActionStyle())
            .disabled(batchBusy)

            Button("删除") { confirmBatchDelete() }
                .buttonStyle(BatchActionStyle(danger: true))
                .disabled(batchBusy)

            GhostButton(.inline) { markedSessions.removeAll() } label: {
                Image(systemName: "xmark")
            }
            .disabled(batchBusy)
            .help("清除选择")
            .accessibilityLabel("清除选择")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Theme.bg2)
        .overlay(alignment: .top) {
            Hairline(axis: .horizontal)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

// MARK: - Add workspace

struct WorkspaceRegistrationDraft: Equatable {
    var rootPath = ""
    private var customName: String?

    var trimmedRootPath: String {
        rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Validate the path's shape only; existence and symlinks are server-owned.
    var pathError: String? {
        let path = trimmedRootPath
        guard !path.isEmpty else { return nil }
        guard path.hasPrefix("/") else { return "请填写以 / 开头的绝对路径。" }
        // The server cleans `..` before resolving symlinks, which can select
        // a different directory than the one the user intended.
        if path.split(separator: "/").contains("..") {
            return "请填写不含 .. 的实际目录路径。"
        }
        return nil
    }

    var canRegister: Bool {
        !trimmedRootPath.isEmpty && pathError == nil
    }

    var suggestedName: String {
        guard canRegister else { return "" }
        return trimmedRootPath.split(separator: "/").last { $0 != "." }.map(String.init) ?? "/"
    }

    mutating func resetCustomName() {
        customName = nil
    }

    var displayName: String {
        get { customName ?? suggestedName }
        set { customName = newValue }
    }

    var registrationName: String {
        let name = customName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? suggestedName : name
    }

    /// Only offer Finder for a loopback endpoint. A loopback endpoint may
    /// still be a tunnel, so the sheet also offers direct server path entry.
    static func offersLocalPicker(for endpoint: URL) -> Bool {
        guard let host = endpoint.host(percentEncoded: false)?.lowercased() else { return false }
        if host == "localhost" || host == "localhost." {
            return true
        }
        let address = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if let ipv4 = IPv4Address(address) {
            return ipv4.rawValue.first == 127
        }
        guard let ipv6 = IPv6Address(address) else { return false }
        return ipv6.isLoopback || (ipv6.isIPv4Mapped && ipv6.asIPv4?.rawValue.first == 127)
    }
}

private struct AddWorkspaceView: View {
    let list: SessionListStore
    let onAdded: (Workspace) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: Field?
    @State private var browsesThisMac: Bool?
    @State private var choosesFolder = false
    @State private var localDraft = WorkspaceRegistrationDraft()
    @State private var serverDraft = WorkspaceRegistrationDraft()
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    private enum Field: Hashable { case chooseFolder, path, name }

    private var offersLocalPicker: Bool {
        WorkspaceRegistrationDraft.offersLocalPicker(for: list.api.baseURL)
    }

    private var usesServerPath: Bool {
        !offersLocalPicker || !(browsesThisMac ?? list.prefersLocalWorkspacePicker)
    }

    private var draft: Binding<WorkspaceRegistrationDraft> {
        usesServerPath ? $serverDraft : $localDraft
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("添加工作区")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Theme.heading)
                    .accessibilityAddTraits(.isHeader)
                Text("关联已有目录，不会创建或复制文件夹。")
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.muted)
            }

            VStack(alignment: .leading, spacing: 14) {
                directoryField

                VStack(alignment: .leading, spacing: 6) {
                    fieldLabel("显示名称")
                    let suggestion = draft.wrappedValue.suggestedName
                    textField(
                        "显示名称", prompt: suggestion.isEmpty ? "默认使用目录名" : suggestion,
                        text: draft.displayName, field: .name,
                    )
                }
            }
            .disabled(isSubmitting)

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.errorText)
                    .lineLimit(4)
                    .textSelection(.enabled)
                    .help(errorMessage)
            }

            footer
        }
        .padding(24)
        .frame(width: 480)
        .background(Theme.cardSurface)
        .presentationBackground(Theme.cardSurface)
        .interactiveDismissDisabled(isSubmitting)
        .defaultFocus($focusedField, usesServerPath ? .path : .chooseFolder)
        .fileImporter(isPresented: $choosesFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case let .success(url):
                // Only reset a custom display name when switching away from an already-picked folder.
                if !localDraft.rootPath.isEmpty, localDraft.rootPath != url.path {
                    localDraft.resetCustomName()
                }
                localDraft.rootPath = url.path
                errorMessage = nil
                focusedField = .name
            case let .failure(error):
                errorMessage = "无法选择文件夹：\(error.localizedDescription)"
            }
        }
        .onChange(of: draft.wrappedValue) { _, _ in errorMessage = nil }
    }

    private var directoryField: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                fieldLabel(usesServerPath ? "服务器上的目录" : "此 Mac 上的目录")
                if offersLocalPicker {
                    Spacer()
                    Button(usesServerPath ? "改用本机文件夹" : "输入服务器路径") {
                        let browse = usesServerPath
                        browsesThisMac = browse
                        errorMessage = nil
                        focusedField = browse ? .chooseFolder : .path
                    }
                    .buttonStyle(.link)
                    .font(.system(size: Theme.textSm))
                    .tint(Theme.primaryText)
                    .help(usesServerPath ? "仅在 loom serve 运行于此 Mac 时使用本机文件夹" : "使用服务器上的绝对路径")
                }
            }
            if usesServerPath {
                textField("服务器上的目录", prompt: "/path/to/project", text: $serverDraft.rootPath, field: .path)
                let host = list.api.baseURL.host(percentEncoded: false) ?? "当前服务器"
                let hint = offersLocalPicker
                    ? "请填写运行 loom serve 的机器上的绝对路径。"
                    : "请填写 \(host) 上的绝对路径。"
                Text(serverDraft.pathError ?? hint)
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(serverDraft.pathError == nil ? Theme.muted : Theme.errorText)
            } else {
                localDirectoryRow
                if !list.prefersLocalWorkspacePicker {
                    Text("仅当 loom serve 运行在此 Mac 上时使用本机文件夹。")
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                }
            }
        }
    }

    private var localDirectoryRow: some View {
        let path = localDraft.rootPath
        return HStack(spacing: 8) {
            Image(systemName: "folder")
                .foregroundStyle(Theme.muted)
                .accessibilityHidden(true)
            Text(path.isEmpty ? "尚未选择文件夹" : path)
                .font(path.isEmpty ? .system(size: Theme.textSm) : Theme.monoSm)
                .foregroundStyle(path.isEmpty ? Theme.muted : Theme.fg)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(path)
            Button(path.isEmpty ? "选择文件夹…" : "更改…") { choosesFolder = true }
                .buttonStyle(OutlineButtonStyle())
                .fixedSize()
                .keyboardShortcut(path.isEmpty ? .defaultAction : nil)
                .focused($focusedField, equals: .chooseFolder)
                .accessibilityLabel(path.isEmpty ? "选择本机文件夹" : "更改本机文件夹")
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .frame(minHeight: 34)
        .background(Theme.fieldSurface, in: .rect(cornerRadius: Theme.radiusSm))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusSm)
                .strokeBorder(Theme.borderStrong)
                .allowsHitTesting(false)
        }
    }

    private func fieldLabel(_ label: String) -> some View {
        Text(label)
            .font(.system(size: Theme.textSm, weight: .medium))
            .foregroundStyle(Theme.fg)
    }

    private func textField(_ label: String, prompt: String, text: Binding<String>, field: Field) -> some View {
        TextField(label, text: text, prompt: Text(prompt).foregroundStyle(Theme.muted))
            .textFieldStyle(.plain)
            .font(field == .path ? Theme.monoSm : .system(size: Theme.textMd))
            .foregroundStyle(Theme.fg)
            .autocorrectionDisabled(field == .path)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(Theme.fieldSurface, in: .rect(cornerRadius: Theme.radiusSm))
            .controlOutline(in: .rect(cornerRadius: Theme.radiusSm), focused: focusedField == field, border: Theme.borderStrong)
            .focused($focusedField, equals: field)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Spacer()
            Button("取消") { dismiss() }
                .buttonStyle(OutlineButtonStyle())
                .keyboardShortcut(.cancelAction)
                .disabled(isSubmitting)
            Button(action: submit) {
                HStack(spacing: 6) {
                    if isSubmitting {
                        ProgressView().controlSize(.mini).tint(Theme.onAccent).accessibilityHidden(true)
                    }
                    Text(isSubmitting ? "正在添加…" : "添加工作区")
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .keyboardShortcut(draft.wrappedValue.canRegister ? .defaultAction : nil)
            .disabled(isSubmitting || choosesFolder || !draft.wrappedValue.canRegister)
        }
    }

    private func submit() {
        let input = draft.wrappedValue
        guard !isSubmitting, !choosesFolder, input.canRegister else { return }
        isSubmitting = true
        errorMessage = nil
        Task {
            defer { isSubmitting = false }
            do {
                guard let workspace = try await list.addWorkspace(
                    rootPath: input.trimmedRootPath, name: input.registrationName,
                ) else { return }
                onAdded(workspace)
                dismiss()
            } catch {
                errorMessage = "无法添加工作区：\(error.localizedDescription)"
            }
        }
    }
}

/// Opens a new session in another workspace without changing the default.
struct WorkspaceCreationMenu: View {
    enum Placement { case standalone, sidebar }

    let list: SessionListStore
    let title: String
    var excluding: String?
    var placement: Placement = .standalone
    let onSelect: (Workspace) -> Void

    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        let inSidebar = placement == .sidebar
        let highlighted = inSidebar && !list.isCreatingSession && (hovered || focused)
        let hint = inSidebar ? "在其他工作区新建会话" : title
        let shape = RoundedRectangle(cornerRadius: Theme.radiusSm)
        Menu {
            ForEach(list.workspaces.filter { $0.id != excluding }) { workspace in
                Button(workspace.name + (workspace.isDefault == true ? "（默认）" : "")) {
                    onSelect(workspace)
                }
            }
        } label: {
            HStack(spacing: 5) {
                if inSidebar {
                    SidebarWorkspaceName(name: title)
                } else {
                    Text(title).font(.system(size: Theme.textSm))
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(highlighted ? Theme.fg : Theme.muted)
            .padding(.horizontal, inSidebar ? SidebarRowLayout.horizontalInset : 0)
            .frame(minWidth: 22, minHeight: inSidebar ? SidebarRowLayout.minHeight : 26)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .background(highlighted ? Theme.bg2 : .clear, in: shape)
        .controlOutline(in: shape, focused: inSidebar && focused)
        .focused($focused)
        .onHover { hovered = $0 }
        .disabled(list.isCreatingSession)
        .help(hint)
        .accessibilityLabel(inSidebar ? "\(title)，\(hint)" : title)
    }
}

private struct SidebarWorkspaceName: View {
    let name: String

    var body: some View {
        Text(name)
            .font(.system(size: Theme.textXs))
            .lineLimit(1)
            .truncationMode(.middle)
            // Leave room for the primary action even at the minimum sidebar width.
            .frame(maxWidth: 68, alignment: .trailing)
    }
}

/// Stateless fill-on-hover + dim-on-press style for sidebar buttons.
private struct HoverFillButtonStyle: ButtonStyle {
    let hovered: Bool
    let idleBackground: Color
    let hoverBackground: Color
    let cornerRadius: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                (hovered || configuration.isPressed) ? hoverBackground : idleBackground,
                in: RoundedRectangle(cornerRadius: cornerRadius),
            )
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// The batch bar's text actions: xs medium, primary (danger = error),
/// dimmed on press.
private struct BatchActionStyle: ButtonStyle {
    var danger = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: Theme.textXs, weight: .medium))
            .foregroundStyle(danger ? Theme.errorText : Theme.primaryText)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

// MARK: - Workspace group (.ws-group)

/// Workspace names and top-level sessions share one text column.
private enum SidebarRowLayout {
    static let horizontalInset: CGFloat = 6
    static let iconWidth: CGFloat = 16
    static let labelSpacing: CGFloat = 6
    static let disclosureWidth: CGFloat = 26
    static let titleInset = horizontalInset + disclosureWidth + labelSpacing
    static let minHeight: CGFloat = 30
    static let actionSize: CGFloat = 24
    static let actionSpacing: CGFloat = 2
}

struct WorkspaceGroup: View {
    let name: String
    let sessions: [SessionSummary]
    @Binding var selection: String?
    let isCollapsed: Bool
    let isCurrentWorkspace: Bool
    let onToggle: () -> Void
    let onNewSession: (() -> Void)?
    var isCreatingSession = false
    let onDeleteWorkspace: (() -> Void)?
    /// Read-only history listing: group actions hide, row archive
    /// becomes unarchive (WebUI archivedView).
    var archivedView = false
    var isRevealed = false
    var emptyMessage = LoomCopy.noSessions
    let onArchiveSession: (SessionSummary) -> Void
    let onDeleteSession: (SessionSummary) -> Void
    /// Batch selection: the marked set, ⌘-click toggler, group-level
    /// mark-all, and the plain-click mark reset.
    let marked: Set<String>
    let onToggleMark: (SessionSummary) -> Void
    let onMarkAll: (Bool) -> Void
    let onClearMarks: () -> Void
    var now: Date = .now

    @State private var headerHovered = false
    @State private var newSessionHovered = false
    @FocusState private var focusedControl: HeaderControl?
    @AccessibilityFocusState private var accessibilityFocusedControl: HeaderControl?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum HeaderControl: Hashable { case disclosure, more, newSession }

    private var hasMoreActions: Bool {
        !archivedView && (onDeleteWorkspace != nil || !sessions.isEmpty)
    }

    private var actionRailWidth: CGFloat {
        guard !archivedView, onNewSession != nil else {
            return hasMoreActions ? SidebarRowLayout.actionSize : 0
        }
        return hasMoreActions
            ? 2 * SidebarRowLayout.actionSize + SidebarRowLayout.actionSpacing
            : SidebarRowLayout.actionSize
    }

    private var showsCount: Bool {
        isCollapsed && !sessions.isEmpty && (!headerEngaged || actionRailWidth == 0)
    }

    private var highlightsHeader: Bool {
        // A collapsed group stands in for its hidden selected session.
        isCollapsed && isCurrentWorkspace
    }

    private var groupAccessibilityLabel: String {
        "\(name)，共 \(sessions.count) 个会话"
    }

    private var groupAccessibilityValue: String {
        let expansion = isCollapsed ? LoomCopy.collapsed : LoomCopy.expanded
        return isCurrentWorkspace ? "\(expansion)，当前会话所在工作区" : expansion
    }

    /// In-group hierarchy (WebUI orderedItems): sub-agent sessions
    /// render indented immediately under their parent; a session whose
    /// parent is outside the group falls back to top level.
    private var orderedItems: [(session: SessionSummary, isChild: Bool)] {
        let allIds = Set(sessions.map(\.id))
        var childrenOf: [String: [SessionSummary]] = [:]
        var tops: [SessionSummary] = []
        for session in sessions {
            if let parent = session.parentSessionId, allIds.contains(parent) {
                childrenOf[parent, default: []].append(session)
            } else {
                tops.append(session)
            }
        }
        var items: [(session: SessionSummary, isChild: Bool)] = []
        var visited: Set<String> = []
        func visit(_ session: SessionSummary, isChild: Bool) {
            guard visited.insert(session.id).inserted else { return }
            items.append((session: session, isChild: isChild))
            for child in childrenOf[session.id] ?? [] {
                visit(child, isChild: true)
            }
        }
        for top in tops {
            visit(top, isChild: false)
        }
        for session in sessions where !visited.contains(session.id) {
            visit(session, isChild: false)
        }
        return items
    }

    var body: some View {
        VStack(spacing: 2) {
            groupHeader

            if !isCollapsed {
                if sessions.isEmpty {
                    Text(emptyMessage)
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, SidebarRowLayout.titleInset)
                        .padding(.trailing, SidebarRowLayout.horizontalInset)
                        .padding(.vertical, 4)
                } else {
                    ForEach(orderedItems, id: \.session.id) { item in
                        SessionRow(
                            session: item.session,
                            isActive: selection == item.session.id,
                            isMarked: marked.contains(item.session.id),
                            isChild: item.isChild,
                            archivedView: archivedView,
                            onArchive: { onArchiveSession(item.session) },
                            onDelete: { onDeleteSession(item.session) },
                            onToggleMark: { onToggleMark(item.session) },
                            onSelect: {
                                selection = item.session.id
                                onClearMarks()
                            },
                            now: now,
                        )
                    }
                }
            }
        }
        .padding(.bottom, Theme.moduleGap)
    }

    /// The count and hover actions occupy the same trailing space.
    private var groupHeader: some View {
        ZStack(alignment: .trailing) {
            headerButton

            if !archivedView {
                headerActions
                    .padding(.trailing, SidebarRowLayout.horizontalInset)
                    // The native Menu can ignore opacity on the hosted label.
                    .opacity(headerEngaged ? 1 : 0)
                    .allowsHitTesting(headerEngaged)
            }
        }
        .background(
            highlightsHeader ? Theme.selection : (headerEngaged ? Theme.bg2 : .clear),
            in: RoundedRectangle(cornerRadius: Theme.radiusMd),
        )
        .controlOutline(
            in: .rect(cornerRadius: Theme.radiusMd), focused: focusedControl == .disclosure,
            border: isRevealed ? Theme.focusRing : (highlightsHeader ? Theme.borderStrong : nil),
        )
        .contentShape(Rectangle())
        .onHover { headerHovered = $0 }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isCollapsed)
    }

    private var headerButton: some View {
        Button(action: onToggle) {
            headerLabel
                .padding(.horizontal, SidebarRowLayout.horizontalInset)
                .frame(minHeight: SidebarRowLayout.minHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focusedControl, equals: .disclosure)
        .accessibilityFocused($accessibilityFocusedControl, equals: .disclosure)
        .accessibilityLabel(groupAccessibilityLabel)
        .accessibilityValue(groupAccessibilityValue)
        .accessibilityHint(isCollapsed ? "展开工作区" : "收起工作区")
        .help(name)
        .accessibilityAction(named: "全选会话") { onMarkAll(true) }
        .accessibilityAction(named: "取消全选") { onMarkAll(false) }
        .contextMenu { groupMenuActions }
    }

    @ViewBuilder
    private var groupMenuActions: some View {
        if !archivedView {
            if !sessions.isEmpty {
                Button("全选会话") { onMarkAll(true) }
                Button("取消全选") { onMarkAll(false) }
            }
            if let onDeleteWorkspace {
                if !sessions.isEmpty {
                    Divider()
                }
                Button("删除工作区…", role: .destructive, action: onDeleteWorkspace)
            }
        }
    }

    private var headerActions: some View {
        HStack(spacing: SidebarRowLayout.actionSpacing) {
            if hasMoreActions {
                moreButton
            }
            if let onNewSession {
                newSessionButton(onNewSession)
            }
        }
    }

    private var moreButton: some View {
        Menu {
            groupMenuActions
        } label: {
            SidebarActionGlyph(systemName: "ellipsis", focused: focusedControl == .more)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .menuOrder(.fixed)
        .controlSize(.small)
        .fixedSize()
        .focused($focusedControl, equals: .more)
        .accessibilityFocused($accessibilityFocusedControl, equals: .more)
        .help("更多工作区操作")
        .accessibilityLabel("工作区「\(name)」的更多操作")
    }

    private func newSessionButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            SidebarActionGlyph(
                systemName: "square.and.pencil",
                font: .system(size: 13, weight: .medium),
                focused: focusedControl == .newSession,
            )
        }
        .buttonStyle(HoverFillButtonStyle(
            hovered: newSessionHovered && !isCreatingSession,
            idleBackground: .clear,
            hoverBackground: Theme.controlHighlight,
            cornerRadius: Theme.radiusSm,
        ))
        .opacity(isCreatingSession ? 0.45 : 1)
        .onHover { newSessionHovered = $0 }
        .help("在「\(name)」新建会话")
        .accessibilityLabel("在「\(name)」新建会话")
        .disabled(isCreatingSession)
        .focused($focusedControl, equals: .newSession)
        .accessibilityFocused($accessibilityFocusedControl, equals: .newSession)
    }

    private var headerEngaged: Bool {
        headerHovered || focusedControl != nil || accessibilityFocusedControl != nil
    }

    private var disclosureIcon: some View {
        HStack(spacing: 3) {
            Image(systemName: "chevron.right")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(headerEngaged ? Theme.fg : Theme.muted)
                .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                .frame(width: 7)
            WorkspaceFolderGlyph(
                isOpen: !isCollapsed,
                tint: isCurrentWorkspace ? Theme.heading : Theme.muted,
            )
        }
        .frame(width: SidebarRowLayout.disclosureWidth)
        .accessibilityHidden(true)
    }

    private var headerLabel: some View {
        HStack(spacing: SidebarRowLayout.labelSpacing) {
            disclosureIcon

            Text(name)
                .font(Theme.navigationTitleFont)
                .foregroundStyle(highlightsHeader ? Theme.heading : Theme.fg)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            if headerEngaged, actionRailWidth > 0 {
                Color.clear
                    .frame(width: actionRailWidth, height: 1)
                    .padding(.trailing, SidebarRowLayout.horizontalInset)
                    .accessibilityHidden(true)
            } else if showsCount {
                Text(sessions.count, format: .number)
                    .font(.system(size: Theme.textXs).monospacedDigit())
                    .foregroundStyle(Theme.muted)
                    .fixedSize()
                    .padding(.trailing, SidebarRowLayout.horizontalInset)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// The open folder uses a separate front flap; the overall 16 pt slot never moves.
private struct WorkspaceFolderGlyph: View {
    let isOpen: Bool
    let tint: Color

    var body: some View {
        let stroke = StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round)
        ZStack {
            outline.stroke(tint, style: stroke)
            if isOpen {
                Self.flap.fill(tint.opacity(0.16))
                Self.flap.stroke(tint, style: stroke)
            }
        }
        .frame(width: 16, height: 16)
    }

    private var outline: Path {
        let right: CGFloat = isOpen ? 12.4 : 14.2
        return Path { path in
            path.move(to: CGPoint(x: 2, y: 11.5))
            path.addLine(to: CGPoint(x: 2, y: 4.5))
            path.addQuadCurve(to: CGPoint(x: 3.5, y: 3), control: CGPoint(x: 2, y: 3))
            path.addLine(to: CGPoint(x: 6, y: 3))
            path.addLine(to: CGPoint(x: 7.7, y: 4.7))
            path.addLine(to: CGPoint(x: right - 1.5, y: 4.7))
            path.addQuadCurve(to: CGPoint(x: right, y: 6.2), control: CGPoint(x: right, y: 4.7))
            if isOpen {
                path.addLine(to: CGPoint(x: right, y: 7.5))
            } else {
                path.addLine(to: CGPoint(x: right, y: 11.5))
                path.addQuadCurve(to: CGPoint(x: right - 1.5, y: 13), control: CGPoint(x: right, y: 13))
                path.addLine(to: CGPoint(x: 3.5, y: 13))
                path.addQuadCurve(to: CGPoint(x: 2, y: 11.5), control: CGPoint(x: 2, y: 13))
                path.closeSubpath()
            }
        }
    }

    private static let flap = Path { path in
        path.move(to: CGPoint(x: 2, y: 11.5))
        path.addLine(to: CGPoint(x: 4.2, y: 8))
        path.addQuadCurve(to: CGPoint(x: 5.1, y: 7.5), control: CGPoint(x: 4.5, y: 7.5))
        path.addLine(to: CGPoint(x: 14, y: 7.5))
        path.addQuadCurve(to: CGPoint(x: 14.7, y: 8.5), control: CGPoint(x: 15.2, y: 7.5))
        path.addLine(to: CGPoint(x: 12.7, y: 12.2))
        path.addQuadCurve(to: CGPoint(x: 11.4, y: 13), control: CGPoint(x: 12.3, y: 13))
        path.addLine(to: CGPoint(x: 3.5, y: 13))
        path.addQuadCurve(to: CGPoint(x: 2, y: 11.5), control: CGPoint(x: 2, y: 13))
        path.closeSubpath()
    }
}

private struct SidebarActionGlyph: View {
    let systemName: String
    var font: Font = .system(size: 12, weight: .semibold)
    let focused: Bool

    var body: some View {
        Image(systemName: systemName)
            .font(font)
            .foregroundStyle(focused ? Theme.fg : Theme.muted)
            .frame(width: SidebarRowLayout.actionSize, height: SidebarRowLayout.actionSize)
            .contentShape(Rectangle())
            .controlOutline(in: .rect(cornerRadius: Theme.radiusSm), focused: focused)
    }
}

// MARK: - Session row (.sess-item)

struct SessionRow: View {
    let session: SessionSummary
    let isActive: Bool
    var isMarked = false
    var isChild: Bool = false
    var archivedView = false
    let onArchive: () -> Void
    let onDelete: () -> Void
    let onToggleMark: () -> Void
    let onSelect: () -> Void
    var now: Date = .now

    @State private var hovered = false
    @FocusState private var focusedControl: RowControl?
    @AccessibilityFocusState private var accessibilityFocusedControl: RowControl?

    private enum RowControl: Hashable { case session, more }

    private var activityDate: Date? {
        // Match the order of the sidebar list, which sorts by last update.
        session.updatedAt ?? session.createdAt
    }

    private var compactDate: String? {
        compactSessionDate(activityDate, now: now)
    }

    private var showsMenu: Bool {
        // Keep the trailing compact date visible at rest (including the selected row);
        // swap cleanly to the overflow menu on hover/focus, or when no date is present.
        (isActive && compactDate == nil) || hovered || focusedControl != nil || accessibilityFocusedControl != nil
    }

    private var toggleActionTitle: String {
        isMarked ? "移出批量选择" : "加入批量选择"
    }

    private var archiveActionTitle: String {
        archivedView ? "取消归档" : "归档"
    }

    /// Exceptional states remain identifiable without relying on color.
    private var activity: (title: String, icon: String, tint: Color)? {
        switch session.state {
        case "awaiting_approval": (LoomCopy.awaitingApproval, "exclamationmark.circle", Theme.warningText)
        case "running": (LoomCopy.running, "circle.dotted", Theme.hint)
        case "cancelling": (LoomCopy.stopping, "stop.circle", Theme.warningText)
        default: nil
        }
    }

    private var lastActivityTime: String? {
        activityDate.map { relativeTime($0) }
    }

    private var rowAccessibilityValue: String {
        [isMarked ? "已加入批量选择" : nil, activity?.title, lastActivityTime]
            .compactMap(\.self).joined(separator: "，")
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            rowButton
            rowMenu
                .padding(.trailing, SidebarRowLayout.horizontalInset)
        }
        .background(
            isMarked || isActive ? Theme.selection : (hovered ? Theme.bg2 : .clear),
            in: .rect(cornerRadius: Theme.radiusMd),
        )
        .overlay(alignment: .leading) {
            if isActive {
                Capsule()
                    .fill(Theme.primaryText)
                    .frame(width: 2, height: 14)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .controlOutline(in: .rect(cornerRadius: Theme.radiusMd), focused: focusedControl == .session)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .contextMenu { rowMenuActions }
        .padding(.leading, isChild ? 26 : 12)
    }

    private var rowButton: some View {
        Button(action: onSelect) {
            rowLabel
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // A command-modified left click wins over the Button's normal
        // activation. Handle it as a gesture instead of inspecting
        // NSApp.currentEvent in the action: Button actions may run after
        // the mouse event has already left the event queue. Keyboard and
        // VoiceOver activation still go through onSelect.
        .highPriorityGesture(
            TapGesture().modifiers(.command).onEnded { _ in onToggleMark() },
            including: .gesture,
        )
        .focused($focusedControl, equals: .session)
        .accessibilityFocused($accessibilityFocusedControl, equals: .session)
        .accessibilityLabel(title)
        .accessibilityValue(rowAccessibilityValue)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityHint("打开会话。可在更多操作中批量选择、\(archiveActionTitle)或删除会话。")
        .accessibilityAction(named: toggleActionTitle) { onToggleMark() }
        .accessibilityAction(named: archiveActionTitle) { onArchive() }
        .accessibilityAction(named: "删除会话") { onDelete() }
        .help(tooltip)
    }

    private var rowMenu: some View {
        Menu {
            rowMenuActions
        } label: {
            SidebarActionGlyph(systemName: "ellipsis", focused: focusedControl == .more)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .menuOrder(.fixed)
        .controlSize(.small)
        .fixedSize()
        .focused($focusedControl, equals: .more)
        .accessibilityFocused($accessibilityFocusedControl, equals: .more)
        .help("更多会话操作")
        .accessibilityLabel("会话「\(title)」的更多操作")
        // Hide the native control without changing the space reserved for it.
        .opacity(showsMenu ? 1 : 0)
        .allowsHitTesting(showsMenu)
    }

    @ViewBuilder
    private var rowMenuActions: some View {
        Button(toggleActionTitle, action: onToggleMark)
        Button(archiveActionTitle, action: onArchive)
        Divider()
        Button("删除会话", role: .destructive, action: onDelete)
    }

    private var rowLabel: some View {
        HStack(spacing: SidebarRowLayout.labelSpacing) {
            // A stable leading slot keeps titles aligned as activity changes.
            Color.clear
                .frame(width: SidebarRowLayout.iconWidth, height: SidebarRowLayout.iconWidth)
                .overlay {
                    if isMarked {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.primaryText)
                    } else if let activity {
                        Image(systemName: activity.icon)
                            .font(.system(size: Theme.textXs))
                            .foregroundStyle(activity.tint)
                    } else {
                        Image(systemName: isChild ? "arrow.turn.down.right" : "bubble.left")
                            .font(.system(size: Theme.textXs))
                            .foregroundStyle(Theme.muted)
                    }
                }
                .accessibilityHidden(true)

            // Middle truncation: sibling sessions often share a long
            // prompt prefix and only differ at the tail.
            Text(title)
                .font(isActive ? Theme.navigationTitleFont : .system(size: Theme.textMd))
                .foregroundStyle(isActive ? Theme.heading : Theme.hint)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)

            // Reserve stable trailing space so swapping compactDate ↔ overflow menu on hover never shifts the title.
            Group {
                if let compactDate {
                    Text(compactDate)
                        .font(.system(size: Theme.textXs).monospacedDigit())
                        .foregroundStyle(isActive ? Theme.hint : Theme.muted)
                        .lineLimit(1)
                        .fixedSize()
                        .opacity(showsMenu ? 0 : 1)
                } else {
                    Color.clear
                        .frame(width: SidebarRowLayout.actionSize, height: 1)
                }
            }
            .frame(minWidth: SidebarRowLayout.actionSize, alignment: .trailing)
            .accessibilityHidden(true)
        }
        .padding(.horizontal, SidebarRowLayout.horizontalInset)
        .frame(minHeight: SidebarRowLayout.minHeight)
    }

    /// shortId: the first 8 chars, like the WebUI's title fallback.
    private var shortId: String {
        String(session.id.prefix(8))
    }

    private var title: String {
        session.title?.isEmpty == false ? session.title! : shortId
    }

    private var tooltip: String {
        var extras: [String] = []
        if isChild {
            extras.append("子代理会话")
        }
        if let model = session.modelName, !model.isEmpty {
            extras.append(model)
        }
        if let activity {
            extras.append(activity.title)
        }
        if let updated = session.updatedAt {
            extras.append("更新：\(fullSessionTimestamp(updated))")
        }
        if let created = session.createdAt,
           session.updatedAt.map({ abs($0.timeIntervalSince(created)) >= 60 }) ?? true
        {
            extras.append("创建：\(fullSessionTimestamp(created))")
        }
        return extras.isEmpty ? title : "\(title) · \(extras.joined(separator: " · "))"
    }
}
