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

/// Desktop split view: session navigation, conversation, and workspace inspector.
struct RootView: View {
    @Bindable var appState: AppState
    @State private var selection: String?
    @State private var selectionRevision = 0
    @State private var selectedFromArchive = false
    @State private var viewMode: SessionViewMode = .chat
    @State private var lastExecutionMode: SessionViewMode = .trace
    @State private var reviewRequest = 0
    /// The singleton image lightbox (WebUI lightbox): any zoomable
    /// image posts .loomZoomImage; the overlay lives at window level
    /// so it covers the sidebar + transcript + composer alike.
    @State private var lightboxImage: NSImage?
    /// Non-nil while the settings panel (config.yaml editor) is up;
    /// a fresh store per open keeps stale state out of the sheet.
    @State private var settingsStore: SettingsStore?
    @AppStorage(LoomAppearance.storageKey) private var appearance = LoomAppearance.defaultAppearance
    @State private var searchFocusRequested = false
    @AppStorage("loom.sidebarCollapsed") private var sidebarCollapsed = false
    @AppStorage("loom.sidebarWidth") private var sidebarWidth = Theme.sidebarWidth
    /// Right workspace-explorer panel: collapsed by default, width
    /// persisted like the sidebar's.
    @AppStorage("loom.explorerCollapsed") private var explorerCollapsed = true
    @AppStorage("loom.explorerWidth") private var explorerWidth = Theme.explorerWidth
    @State private var isFullScreen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var modalOverlayActive: Bool {
        lightboxImage != nil || (settingsStore == nil && ConfirmCenter.shared.current != nil)
    }

    private var commandsBlocked: Bool {
        settingsStore != nil || modalOverlayActive
    }

    var body: some View {
        Group {
            switch appState.status {
            case let .connected(version):
                if let list = appState.sessionList {
                    shell(list: list, version: version)
                } else {
                    ProgressView(LoomCopy.loadingSessions)
                        .foregroundStyle(Theme.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            default:
                ConnectView(appState: appState)
                    .overlay(alignment: .topTrailing) {
                        ToastHost()
                            .padding(.top, 16)
                            .padding(.trailing, 16)
                    }
            }
        }
        .background { Theme.bg0.ignoresSafeArea() }
        .overlay {
            if let image = lightboxImage {
                ImageLightboxView(image: image) { lightboxImage = nil }
                    .ignoresSafeArea()
            }
        }
        // The window-level confirm-dialog host; a sheet mounts its own
        // host on top and wins while presented (ConfirmCenter).
        .overlay { ConfirmDialogHost().ignoresSafeArea() }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: lightboxImage != nil)
        .onReceive(NotificationCenter.default.publisher(for: .loomZoomImage)) { note in
            lightboxImage = note.object as? NSImage
        }
        .onReceive(NotificationCenter.default.publisher(for: .loomNewSession)) { _ in
            guard !commandsBlocked, let list = appState.sessionList else { return }
            createSession(in: list, workspace: destination(in: list))
        }
        .onReceive(NotificationCenter.default.publisher(for: .loomOpenSettings)) { _ in
            guard !modalOverlayActive, let list = appState.sessionList else { return }
            openSettings(list: list)
        }
        .onReceive(NotificationCenter.default.publisher(for: .loomSearchSessions)) { _ in
            guard !commandsBlocked, appState.sessionList != nil else { return }
            focusSessionSearch()
        }
        .onReceive(NotificationCenter.default.publisher(for: .loomFindInCurrentView)) { _ in
            if settingsStore != nil, !modalOverlayActive {
                NotificationCenter.default.post(name: .loomSettingsFind, object: nil)
                return
            }
            guard !commandsBlocked, appState.sessionList != nil, selection != nil else { return }
            NotificationCenter.default.post(name: .loomActivePaneFind, object: nil)
        }
        .onReceive(NotificationCenter.default.publisher(for: .loomFocusComposer)) { _ in
            guard !commandsBlocked, let list = appState.sessionList, let selection else { return }
            viewMode = .chat
            list.store(for: selection).focusComposer()
        }
        .onReceive(NotificationCenter.default.publisher(for: .loomPrevSession)) { _ in
            guard !commandsBlocked else { return }
            moveSelection(by: -1)
        }
        .onReceive(NotificationCenter.default.publisher(for: .loomNextSession)) { _ in
            guard !commandsBlocked else { return }
            moveSelection(by: 1)
        }
        .task { appState.start() }
        // Warm the hljs JSContext up front after the first frame paints.
        .task {
            await Task.yield()
            _ = SyntaxHighlighter.attributed(" ", language: "swift")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { _ in
            isFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in
            isFullScreen = false
        }
        // WebUI parity: regaining focus refreshes the session list —
        // other clients may have advanced sessions in the meantime.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification,
        )) { _ in
            guard let list = appState.sessionList else { return }
            list.reloadActiveApprovalMode()
            guard !list.isLoading else { return }
            // The user's own edits in another app (or another loom
            // client) produce no local events — the explorer's git
            // view revalidates on focus instead.
            list.explorer.noteAppFocus()
            Task { await list.loadSessions() }
        }
    }

