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

/// Window chrome above the session sidebar, conversation, and workspace inspector.
struct RootView: View {
    @Bindable var appState: AppState
    @State private var selection: String?
    @State private var selectedFromArchive = false
    @State private var viewMode: SessionViewMode = .chat
    /// The singleton image lightbox (WebUI lightbox): any zoomable
    /// image posts .loomZoomImage; the overlay lives at window level
    /// so it covers the sidebar + transcript + composer alike.
    @State private var lightboxImage: NSImage?
    /// Non-nil while the settings panel (config.yaml editor) is up;
    /// a fresh store per open keeps stale state out of the sheet.
    @State private var settingsStore: SettingsStore?
    @AppStorage("loom.theme") private var theme = "dark"
    @AppStorage("loom.sidebarCollapsed") private var sidebarCollapsed = false
    @AppStorage("loom.sidebarWidth") private var sidebarWidth = Theme.sidebarWidth
    /// Right workspace-explorer panel: collapsed by default, width
    /// persisted like the sidebar's.
    @AppStorage("loom.explorerCollapsed") private var explorerCollapsed = true
    @AppStorage("loom.explorerWidth") private var explorerWidth = Theme.explorerWidth
    @State private var isFullScreen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch appState.status {
            case let .connected(version):
                if let list = appState.sessionList {
                    shell(list: list, version: version)
                } else {
                    ProgressView("Loading sessions…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            default:
                ConnectView(appState: appState)
            }
        }
        .background(Theme.bg0)
        .overlay {
            if let image = lightboxImage {
                ImageLightboxView(image: image) { lightboxImage = nil }
                    .ignoresSafeArea()
            }
        }
        // Global toasts (WebUI ToastHost at the App root), top-right
        // under the toolbar. The settings sheet mounts its own host.
        .overlay(alignment: .topTrailing) {
            ToastHost()
                .padding(.top, Theme.windowToolbarHeight + 12)
                .padding(.trailing, 16)
        }
        // The window-level confirm-dialog host; a sheet mounts its own
        // host on top and wins while presented (ConfirmCenter).
        .overlay { ConfirmDialogHost().ignoresSafeArea() }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: lightboxImage != nil)
        .onReceive(NotificationCenter.default.publisher(for: .loomZoomImage)) { note in
            lightboxImage = note.object as? NSImage
        }
        .onReceive(NotificationCenter.default.publisher(for: .loomNewSession)) { _ in
            guard let list = appState.sessionList else { return }
            createSession(in: list, workspace: destination(in: list))
        }
        .onReceive(NotificationCenter.default.publisher(for: .loomOpenSettings)) { _ in
            guard let list = appState.sessionList else { return }
            openSettings(list: list)
        }
        .onReceive(NotificationCenter.default.publisher(for: .loomPrevSession)) { _ in
            moveSelection(by: -1)
        }
        .onReceive(NotificationCenter.default.publisher(for: .loomNextSession)) { _ in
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
            guard let list = appState.sessionList, !list.isLoading else { return }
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

    private func createSession(in list: SessionListStore, workspace: Workspace?) {
        Task {
            do {
                guard let id = try await list.newSession(workspaceId: workspace?.id),
                      appState.sessionList === list else { return }
                selectSession(id, archived: false)
            } catch {
                guard appState.sessionList === list else { return }
                let name = workspace?.name ?? "the default workspace"
                ToastCenter.shared.post("Couldn’t create a session in \(name). \(error.localizedDescription)", sticky: true)
            }
        }
    }

    private func selectSession(_ id: String?, archived: Bool) {
        let wasArchived = selectedFromArchive
        selectedFromArchive = archived && id != nil
        guard id != selection || selectedFromArchive != wasArchived else { return }
        viewMode = .chat
        selection = id
    }

    /// Opens the settings panel (config.yaml editor); a fresh store
    /// per open keeps stale state out of the sheet. Shared by the
    /// sidebar gear and ⌘,.
    private func openSettings(list: SessionListStore) {
        guard settingsStore == nil else { return }
        let store = SettingsStore(api: list.api)
        // WebUI controller.refreshModelCatalog: saving config may
        // change the composer's model catalog.
        store.onConfigSaved = {
            Task { await list.loadModels() }
        }
        settingsStore = store
    }

    /// ⌘[ / ⌘]: step through the sidebar's session order (wrapping).
    private func moveSelection(by delta: Int) {
        guard let list = appState.sessionList, !list.sessions.isEmpty else { return }
        let ids = list.sessions.map(\.id)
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

    /// Header toggle for the workspace panel; the trailing count
    /// surfaces pending working-tree changes while the panel is shut.
    private func explorerToggle(list: SessionListStore) -> some View {
        GhostButton {
            explorerCollapsed.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "sidebar.right")
                    .foregroundStyle(explorerVisible ? Theme.primaryText : Theme.muted)
                if list.explorer.changeCount > 0 {
                    Text("\(list.explorer.changeCount)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.warningText)
                }
            }
        }
        .help(explorerVisible ? "Hide workspace panel (⌥⌘0)" : "Show workspace panel (⌥⌘0)")
        .accessibilityLabel(explorerVisible ? "Hide workspace panel" : "Show workspace panel")
    }

    private var sidebarToggle: some View {
        GhostButton {
            sidebarCollapsed.toggle()
        } label: {
            Image(systemName: "sidebar.left")
        }
        .help(sidebarVisible ? "Hide sidebar (⌃⌘S)" : "Show sidebar (⌃⌘S)")
        .accessibilityLabel(sidebarVisible ? "Hide sidebar" : "Show sidebar")
    }

    private func shell(list: SessionListStore, version: String) -> some View {
        GeometryReader { geo in
            shellLayout(list: list, version: version, width: geo.size.width)
        }
        .background(Theme.bg0)
        // The custom toolbar takes the place of the hidden titlebar.
        .ignoresSafeArea(.container, edges: .top)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: sidebarCollapsed)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: explorerCollapsed)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: selection == nil)
        // Only the selected session streams: background stores pause their
        // event loops (lossless — drafts/rows survive, resume is the
        // gapless snapshot+stream handshake) instead of pinning one stream
        // connection per visited session for the app's lifetime.
        .onChange(of: selection) { _, newSelection in
            list.setActive(newSelection)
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
            }
        }
    }

    private func shellLayout(list: SessionListStore, version: String, width: CGFloat) -> some View {
        let sidebarMinimum = sidebarVisible ? Theme.sidebarMinWidth + 1 : 0
        let dockedExplorer = explorerVisible && width >=
            Theme.minConversationWidth + sidebarMinimum + Theme.explorerMinWidth + 1
        let dividerWidth: CGFloat = (sidebarVisible ? 1 : 0) + (dockedExplorer ? 1 : 0)
        let contentWidth = width - dividerWidth
        let widths = effectivePanelWidths(
            available: max(0, contentWidth - Theme.minConversationWidth), dockedExplorer: dockedExplorer,
        )
        let gutter = contentWidth - widths.sidebar - widths.explorer < 640
            ? Theme.compactConversationGutter : Theme.conversationGutter
        let drawerWidth: CGFloat? = explorerVisible && !dockedExplorer ? min(explorerWidth, width * 0.45) : nil

        return VStack(spacing: 0) {
            windowToolbar(list: list)
            Hairline(axis: .horizontal)
            HStack(spacing: 0) {
                if sidebarVisible {
                    sessionSidebar(list: list)
                        .frame(width: widths.sidebar)
                        .transition(.move(edge: .leading))
                    PanelDivider(width: $sidebarWidth)
                }

                sessionPane(list: list, version: version, gutter: gutter, drawerWidth: drawerWidth)

                if dockedExplorer {
                    PanelDivider(
                        width: $explorerWidth,
                        range: Theme.explorerMinWidth ... Theme.explorerMaxWidth,
                        inverted: true,
                    )
                    inspector(list: list)
                        .frame(width: widths.explorer)
                        .transition(.move(edge: .trailing))
                }
            }
        }
    }

    private func sessionSidebar(list: SessionListStore) -> some View {
        SidebarView(
            list: list,
            selection: Binding(
                get: { selection }, set: { selectSession($0, archived: list.sessionsAreArchived) },
            ),
            destination: destination(in: list),
            onNewSession: { createSession(in: list, workspace: $0) },
            onDisconnect: {
                appState.disconnect()
                selectSession(nil, archived: false)
            },
            onOpenSettings: { openSettings(list: list) },
        )
    }

    private func sessionPane(list: SessionListStore, version: String, gutter: CGFloat, drawerWidth: CGFloat?) -> some View {
        Group {
            if let selection {
                let title = list.sessions.first { $0.id == selection }?.title
                let workspace = list.workspace(for: list.workspaceId(forSession: selection))
                ChatView(
                    store: list.store(for: selection), sessionTitle: title, workspaceName: workspace?.name,
                    version: version, models: list.models, gutter: gutter, archived: selectedFromArchive,
                    viewMode: $viewMode,
                    onReviewRequests: {
                        if drawerWidth != nil {
                            explorerCollapsed = true
                        }
                    },
                )
                .id(selection)
            } else {
                emptyState(list: list)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .trailing) {
            if let drawerWidth {
                inspector(list: list)
                    .frame(width: drawerWidth)
                    .overlay(alignment: .leading) { Hairline(axis: .vertical) }
                    .shadow(color: .black.opacity(0.24), radius: 14, x: -5)
                    // Keep navigation and pending-request actions reachable above the drawer.
                    .padding(.top, selection == nil ? 0 : Theme.sessionHeaderHeight)
                    .transition(.move(edge: .trailing))
            }
        }
    }

    private func windowToolbar(list: SessionListStore) -> some View {
        HStack(spacing: 6) {
            if !isFullScreen {
                Color.clear
                    .frame(width: 68)
                    .contentShape(Rectangle())
                    .windowDragSurface()
                    .accessibilityHidden(true)
            }
            sidebarToggle
            HStack {
                Text("Loom")
                    .font(.system(size: Theme.textSm, weight: .semibold))
                    .foregroundStyle(Theme.hint)
                Spacer(minLength: 0)
            }
            .padding(.leading, 3)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .windowDragSurface()
            appearanceToggle
            explorerToggle(list: list)
        }
        .padding(.horizontal, 10)
        .frame(height: Theme.windowToolbarHeight)
        .background(Theme.bg1)
    }

    private var appearanceToggle: some View {
        let isLight = theme == "light"
        let label = isLight ? "Switch to Dark Appearance" : "Switch to Light Appearance"
        return GhostButton(size: 14) {
            theme = isLight ? "dark" : "light"
        } label: {
            Image(systemName: isLight ? "moon" : "sun.max")
        }
        .help(label)
        .accessibilityLabel(label)
    }

    private func inspector(list: SessionListStore) -> some View {
        WorkspaceExplorerView(store: list.explorer) { explorerCollapsed = true }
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

    private func emptyState(list: SessionListStore) -> some View {
        let workspace = destination(in: list)
        return VStack(spacing: 10) {
            Image(systemName: "diamond.fill")
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(Theme.primaryText)
                .frame(width: 52, height: 52)
                .background(Theme.primary.opacity(0.11), in: RoundedRectangle(cornerRadius: Theme.radiusXl))
                .accessibilityHidden(true)
                .padding(.bottom, 4)
            Text("Start a conversation")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(Theme.fg)
                .accessibilityAddTraits(.isHeader)
            Text("Ask about your code, work through a task, or review changes with Loom.")
                .font(.system(size: Theme.textLg))
                .foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 350)
            HStack(spacing: 5) {
                Button {
                    createSession(in: list, workspace: workspace)
                } label: {
                    if list.isCreatingSession {
                        Label("Creating session…", systemImage: "hourglass")
                    } else {
                        Label("New Session", systemImage: "plus")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(list.isCreatingSession)
                .help("New session in \(workspace?.name ?? "the default workspace") (⌘N)")
                if list.workspaces.count > 1 {
                    WorkspaceCreationMenu(list: list) { createSession(in: list, workspace: $0) }
                }
            }
            .padding(.top, 10)
            Label(workspace?.name ?? "Default workspace", systemImage: "folder")
                .font(.system(size: Theme.textSm))
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
                .help(workspace?.rootPath ?? "")
            if !sidebarVisible {
                Button("Show sessions") { sidebarCollapsed = false }
                    .buttonStyle(.link)
                    .font(.system(size: Theme.textSm))
                    .padding(.top, 4)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg0)
    }
}

/// A panel's resize edge: a 1pt hairline carrying a 9pt invisible
/// hit strip (overlay, so the layout stays 1pt). Dragging resizes the
/// panel within `range`; the resize cursor shows on hover. `inverted`
/// flips the drag direction for right-edge panels (drag left to widen).
private struct PanelDivider: View {
    @Binding var width: Double
    var range: ClosedRange<Double> = Theme.sidebarMinWidth ... Theme.sidebarMaxWidth
    var inverted = false
    @GestureState private var dragStart: Double?

    var body: some View {
        Hairline(axis: .vertical)
            .overlay {
                NonDraggableStrip()
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .updating($dragStart) { _, state, _ in
                                if state == nil {
                                    state = width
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
