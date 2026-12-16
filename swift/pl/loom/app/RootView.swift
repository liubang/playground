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

/// App shell (webui shell.css): a bg1 sidebar (default 288px,
/// drag-resizable via its hairline edge, width persisted) and the main
/// column (header / transcript / composer / statusbar) — all flat
/// --bg0, no native split-view chrome.
struct RootView: View {
    @Bindable var appState: AppState
    @State private var selection: String?
    /// The singleton image lightbox (WebUI lightbox): any zoomable
    /// image posts .loomZoomImage; the overlay lives at window level
    /// so it covers the sidebar + transcript + composer alike.
    @State private var lightboxImage: NSImage?
    /// Non-nil while the settings panel (config.yaml editor) is up;
    /// a fresh store per open keeps stale state out of the sheet.
    @State private var settingsStore: SettingsStore?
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
                .padding(.top, Theme.toolbarHeight + 12)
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
            Task { await newSession(in: list) }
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

    /// Creates a session in the current selection's workspace and
    /// selects it (shared by ⌘N, the sidebar button, and the empty
    /// state's call-to-action).
    private func newSession(in list: SessionListStore) async {
        let workspaceId = selection.flatMap { id in
            list.sessions.first { $0.id == id }?.workspaceId
        }
        if let id = await list.newSession(workspaceId: workspaceId) {
            selection = id
        }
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
        selection = ids[next]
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
        let workspaceId = selection
            .flatMap { id in list.sessions.first { $0.id == id }?.workspaceId }
            ?? list.workspaces.first { $0.isDefault == true }?.id
            ?? list.workspaces.first?.id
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
                if list.explorer.changeCount > 0 {
                    Text("\(list.explorer.changeCount)")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(Theme.warning)
                }
            }
        }
        .help(explorerCollapsed ? "Show workspace panel (⌥⌘0)" : "Hide workspace panel (⌥⌘0)")
        .accessibilityLabel("Toggle workspace panel")
    }

    private var sidebarToggle: some View {
        GhostButton {
            sidebarCollapsed.toggle()
        } label: {
            Image(systemName: "sidebar.left")
        }
        .help("Toggle sidebar (⌃⌘S)")
        .accessibilityLabel("Toggle sidebar")
    }

    private func shell(list: SessionListStore, version: String) -> some View {
        GeometryReader { geo in
            let dividerCount = (sidebarVisible ? 1 : 0) + (explorerVisible ? 1 : 0)
            let availableForSides = max(0, geo.size.width - CGFloat(dividerCount) - 360)
            let effWidths = effectivePanelWidths(available: availableForSides)
            let effSidebar = effWidths.sidebar
            let effExplorer = effWidths.explorer
            let collapsedLeading: CGFloat = isFullScreen ? 12 : 78
            let selectedSession = selection.flatMap { id in
                list.sessions.first { $0.id == id }
            }

            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    // The sidebar title region is empty when expanded: the
                    // toggle belongs beside the chat title, not the traffic lights.
                    HStack(spacing: 0) {
                        if !sidebarVisible {
                            sidebarToggle
                                .padding(.leading, collapsedLeading)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(width: sidebarVisible ? effSidebar : collapsedLeading + 40)
                    .frame(height: Theme.toolbarHeight)
                    .background(sidebarVisible ? Theme.bg1 : Theme.bg0)
                    .windowDragSurface()

                    if sidebarVisible {
                        Hairline(axis: .vertical)
                            .frame(height: Theme.toolbarHeight)
                    }

                    HStack(spacing: 0) {
                        if sidebarVisible {
                            sidebarToggle
                                .padding(.leading, 12)
                        }
                        if let sessionId = selection {
                            ChatHeaderView(
                                store: list.store(for: sessionId),
                                sessionTitle: selectedSession?.title,
                                workspaceName: list.workspace(for: selectedSession?.workspaceId)?.name,
                                archived: list.showArchived,
                                explorer: list.explorer,
                                explorerCollapsed: $explorerCollapsed,
                            )
                            .id(sessionId)
                        } else {
                            HStack(spacing: 0) {
                                Text("Loom")
                                    .font(.system(size: Theme.textMd, weight: .semibold))
                                    .foregroundStyle(Theme.fg)
                                    .padding(.leading, sidebarVisible ? 10 : 4)
                                Spacer(minLength: 0)
                                explorerToggle(list: list)
                                    .padding(.trailing, 16)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: Theme.toolbarHeight)
                            .windowDragSurface()
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .background(Theme.bg0)

                    if explorerVisible {
                        Hairline(axis: .vertical)
                            .frame(height: Theme.toolbarHeight)
                        ExplorerTabStrip(store: list.explorer) {
                            explorerCollapsed = true
                        }
                        .frame(width: effExplorer)
                    }
                }
                .frame(height: Theme.toolbarHeight)
                .zIndex(1) // The share confirmation floats below the toolbar.
                Hairline(axis: .horizontal)

                HStack(spacing: 0) {
                    // The empty state also offers New Session when the sidebar is hidden.
                    if sidebarVisible {
                        SidebarView(
                            list: list,
                            selection: $selection,
                            onDisconnect: {
                                appState.disconnect()
                                selection = nil
                            },
                            onOpenSettings: { openSettings(list: list) },
                        )
                        .frame(width: effSidebar)
                        .transition(.move(edge: .leading))
                        PanelDivider(width: $sidebarWidth)
                    }

                    Group {
                        if let sessionId = selection {
                            ChatView(
                                store: list.store(for: sessionId),
                                version: version,
                                models: list.models,
                            )
                            .id(sessionId)
                        } else {
                            emptyState(list: list)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if explorerVisible {
                        PanelDivider(
                            width: $explorerWidth,
                            range: Theme.explorerMinWidth ... Theme.explorerMaxWidth,
                            inverted: true,
                        )
                        WorkspaceExplorerView(store: list.explorer)
                            .frame(width: effExplorer)
                            .transition(.move(edge: .trailing))
                    }
                }
            }
        }
        .background(Theme.bg0)
        // The split toolbar takes the place of the hidden titlebar.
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

    /// Clamps side-panel widths when the window is narrow so the center
    /// chat column always keeps at least 360pt of usable width.
    private func effectivePanelWidths(available: CGFloat) -> (sidebar: CGFloat, explorer: CGFloat) {
        let s = sidebarVisible ? CGFloat(sidebarWidth) : 0
        let e = explorerVisible ? CGFloat(explorerWidth) : 0
        let total = s + e
        guard total > available, total > 0 else {
            return (s, e)
        }
        let scale = available / total
        return ((s * scale).rounded(.down), (e * scale).rounded(.down))
    }

    /// The WebUI's .empty-state: centered brand + hint + the primary
    /// call-to-action (the sidebar is force-shown here, but a visible
    /// button beats discovering ⌘N or the sidebar's New session row).
    private func emptyState(list: SessionListStore) -> some View {
        VStack(spacing: 8) {
            Text("◆ loom")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(Theme.primary)
            Text("Pick a session on the left, or start a new one.")
                .font(.system(size: Theme.textMd))
                .foregroundStyle(Theme.muted)
            Button {
                Task { await newSession(in: list) }
            } label: {
                Label("New Session", systemImage: "plus")
            }
            .buttonStyle(PrimaryButtonStyle())
            .padding(.top, 10)
            Text("⌘N")
                .font(Theme.monoXs)
                .foregroundStyle(Theme.muted.opacity(0.7))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg0)
        .windowDragSurface()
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