    private func destination(in list: SessionListStore) -> Workspace? {
        list.workspace(for: list.workspaceId(forSession: selection)) ?? list.defaultWorkspace
    }

    private func focusSessionSearch() {
        sidebarCollapsed = false
        searchFocusRequested = true
    }

    private func createSession(in list: SessionListStore, workspace: Workspace?) {
        let preferredId = selection
        let revision = selectionRevision
        func isCurrent() -> Bool {
            appState.sessionList === list && selectionRevision == revision
        }
        Task {
            do {
                guard let id = try await list.newSession(
                    workspaceId: workspace?.id, preferredSessionId: preferredId, whileCurrent: isCurrent,
                ), isCurrent() else { return }
                selectSession(id, archived: false)
                viewMode = .chat
                list.store(for: id).focusComposer()
            } catch {
                guard isCurrent() else { return }
                let name = workspace?.name ?? LoomCopy.defaultWorkspace
                ToastCenter.shared.post("无法在「\(name)」新建会话：\(error.localizedDescription)", sticky: true)
            }
        }
    }

    private func selectSession(_ id: String?, archived: Bool) {
        let wasArchived = selectedFromArchive
        selectedFromArchive = archived && id != nil
        guard id != selection || selectedFromArchive != wasArchived else { return }
        selectionRevision += 1
        if id != selection {
            lastExecutionMode = .trace
            // Invalidate the previous session's actions before SwiftUI redraws the pane.
            appState.sessionList?.setActive(id)
        }
        viewMode = .chat
        selection = id
    }

    /// Opens the settings panel (config.yaml editor); a fresh store
    /// per open keeps stale state out of the sheet. Shared by the
    /// sidebar gear and ⌘,.
    private func openSettings(list: SessionListStore) {
        guard settingsStore == nil else { return }
        let store = SettingsStore(api: list.api)
        // Saving config can change both the model catalog and session permission availability.
        store.onConfigSaved = {
            list.reloadActiveApprovalMode(force: true)
            Task { await list.loadModels() }
        }
        settingsStore = store
    }

    /// ⌘[ / ⌘]: step through the sidebar's workspace-grouped session order (wrapping).
    private func moveSelection(by delta: Int) {
        guard let list = appState.sessionList else { return }
        let ids = list.orderedSessionIds()
        guard !ids.isEmpty else { return }
        let current = selection.flatMap { ids.firstIndex(of: $0) } ?? (delta > 0 ? -1 : 0)
        let next = (current + delta + ids.count) % ids.count
        selectSession(ids[next], archived: list.sessionsAreArchived)
    }

    private var sidebarVisible: Bool {
        !sidebarCollapsed
    }

    private var explorerVisible: Bool {
        !explorerCollapsed
    }

    /// The panel binds to the selected session's workspace; with no
    /// selection it falls back to the default workspace (WebUI
    /// RightPanel usePanelWorkspace).
    private func bindExplorer(_ list: SessionListStore) {
        let workspaceId = list.workspaceId(forSession: selection) ?? list.defaultWorkspace?.id
        list.explorer.bind(workspaceId: workspaceId)
    }

