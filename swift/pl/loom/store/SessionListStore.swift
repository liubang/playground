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

import Foundation

/// Sidebar model: workspace tree + session list (the WebUI loads all
/// sessions once and groups them client-side per workspace), the model
/// catalog for the composer picker, plus per-session SessionStore
/// caching so switching between sessions keeps their live SSE
/// projections warm.
@MainActor
@Observable
final class SessionListStore {
    let api: APIClient
    /// Prefer browsing this Mac only when the app started the server itself.
    let prefersLocalWorkspacePicker: Bool

    /// Right-panel model (workspace explorer: git changes + file tree).
    /// Eagerly created — it is a pure state holder until RootView binds
    /// it to a workspace; its fetches are driven by panel visibility,
    /// session file activity, and window focus.
    let explorer: WorkspaceExplorerStore

    private(set) var workspaces: [Workspace] = []
    private(set) var sessions: [SessionSummary] = []
    private(set) var isLoading = false
    /// Sidebar view switch (WebUI showArchived): the archived view is a
    /// read-only history listing; rows offer unarchive instead.
    private(set) var showArchived = false
    /// Which view produced the currently displayed rows, even during a switch.
    private(set) var sessionsAreArchived = false
    private(set) var isCreatingSession = false
    var loadError: String?

    /// Composer model picker catalog (GET /v1/meta/models).
    private var modelCatalog: MetaModels?
    var models: [MetaModels.ModelInfo] {
        modelCatalog?.models ?? []
    }

    /// Live stores keyed by session id; created lazily on selection and
    /// reused across switches so a session keeps streaming in background.
    private var stores: [String: SessionStore] = [:]
    /// A closed, zero-event row alone cannot distinguish a draft from a sub-agent
    /// that has not persisted its delegation event. Remember known interactive rows.
    private var knownEmptyRootIds: Set<String> = []
    private var stopped = false
    private var workspacesRequest = 0
    private var workspacesNeedRefresh = false
    private var sessionsRequest = 0
    private var sessionOpeningRevision = 0
    private var pendingMembershipChanges = 0
    private var refreshTask: Task<Void, Never>?
    private var refreshAgain = false

    func stop() {
        stopped = true
        sessionsRequest += 1
        pollTask?.cancel()
        pollTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshScheduled = false
        refreshAgain = false
        for store in stores.values {
            store.stop()
        }
        stores.removeAll()
        knownEmptyRootIds.removeAll()
    }

    init(api: APIClient, prefersLocalWorkspacePicker: Bool = false) {
        self.api = api
        self.prefersLocalWorkspacePicker = prefersLocalWorkspacePicker
        explorer = WorkspaceExplorerStore(api: api)
    }