    private func windowToolbar(
        list: SessionListStore, store: SessionStore?, sidebarColumnWidth: CGFloat, drawerOpen: Bool,
    ) -> some View {
        WindowToolbar(isFullScreen: isFullScreen, sidebarColumnWidth: sidebarColumnWidth, onToggleSidebar: { sidebarCollapsed.toggle() }) {
            if let store {
                let title = list.sessions.first { $0.id == store.sessionId }?.title
                let workspace = list.workspace(for: list.workspaceId(forSession: store.sessionId))
                SessionToolbarItems(
                    store: store, sessionTitle: title, workspaceName: workspace?.name, archived: selectedFromArchive,
                    viewMode: $viewMode, lastExecutionMode: lastExecutionMode,
                    onReviewRequests: {
                        if drawerOpen {
                            explorerCollapsed = true
                        }
                        viewMode = .chat
                        reviewRequest &+= 1
                    },
                )
                .id(store.sessionId)
            } else {
                WindowToolbarTitle(title: "工作台")
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .windowDragSurface()
            }

            WorkspaceInspectorButton(isOpen: explorerVisible, changeCount: list.explorer.changeCount) {
                explorerCollapsed.toggle()
            }
        }
    }

    private func shell(list: SessionListStore, version: String) -> some View {
        GeometryReader { geo in
            shellLayout(list: list, version: version, width: geo.size.width)
        }
        .background(Theme.bg0)
        // The window toolbar extends under the native traffic lights; all panes start below it.
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: viewMode) { _, mode in
            if mode != .chat {
                lastExecutionMode = mode
            }
        }
        .onChange(of: selection) { _, _ in
            bindExplorer(list)
        }
        // The default-workspace fallback may arrive after the shell
        // first renders (workspaces load async).
        .onChange(of: list.workspaces) { _, _ in
            bindExplorer(list)
        }
        .onChange(of: list.workspaceId(forSession: selection)) { _, _ in
            bindExplorer(list)
        }
        .onAppear { bindExplorer(list) }
        .sheet(isPresented: Binding(
            get: { settingsStore != nil },
            set: {
                if !$0 {
                    settingsStore = nil
                }
            },
        )) {
            if let store = settingsStore {
                SettingsView(store: store) { settingsStore = nil }
                    .preferredColorScheme(appearance.colorScheme)
            }
        }
    }

    private func shellLayout(list: SessionListStore, version: String, width: CGFloat) -> some View {
        let sidebarDividerWidth: CGFloat = sidebarVisible ? 1 : 0
        let sidebarMinimum = (sidebarVisible ? Theme.sidebarMinWidth : 0) + sidebarDividerWidth
        let dockedExplorer = explorerVisible && width >=
            Theme.minConversationWidth + sidebarMinimum + Theme.explorerMinWidth + 1
        let dividerWidth = sidebarDividerWidth + (dockedExplorer ? 1 : 0)
        let contentWidth = width - dividerWidth
        let widths = effectivePanelWidths(
            available: max(0, contentWidth - Theme.minConversationWidth), dockedExplorer: dockedExplorer,
        )
        let gutter = contentWidth - widths.sidebar - widths.explorer < 640
            ? Theme.compactConversationGutter : Theme.conversationGutter
        let drawerWidth: CGFloat? = explorerVisible && !dockedExplorer ? min(explorerWidth, width * 0.45) : nil
        let store = selection.map(list.store(for:))
        let overlayActive = modalOverlayActive

        return VStack(spacing: 0) {
            windowToolbar(
                list: list, store: store, sidebarColumnWidth: widths.sidebar + sidebarDividerWidth, drawerOpen: drawerWidth != nil,
            )

            HStack(spacing: 0) {
                if sidebarVisible {
                    sessionSidebar(list: list)
                        .frame(width: widths.sidebar)
                        .transition(.move(edge: .leading))
                    PanelDivider(
                        width: $sidebarWidth,
                        renderedWidth: widths.sidebar,
                        defaultWidth: Theme.sidebarWidth,
                    )
                }

                sessionPane(list: list, store: store, version: version, gutter: gutter, drawerWidth: drawerWidth)
                    .layoutPriority(1)

                if dockedExplorer {
                    PanelDivider(
                        width: $explorerWidth,
                        renderedWidth: widths.explorer,
                        defaultWidth: Theme.explorerWidth,
                        range: Theme.explorerMinWidth ... Theme.explorerMaxWidth,
                        inverted: true,
                    )
                    WorkspaceExplorerView(store: list.explorer)
                        .frame(width: widths.explorer)
                        .transition(.move(edge: .trailing))
                }
            }
            .overlay(alignment: .topTrailing) {
                // The pane edge already follows the toolbar's measured height.
                ToastHost()
                    .padding(.top, 12)
                    .padding(.trailing, 16)
            }
        }
        .disabled(overlayActive)
        .allowsHitTesting(!overlayActive)
        .accessibilityHidden(overlayActive)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: sidebarCollapsed)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: explorerCollapsed)
    }

    private func sessionSidebar(list: SessionListStore) -> some View {
        SidebarView(
            list: list,
            selection: Binding(
                get: { selection }, set: { selectSession($0, archived: list.sessionsAreArchived) },
            ),
            destination: destination(in: list),
            appearance: $appearance,
            searchFocusRequested: $searchFocusRequested,
            onNewSession: { createSession(in: list, workspace: $0) },
            onDisconnect: {
                appState.disconnect()
                selectSession(nil, archived: false)
            },
            onOpenSettings: { openSettings(list: list) },
        )
    }

    private func sessionPane(
        list: SessionListStore, store: SessionStore?, version: String, gutter: CGFloat, drawerWidth: CGFloat?,
    ) -> some View {
        Group {
            if let store {
                ChatView(
                    store: store, version: version, models: list.models, gutter: gutter, archived: selectedFromArchive,
                    inspectorOverlaysContent: drawerWidth != nil, reviewRequest: reviewRequest,
                    gitChangeCount: list.explorer.changeCount,
                    onOpenFileDiff: { path in
                        explorerCollapsed = false
                        list.explorer.tab = .changes
                        list.explorer.openDiff(path)
                    },
                    onOpenWorkspaceFile: { path in
                        explorerCollapsed = false
                        list.explorer.tab = .files
                        list.explorer.openPreview(path)
                    },
                    viewMode: $viewMode,
                )
                .id(store.sessionId)
            } else {
                emptyState(list: list, gutter: gutter)
                    .disabled(drawerWidth != nil)
                    .allowsHitTesting(drawerWidth == nil)
                    .accessibilityHidden(drawerWidth != nil)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if let drawerWidth {
                inspectorDrawer(list: list, width: drawerWidth)
            }
        }
    }

    private func inspectorDrawer(list: SessionListStore, width: CGFloat) -> some View {
        let canCancelWithEscape = !modalOverlayActive && !WindowTextInputTracker.shared.isTextInputFocused
        return HStack(spacing: 0) {
            Button { explorerCollapsed = true } label: {
                Rectangle()
                    .fill(.black.opacity(0.16))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(canCancelWithEscape ? .cancelAction : nil)
            .accessibilityLabel("关闭工作区面板")

            WorkspaceExplorerView(store: list.explorer)
                .frame(width: width)
                .overlay(alignment: .leading) { Hairline(axis: .vertical).allowsHitTesting(false) }
        }
        .transition(.opacity)
    }

    /// Preserve both panel minima before distributing the remaining room by preference.
    private func effectivePanelWidths(available: CGFloat, dockedExplorer: Bool) -> (sidebar: CGFloat, explorer: CGFloat) {
        let sidebarMin = sidebarVisible ? Theme.sidebarMinWidth : 0
        let explorerMin = dockedExplorer ? Theme.explorerMinWidth : 0
        let sidebarExtra = sidebarVisible ? max(0, sidebarWidth - sidebarMin) : 0
        let explorerExtra = dockedExplorer ? max(0, explorerWidth - explorerMin) : 0
        let requestedExtra = sidebarExtra + explorerExtra
        let extra = max(0, available - sidebarMin - explorerMin)
        let scale = requestedExtra > 0 ? min(1, extra / requestedExtra) : 1
        return (sidebarMin + floor(sidebarExtra * scale), explorerMin + floor(explorerExtra * scale))
    }

    private func emptyState(list: SessionListStore, gutter: CGFloat) -> some View {
        let workspace = destination(in: list)
        return LoomWelcomeViewport(gutter: gutter) {
            VStack(alignment: .leading, spacing: Theme.sectionGap) {
                LoomWelcomeHeading(
                    title: "开始一段新会话",
                    message: "一起读代码、审查变更，或开始新的编码任务。",
                )
                VStack(alignment: .leading, spacing: Theme.moduleGap) {
                    Label(workspace?.name ?? LoomCopy.defaultWorkspace, systemImage: "folder")
                        .font(.system(size: Theme.textSm, weight: .medium))
                        .foregroundStyle(Theme.fg)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(workspace?.rootPath ?? LoomCopy.defaultWorkspace)
                        .accessibilityLabel("新会话工作区：\(workspace?.name ?? LoomCopy.defaultWorkspace)")

                    landingActions(list: list, workspace: workspace)
                }
                .padding(.top, Theme.moduleGap)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .top) { Hairline(axis: .horizontal).allowsHitTesting(false) }
            }
        }
    }

    private func landingActions(list: SessionListStore, workspace: Workspace?) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.moduleGap) { landingButtons(list: list, workspace: workspace) }
                .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 8) { landingButtons(list: list, workspace: workspace) }
        }
    }

    @ViewBuilder
    private func landingButtons(list: SessionListStore, workspace: Workspace?) -> some View {
        Button {
            createSession(in: list, workspace: workspace)
        } label: {
            HStack(spacing: 8) {
                Group {
                    if list.isCreatingSession {
                        ProgressView().controlSize(.mini).tint(Theme.onAccent)
                    } else {
                        Image(systemName: "square.and.pencil")
                    }
                }
                .frame(width: 15, height: 15)
                .accessibilityHidden(true)
                Text(list.isCreatingSession ? LoomCopy.creatingSession : LoomCopy.newSession)
                if !list.isCreatingSession {
                    Text("⌘N")
                        .font(Theme.monoXs)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 3)
        }
        .buttonStyle(PrimaryButtonStyle())
        .disabled(list.isCreatingSession)
        .help(LoomCopy.newSessionHint(in: workspace?.name))

        if !list.sessions.isEmpty || !sidebarVisible {
            Button(action: focusSessionSearch) {
                Label("查找会话", systemImage: "magnifyingglass")
                    .padding(.vertical, 3)
            }
            .buttonStyle(OutlineButtonStyle())
            .help("搜索会话（⌥⌘F）")
        }

        if list.workspaces.count > 1 {
            WorkspaceCreationMenu(list: list, title: "在其他工作区新建", excluding: workspace?.id) {
                createSession(in: list, workspace: $0)
            }
        }
    }
}

/// A panel's resize edge: a 1pt hairline carrying a 9pt invisible
/// hit strip (overlay, so the layout stays 1pt). Dragging resizes the
/// panel within `range`; the resize cursor shows on hover. `inverted`
/// flips the drag direction for right-edge panels (drag left to widen).
private struct PanelDivider: View {
    @Binding var width: Double
    var renderedWidth: Double
    var defaultWidth: Double
    var range: ClosedRange<Double> = Theme.sidebarMinWidth ... Theme.sidebarMaxWidth
    var inverted = false
    @GestureState private var dragStart: Double?
    @State private var hovered = false

    var body: some View {
        let active = hovered || dragStart != nil
        Rectangle()
            .fill(active ? Theme.primaryText.opacity(0.55) : Theme.borderSubtle)
            .frame(width: 1)
            .frame(maxHeight: .infinity)
            .overlay {
                NonDraggableStrip()
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .onHover { hovered = $0 }
                    .onTapGesture(count: 2) {
                        width = defaultWidth
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .updating($dragStart) { _, state, _ in
                                if state == nil {
                                    // Anchor to the currently displayed width so narrow-window
                                    // scaling does not leave a dead drag zone before resizing starts.
                                    state = renderedWidth
                                }
                            }
                            .onChanged { value in
                                guard let start = dragStart else { return }
                                var transaction = Transaction()
                                transaction.disablesAnimations = true
                                withTransaction(transaction) {
                                    let delta = inverted ? -value.translation.width : value.translation.width
                                    width = min(
                                        range.upperBound,
                                        max(range.lowerBound, start + delta),
                                    )
                                }
                            },
                    )
            }
    }
}

/// The hit strip's AppKit backing. The window is movable by its
/// background (hiddenTitleBar has no grab chrome), and a plain SwiftUI
/// drag region does NOT opt out of that: the window move and the
/// divider's DragGesture fired at once — the window slid while the
/// width changed, shaking the whole window under the cursor. A view
/// with mouseDownCanMoveWindow == false keeps the drag for the
/// gesture alone.
private struct NonDraggableStrip: NSViewRepresentable {
    func makeNSView(context _: Context) -> StripView {
        StripView()
    }

    func updateNSView(_: StripView, context _: Context) {}

    final class StripView: NSView {
        override var mouseDownCanMoveWindow: Bool {
            false
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }
    }
}