    func load() async {
        guard !stopped else { return }
        startPolling()
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.loadWorkspaces() }
            group.addTask { await self.loadSessions() }
            group.addTask { await self.loadModels() }
        }
    }

    func loadWorkspaces(reportErrors: Bool = true) async {
        guard !stopped else { return }
        workspacesRequest += 1
        let request = workspacesRequest
        do {
            let response = try await api.listWorkspaces()
            guard !stopped, request == workspacesRequest, !Task.isCancelled else { return }
            workspaces = response.workspaces
            workspacesNeedRefresh = false
        } catch {
            if reportErrors, !stopped, request == workspacesRequest, !Task.isCancelled {
                loadError = error.localizedDescription
            }
        }
    }

    func loadSessions() async {
        guard !stopped else { return }
        sessionsRequest += 1
        let request = sessionsRequest
        let archived = showArchived
        isLoading = true
        defer {
            if request == sessionsRequest {
                isLoading = false
            }
        }
        do {
            guard let rows = try await fetchSessions(workspaceId: "all", archived: archived, whileCurrent: {
                request == sessionsRequest
            }), request == sessionsRequest, !stopped, !Task.isCancelled else { return }
            sessions = rows
            sessionsAreArchived = archived
            loadError = nil
        } catch {
            if !stopped, request == sessionsRequest, !Task.isCancelled {
                loadError = error.localizedDescription
            }
        }
    }

    private func fetchSessions(
        workspaceId: String?, archived: Bool, whileCurrent: () -> Bool = { true },
    ) async throws -> [SessionSummary]? {
        var rows: [SessionSummary] = []
        var cursor: String?
        var seenCursors = Set<String>()
        var seenIds = Set<String>()
        repeat {
            guard !stopped, !Task.isCancelled, whileCurrent() else { return nil }
            let response = try await api.listSessions(workspaceId: workspaceId, archived: archived, cursor: cursor)
            guard !stopped, !Task.isCancelled, whileCurrent() else { return nil }
            rows.append(contentsOf: response.sessions.filter { seenIds.insert($0.id).inserted })
            // The server uses an empty string (not null) for the last page.
            cursor = response.nextCursor.flatMap { $0.isEmpty ? nil : $0 }
            if let cursor, !seenCursors.insert(cursor).inserted {
                throw SessionListError.repeatedCursor
            }
        } while cursor != nil
        return rows.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
    }

    private enum SessionListError: LocalizedError {
        case repeatedCursor

        var errorDescription: String? {
            "会话列表返回了重复的分页游标，无法继续加载。"
        }
    }

    /// Coalesced list refresh — turn events (prompt submitted, turn
    /// finished, approval requested/resolved) arrive in bursts, and
    /// each one can change the derived title / state shown in the
    /// sidebar and header (WebUI: those events all call
    /// refreshSessions).
    private var refreshScheduled = false

    func scheduleSessionsRefresh() {
        guard !stopped else { return }
        if refreshScheduled {
            refreshAgain = true
            return
        }
        refreshScheduled = true
        refreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(300))
                guard let self, !Task.isCancelled, !stopped else { return }
                // Changes during the debounce are included in this request;
                // only changes after it starts require another fetch.
                refreshAgain = false
                await loadSessions()
                let again = refreshAgain
                refreshScheduled = false
                refreshTask = nil
                if again {
                    scheduleSessionsRefresh()
                }
            } catch {
                self?.refreshScheduled = false
                self?.refreshTask = nil
            }
        }
    }

    /// WebUI parity: a 15s polling backstop picks up changes made by
    /// OTHER clients (TUI / WebUI on the same server) that no local
    /// event can observe.
    private var pollTask: Task<Void, Never>?

    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard !Task.isCancelled, let self, !self.stopped else { return }
                await loadSessions()
                // Retry metadata refresh after an acknowledged workspace mutation.
                if workspacesNeedRefresh {
                    await loadWorkspaces(reportErrors: false)
                }
            }
        }
    }

    /// WebUI toggleArchivedView: swap the listing between active and
    /// archived sessions.
    func toggleArchivedView() async {
        sessionOpeningRevision += 1
        showArchived.toggle()
        await loadSessions()
    }

    /// Restores an archived session back to the active listing.
    func unarchiveSession(_ sessionId: String, reload: Bool = true) async -> Bool {
        await setSessionArchived(sessionId, archived: false, reload: reload)
    }

    func loadModels() async {
        guard !stopped else { return }
        do {
            let catalog = try await api.metaModels()
            guard !stopped, !Task.isCancelled else { return }
            modelCatalog = catalog
            for store in stores.values {
                store.modelCatalog = catalog
            }
        } catch {
            // The picker simply stays on the session's current model.
        }
    }

    // MARK: Grouping (WebUI sidebar: one group per workspace)

    /// Sessions belonging to a workspace, newest first.
    func sessions(for workspaceId: String) -> [SessionSummary] {
        sessions.filter { $0.workspaceId == workspaceId }
    }

    /// Session IDs in the sidebar's workspace-grouped hierarchy order (for ⌘[ / ⌘]).
    func orderedSessionIds() -> [String] {
        var result: [String] = []
        let known = Set(workspaces.map(\.id))
        func appendGrouped(_ groupSessions: [SessionSummary]) {
            let ids = Set(groupSessions.map(\.id))
            var children: [String: [SessionSummary]] = [:]
            var roots: [SessionSummary] = []
            for session in groupSessions {
                if let parent = session.parentSessionId, ids.contains(parent), parent != session.id {
                    children[parent, default: []].append(session)
                } else {
                    roots.append(session)
                }
            }
            var visited = Set<String>()
            func visit(_ session: SessionSummary) {
                guard visited.insert(session.id).inserted else { return }
                result.append(session.id)
                for child in children[session.id] ?? [] {
                    visit(child)
                }
            }
            for root in roots {
                visit(root)
            }
            for session in groupSessions where !visited.contains(session.id) {
                visit(session)
            }
        }
        for workspace in workspaces {
            appendGrouped(sessions(for: workspace.id))
        }
        var orphanOrder: [String] = []
        var orphanBuckets: [String: [SessionSummary]] = [:]
        for session in sessions {
            let key = session.workspaceId ?? ""
            guard !known.contains(key) else { continue }
            if orphanBuckets[key] == nil {
                orphanOrder.append(key)
            }
            orphanBuckets[key, default: []].append(session)
        }
        for key in orphanOrder {
            appendGrouped(orphanBuckets[key] ?? [])
        }
        return result
    }

    var defaultWorkspace: Workspace? {
        workspaces.first { $0.isDefault == true }
    }

    func workspace(for id: String?) -> Workspace? {
        guard let id else { return nil }
        return workspaces.first { $0.id == id }
    }

    func workspaceId(forSession id: String?) -> String? {
        guard let id else { return nil }
        return sessions.first { $0.id == id }?.workspaceId ?? stores[id]?.workspaceId
    }

    // MARK: Stores

    func store(for sessionId: String) -> SessionStore {
        if let existing = stores[sessionId] {
            // A backgrounded store is paused (setActive); selecting it
            // again resumes the snapshot+stream handshake. No-op while
            // already running.
            existing.start()
            return existing
        }
        let workspaceId = sessions.first { $0.id == sessionId }?.workspaceId
        let store = SessionStore(sessionId: sessionId, workspaceId: workspaceId, api: api)
        store.modelCatalog = modelCatalog
        // The store's turn activity (first prompt → derived title,
        // turn end → state) feeds the list the sidebar renders.
        store.onTurnActivity = { [weak self] in
            self?.scheduleSessionsRefresh()
        }
        // Turn file mutations feed the workspace explorer's git/tree
        // revalidation (WebUI RightPanel gitStamp).
        store.onFileActivity = { [weak self] in
            self?.explorer.noteFileActivity()
        }
        if !stopped {
            stores[sessionId] = store
            store.start()
        }
        return store
    }

    /// Keeps only the selected session's store streaming. Background
    /// stores keep their UI state (drafts, transcript rows) but pause
    /// their event loops: every started store otherwise pins a stream
    /// connection and a server-side subscriber for the rest of the app's
    /// lifetime, so a long clicking session accumulates one live stream
    /// per visited session.
    func setActive(_ sessionId: String?) {
        for (id, store) in stores where id != sessionId {
            store.pause()
        }
    }

    func reloadActiveApprovalMode(force: Bool = false) {
        for store in stores.values where store.isStreaming {
            store.reloadApprovalMode(force: force)
        }
    }

    // MARK: Session commands

    /// Open an unused session in this workspace, or create one if none remains.
    /// The shared gate covers both discovery and creation across all entry points.
    func newSession(
        workspaceId: String? = nil, preferredSessionId: String? = nil, whileCurrent: () -> Bool = { true },
    ) async throws -> String? {
        guard !stopped, !isCreatingSession, pendingMembershipChanges == 0 else { return nil }
        isCreatingSession = true
        defer { isCreatingSession = false }

        let revision = sessionOpeningRevision
        func canOpen() -> Bool {
            !stopped && !Task.isCancelled && revision == sessionOpeningRevision && whileCurrent()
        }
        let target = workspaceId ?? defaultWorkspace?.id
        let shareRevisions = stores.mapValues(\.publicLinkRevision)
        // A sidebar page may be stale, still loading, or showing archived rows.
        // Ask for active rows in the target workspace only (nil means server default).
        guard let rows = try await fetchSessions(workspaceId: target, archived: false, whileCurrent: canOpen),
              canOpen() else { return nil }
        let candidates = rows.filter { row in
            (target == nil || row.workspaceId == target) && canReuse(row)
                && (stores[row.id]?.publicLinkRevision ?? 0) == (shareRevisions[row.id] ?? 0)
        }
        let existing = candidates.first { $0.id == preferredSessionId }
            ?? candidates.first { stores[$0.id]?.hasComposerDraft == true }
            ?? candidates.first
        if let existing {
            return showActiveSession(existing)
        }

        let response = try await api.createSession(workspaceId: target)
        guard !stopped else { return nil }
        knownEmptyRootIds.insert(response.sessionId)
        guard canOpen() else {
            // The server kept the session, but a later navigation owns the window.
            scheduleSessionsRefresh()
            return nil
        }
        let now = Date()
        return showActiveSession(SessionSummary(
            id: response.sessionId,
            version: 0,
            createdAt: now,
            updatedAt: now,
            workspaceId: response.workspaceId ?? target,
            state: response.state,
            modelName: nil,
            turnCount: 0,
            title: nil,
            parentSessionId: nil,
            hasShare: false,
        ))
    }

    private func canReuse(_ session: SessionSummary) -> Bool {
        session.isUnusedAndPrivate
            && (session.state == "idle" || (session.state == "closed" && knownEmptyRootIds.contains(session.id)))
            && stores[session.id]?.canReuseAsEmptySession != false
    }

    private func showActiveSession(_ session: SessionSummary) -> String {
        knownEmptyRootIds.insert(session.id)
        if let store = stores[session.id], store.connection == .drained || store.state == .closed {
            // Explicitly reopening a verified draft after a server restart must
            // reconnect the cached store, not discard its composer text.
            store.pause()
        }
        let alreadyListed = !sessionsAreArchived && sessions.contains { $0.id == session.id }
        if showArchived || !alreadyListed {
            // A pending archived listing or a list started before creation
            // cannot overwrite the row we just opened.
            sessionsRequest += 1
            isLoading = false
            showArchived = false
            if sessionsAreArchived {
                sessions = []
                sessionsAreArchived = false
            }
            if !alreadyListed {
                sessions.insert(session, at: 0)
            }
            scheduleSessionsRefresh()
        }
        return session.id
    }

    /// An in-flight lookup must not act on rows sampled before a local archive
    /// or delete. Routine polling does not invalidate the lookup.
    private func changeSessionMembership(_ change: () async throws -> Void) async throws {
        sessionOpeningRevision += 1
        pendingMembershipChanges += 1
        defer { pendingMembershipChanges -= 1 }
        try await change()
    }

    @discardableResult
    func deleteSession(
        _ sessionId: String,
        reload: Bool = true,
        onDeleted: (@MainActor (Set<String>) -> Void)? = nil,
    ) async -> Bool {
        guard !stopped else { return false }
        // The backend cascades the delete to every sub-agent session the
        // target spawned (directly or transitively); tear their live
        // stores down alongside the target's.
        let doomed = descendantIds(of: sessionId)
        do {
            try await changeSessionMembership { try await api.deleteSession(sessionId) }
            guard !stopped else { return false }
            // Detach UI selection AFTER DELETE succeeds and BEFORE stores are removed
            // or loadSessions() suspends, preventing both zombie stores and lost selection on failure.
            onDeleted?(doomed)
            knownEmptyRootIds.subtract(doomed)
            for id in doomed {
                stores[id]?.stop()
                stores[id] = nil
            }
            if reload {
                await loadSessions()
            }
            return true
        } catch {
            if !stopped {
                loadError = error.localizedDescription
            }
            return false
        }
    }

    /// Transitive sub-agent closure of a session (root included), resolved
    /// over the loaded summaries' parent links — mirrors the backend's
    /// delegation-edge cascade. Paginated listings make this a lower bound.
    func descendantIds(of root: String) -> Set<String> {
        var seen: Set<String> = [root]
        var frontier = [root]
        while !frontier.isEmpty {
            var next: [String] = []
            for current in frontier {
                for session in sessions where session.parentSessionId == current && !seen.contains(session.id) {
                    seen.insert(session.id)
                    next.append(session.id)
                }
            }
            frontier = next
        }
        return seen
    }

    /// Archives a session (it leaves the default listing; the WebUI's
    /// sidebar shows it only in the archived view).
    func archiveSession(_ sessionId: String, reload: Bool = true) async -> Bool {
        await setSessionArchived(sessionId, archived: true, reload: reload)
    }

    private func setSessionArchived(_ sessionId: String, archived: Bool, reload: Bool = true) async -> Bool {
        guard !stopped else { return false }
        do {
            try await changeSessionMembership { try await api.archiveSession(sessionId, archived: archived) }
            guard !stopped else { return false }
            if reload {
                await loadSessions()
            }
            return true
        } catch {
            if !stopped {
                loadError = error.localizedDescription
            }
            return false
        }
    }

    // MARK: Workspace commands

    func addWorkspace(rootPath: String, name: String) async throws -> Workspace? {
        guard !stopped else { return nil }
        // The server canonicalizes the path and reuses an existing registration,
        // including its original name. The POST response lacks list-only metadata.
        let workspace = try await api.registerWorkspace(rootPath: rootPath, name: name)
        guard !stopped else { return nil }
        if let index = workspaces.firstIndex(where: { $0.id == workspace.id }) {
            let previous = workspaces[index]
            workspaces[index] = Workspace(
                id: workspace.id, name: workspace.name, rootPath: workspace.rootPath,
                sessionCount: workspace.sessionCount ?? previous.sessionCount,
                isDefault: workspace.isDefault ?? previous.isDefault,
            )
        } else {
            workspaces.insert(workspace, at: 0)
        }
        refreshWorkspacesAfterMutation()
        return workspace
    }

    private func refreshWorkspacesAfterMutation() {
        // A listing started before a successful mutation can otherwise undo it.
        workspacesRequest += 1
        workspacesNeedRefresh = true
        Task { await loadWorkspaces(reportErrors: false) }
    }

    func deleteWorkspace(_ workspaceId: String) async -> Bool {
        guard !stopped else { return false }
        do {
            try await changeSessionMembership { try await api.deleteWorkspace(workspaceId) }
            guard !stopped else { return false }
            workspaces.removeAll { $0.id == workspaceId }
            // The server cascades the deletion to the workspace's sessions.
            sessionsRequest += 1
            isLoading = false
            knownEmptyRootIds.subtract(sessions.lazy.filter { $0.workspaceId == workspaceId }.map(\.id))
            sessions.removeAll { $0.workspaceId == workspaceId }
            for (id, store) in stores where store.workspaceId == workspaceId {
                store.stop()
                stores[id] = nil
                knownEmptyRootIds.remove(id)
            }
            refreshWorkspacesAfterMutation()
            scheduleSessionsRefresh()
            return true
        } catch {
            if !stopped {
                loadError = error.localizedDescription
            }
            return false
        }
    }
}
