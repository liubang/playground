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

/// Session content below the shared window toolbar.
///
/// Each pane reads only the SessionStore properties it needs, so a
/// streaming draft frame doesn't rebuild the toolbar or status bar.
struct ChatView: View {
    let store: SessionStore
    var version: String = ""
    /// Model catalog for the composer picker (SessionListStore.models).
    var models: [MetaModels.ModelInfo] = []
    var gutter: CGFloat = Theme.conversationGutter
    var archived = false
    var inspectorOverlaysContent = false
    var reviewRequest = 0
    var gitChangeCount = 0
    var onOpenFileDiff: ((String) -> Void)?
    var onOpenWorkspaceFile: ((String) -> Void)?
    @Binding var viewMode: SessionViewMode
    @State private var locateRequest: LocateRequest?
    @State private var traceTarget: TraceTarget?
    @State private var openedExecution = false
    @State private var editorFocused = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        sessionContent
            .disabled(inspectorOverlaysContent)
            .allowsHitTesting(!inspectorOverlaysContent)
            .accessibilityHidden(inspectorOverlaysContent)
            .background(Theme.bg0)
            .onChange(of: viewMode, initial: true) { oldMode, mode in
                if mode != .chat {
                    openedExecution = true
                } else if oldMode != .chat, !archived, !store.readOnly, !inspectorOverlaysContent {
                    store.focusComposer()
                }
            }
    }

    @ViewBuilder private var connectionBanner: some View {
        switch store.connection {
        case let .offline(attempt):
            connectionBannerStrip(
                icon: "wifi.exclamationmark",
                tint: Theme.warningText,
                message: "连接中断，正在尝试第 \(attempt) 次重新连接…",
            )
        case .drained:
            connectionBannerStrip(
                icon: "wifi.slash",
                tint: Theme.errorText,
                message: "服务器已停止响应，会话暂时只读。",
            )
        case .live, .connecting:
            EmptyView()
        }
    }

    private func connectionBannerStrip(icon: String, tint: Color, message: String) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.system(size: Theme.textXs, weight: .medium))
                    .foregroundStyle(Theme.fg)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                CompactActionButton(title: "立即重连", systemImage: "arrow.clockwise") {
                    Task { await store.refresh() }
                }
            }
            .padding(.horizontal, Theme.moduleInset)
            .padding(.vertical, 6)
            .background(tint.opacity(0.08))
            Hairline(axis: .horizontal)
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
        .animation(reduceMotion ? nil : Theme.springSnappy, value: store.connection)
    }

    private var sessionContent: some View {
        VStack(spacing: 0) {
            connectionBanner
            ZStack {
                // Keep the transcript mounted to preserve its scroll position across view switches.
                TranscriptView(
                    store: store, locateRequest: $locateRequest, isReading: viewMode == .chat,
                    gutter: gutter, archived: archived, reviewRequest: reviewRequest,
                    editorFocused: editorFocused, gitChangeCount: gitChangeCount,
                    onOpenFileDiff: onOpenFileDiff, onOpenWorkspaceFile: onOpenWorkspaceFile,
                )
                .opacity(viewMode == .chat ? 1 : 0)
                .disabled(viewMode != .chat)
                .allowsHitTesting(viewMode == .chat)
                .accessibilityHidden(viewMode != .chat)
                if openedExecution || viewMode != .chat {
                    SessionExecutionView(store: store, mode: $viewMode, traceTarget: $traceTarget) { location in
                        locateRequest = .trace(location)
                        viewMode = .chat
                    }
                    .opacity(viewMode == .chat ? 0 : 1)
                    .accessibilityHidden(viewMode == .chat)
                    .allowsHitTesting(viewMode != .chat)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Keep ComposerView mounted when switching Chat ↔ Trace/Maze so
            // PlanPanel state (expanded/retired/elapsed) survives tab switches.
            if archived || store.readOnly {
                if viewMode == .chat {
                    Label(
                        archived ? "已归档会话 · 只读" : "子代理会话 · 只读",
                        systemImage: archived ? "archivebox" : "lock",
                    )
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.muted)
                    .padding(.horizontal, Theme.chromeInset)
                    .padding(.vertical, 7)
                    .background(Theme.bg2, in: Capsule())
                    .conversationColumn(gutter: gutter)
                    .padding(.vertical, 8)
                }
            } else {
                ComposerView(
                    store: store, models: models, gutter: gutter,
                    isActive: viewMode == .chat, editorFocused: $editorFocused,
                )
                .opacity(viewMode == .chat ? 1 : 0)
                .frame(height: viewMode == .chat ? nil : 0)
                .disabled(viewMode != .chat)
                .allowsHitTesting(viewMode == .chat)
                .accessibilityHidden(viewMode != .chat)
            }
            StatusBarView(
                store: store, version: version, gutter: gutter,
                showsInputHints: viewMode == .chat && !archived && !store.readOnly,
            )
        }
    }
}

enum SessionViewMode: Hashable {
    case chat, trace, maze
}

private struct SessionExecutionView: View {
    let store: SessionStore
    @Binding var mode: SessionViewMode
    @Binding var traceTarget: TraceTarget?
    let locateInChat: (TraceConversationLocation) -> Void

    @State private var mazeStore: MazeStore
    @State private var observedActivity: Int
    @Namespace private var modeNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(store: SessionStore, mode: Binding<SessionViewMode>, traceTarget: Binding<TraceTarget?>,
         locateInChat: @escaping (TraceConversationLocation) -> Void)
    {
        self.store = store
        _mode = mode
        _traceTarget = traceTarget
        self.locateInChat = locateInChat
        _mazeStore = State(initialValue: MazeStore { try await store.maze() })
        _observedActivity = State(initialValue: store.activityGeneration)
    }

    var body: some View {
        let isActive = mode != .chat
        let activity = isActive ? store.activityGeneration : nil
        VStack(spacing: 0) {
            if isActive {
                HStack(spacing: 4) {
                    NavigationTab(
                        selected: mode == .trace,
                        selectionNamespace: modeNamespace,
                        selectionKey: "exec-mode",
                        action: { mode = .trace },
                    ) {
                        Label("时间线", systemImage: "list.bullet.rectangle")
                    }
                    NavigationTab(
                        selected: mode == .maze,
                        selectionNamespace: modeNamespace,
                        selectionKey: "exec-mode",
                        action: { mode = .maze },
                    ) {
                        Label("执行图", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                }
                .animation(reduceMotion ? nil : Theme.springSnappy, value: mode)
                .padding(.horizontal, Theme.moduleInset)
                .frame(maxWidth: .infinity, minHeight: Theme.paneToolbarHeight, alignment: .leading)
                .background(Theme.panelSurface)
                Hairline(axis: .horizontal)
            }
            ZStack {
                SessionTraceView(store: store, mazeStore: mazeStore, isActive: mode == .trace,
                                 locateInChat: locateInChat, target: $traceTarget)
                SessionMazeView(store: store, mazeStore: mazeStore, isActive: mode == .maze) { target in
                    traceTarget = target
                    mode = .trace
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: isActive) {
            guard isActive, !Task.isCancelled else { return }
            let lifecycle = mazeStore.activate()
            defer { mazeStore.cancel(lifecycle: lifecycle) }
            observedActivity = store.activityGeneration
            mazeStore.requestRefresh()
            // Backstop for an idle event stream during a long-running tool.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled, store.isBusy {
                    mazeStore.requestRefresh()
                }
            }
        }
        .task(id: activity) {
            guard let activity, activity != observedActivity else { return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            observedActivity = activity
            mazeStore.requestRefresh()
        }
    }
}

private enum LocateRequest: Equatable {
    case trace(TraceConversationLocation)
    case tool(runId: String, callId: String)
    case liveTool(callId: String, processID: String, runId: String?)
}

// MARK: - Live activity

@MainActor
final class ProgressLayoutObserver {
    enum Region: Hashable {
        case shortcut, process(String), liveTool(String)
        case requestShortcut, latestShortcut
    }

    let report: (Region, CGRect) -> Void

    init(_ report: @escaping (Region, CGRect) -> Void) {
        self.report = report
    }
}

extension EnvironmentValues {
    @Entry var progressLayoutObserver: ProgressLayoutObserver? = nil
}

private struct ObserveProgressLayout: ViewModifier {
    let region: ProgressLayoutObserver.Region?
    @Environment(\.progressLayoutObserver) private var observer

    func body(content: Content) -> some View {
        if let observer, let region {
            content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { observer.report(region, $0) }
                .onDisappear { observer.report(region, .null) }
        } else {
            content
        }
    }
}

private struct TranscriptDockButton<Label: View>: View {
    var tint: Color = Theme.muted
    let action: () -> Void
    @ViewBuilder let label: Label
    @FocusState private var focused: Bool
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            label
                .font(.system(size: Theme.textSm, weight: .medium))
                .foregroundStyle(tint)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(minWidth: 30, minHeight: 30)
                .background(hovered || focused ? Theme.bg2 : Theme.panelSurface, in: Capsule())
                .controlOutline(in: Capsule(), focused: focused, border: Theme.borderStrong)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { hovered = $0 }
        .shadow(color: .black.opacity(0.22), radius: 4, y: 2)
    }
}

private struct LiveActivityLabel: View {
    let activity: LiveTurnActivity

    var body: some View {
        switch activity {
        case .synchronizing:
            status("正在同步执行状态…", icon: "arrow.trianglehead.clockwise")
        case .disconnected:
            status("连接已断开", icon: "wifi.slash", tint: Theme.warningText)
        case .preparing:
            status("正在准备本轮请求…", icon: "circle.dotted")
        case .callingModel:
            status("正在调用模型…", icon: "cpu")
        case .compacting:
            status(LoomCopy.compactingContext, icon: "arrow.down.right.and.arrow.up.left")
        case .coordinatingTools:
            status("正在调度工具…", icon: "gearshape")
        case .working:
            status(LoomCopy.running, icon: "circle.dotted")
        case .stopping:
            status(LoomCopy.stopping, icon: "stop.circle", tint: Theme.warningText)
        case .reviewingPermissions:
            status(LoomCopy.reviewingPermissions, icon: "shield")
        case let .awaitingApproval(_, target):
            status(LoomCopy.awaitingApproval, icon: "shield", detail: target, tint: Theme.warningText)
        case let .awaitingAnswer(_, text):
            status(LoomCopy.awaitingAnswer, icon: "questionmark.circle", detail: text, tint: Theme.warningText)
        case let .retrying(rateLimited, retryAt):
            let title = rateLimited ? "模型请求受限" : "正在重试模型请求…"
            if let retryAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let seconds = max(0, Int(retryAt.timeIntervalSince(context.date).rounded(.up)))
                    status(title, icon: "clock", detail: seconds > 0 ? "\(seconds) 秒后重试" : "等待重试",
                           tint: Theme.warningText)
                }
            } else {
                status(title, icon: "clock", tint: Theme.warningText)
            }
        case let .executing(execution, additional):
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let seconds = max(0, Int(context.date.timeIntervalSince(execution.startedAt)))
                let detail = [execution.target, additional > 0 ? "另有 \(additional) 个工具运行中" : nil, "\(seconds) 秒"]
                    .compactMap(\.self).joined(separator: " · ")
                status(ToolMeta.verb(for: execution.name), icon: ToolMeta.icon(for: execution.name), detail: detail)
                    .help(detail.isEmpty ? execution.name : "\(execution.name) · \(detail)")
            }
        }
    }

    private func status(_ title: String, icon: String, detail: String? = nil, tint: Color = Theme.hint) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: Theme.textSm, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(title)
                .fontWeight(.medium)
                .foregroundStyle(Theme.fg)
                .layoutPriority(1)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .foregroundStyle(Theme.muted)
                    .truncationMode(.middle)
                    .monospacedDigit()
                    .help(detail)
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Session toolbar items

struct WorkspaceInspectorButton: View {
    let isOpen: Bool
    let changeCount: Int
    let action: () -> Void

    private var title: String {
        isOpen ? "隐藏工作区面板" : "显示工作区面板"
    }

    var body: some View {
        GhostButton(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "sidebar.right")
                    .foregroundStyle(isOpen ? Theme.primaryText : Theme.hint)
                if changeCount > 0 {
                    Text(changeCount, format: .number)
                        .font(.system(size: Theme.textXs, weight: .medium).monospacedDigit())
                        .foregroundStyle(Theme.hint)
                }
            }
            .fixedSize()
        }
        .help("\(title)（⌥⌘0）")
        .accessibilityLabel(title)
        .accessibilityValue(changeCount > 0 ? "\(changeCount) 个文件有变更" : "")
    }
}

struct SessionToolbarItems: View {
    let store: SessionStore
    var sessionTitle: String?
    var workspaceName: String?
    var archived: Bool
    @Binding var viewMode: SessionViewMode
    let lastExecutionMode: SessionViewMode
    let onReviewRequests: () -> Void

    @State private var updatingShareLink = false
    @Namespace private var toolbarTabNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            titleCluster
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .windowDragSurface()

            HStack(spacing: 3) {
                if !archived, !store.readOnly, store.pendingRequestCount > 0 {
                    reviewButton
                }
                navigation
                shareButton
                sessionMenu
            }
            .fixedSize()
        }
    }

    private var titleCluster: some View {
        HStack(spacing: 4) {
            WindowToolbarTitle(title: displayTitle, workspaceName: workspaceName ?? LoomCopy.defaultWorkspace)
            statusIcons
        }
    }

    private var navigation: some View {
        HStack(spacing: 2) {
            NavigationTab(
                selected: viewMode == .chat,
                placement: .window,
                selectionNamespace: toolbarTabNamespace,
                selectionKey: "session-mode",
                action: { viewMode = .chat },
            ) {
                Text("会话")
            }
            NavigationTab(
                selected: viewMode != .chat,
                placement: .window,
                selectionNamespace: toolbarTabNamespace,
                selectionKey: "session-mode",
                action: { viewMode = lastExecutionMode },
            ) {
                Text("执行")
            }
            .help("查看时间线和执行图")
        }
        .animation(reduceMotion ? nil : Theme.springSnappy, value: viewMode == .chat)
        .padding(.horizontal, 2)
        .background(Theme.panelSurface, in: .rect(cornerRadius: Theme.radiusMd))
    }

    private var reviewButton: some View {
        GhostButton(
            hoverColor: Theme.warningText, hoverBackground: Theme.warning.opacity(0.10), action: onReviewRequests,
        ) {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.bubble")
                Text(store.pendingRequestCount, format: .number).monospacedDigit()
            }
            .foregroundStyle(Theme.warningText)
            .fixedSize()
        }
        .help(reviewTitle)
        .accessibilityLabel(reviewTitle)
    }

    private var shareButton: some View {
        GhostButton(action: confirmShare) {
            Group {
                if updatingShareLink {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "square.and.arrow.up")
                }
            }
            .frame(width: 14, height: 14)
            .accessibilityHidden(true)
        }
        .disabled(updatingShareLink)
        .help(updatingShareLink ? "正在更新公开链接…" : "复制此会话的公开只读链接")
        .accessibilityLabel("分享会话")
        .accessibilityValue(updatingShareLink ? "正在更新公开链接" : "")
    }

    private var sessionMenu: some View {
        ToolbarOverflowMenu(title: "更多会话操作") {
            Button("复制会话 ID") {
                copy(store.sessionId)
                ToastCenter.shared.post("已复制会话 ID", info: true)
            }
            Button("下轮压缩上下文") {
                viewMode = .chat
                Task { await store.requestCompaction() }
            }
            .disabled(archived || store.readOnly || store.state != .idle)
            Divider()
            Button("撤销公开链接…", role: .destructive, action: confirmUnshare)
                .disabled(updatingShareLink)
        }
    }

    private var statusIcons: some View {
        HStack(spacing: 2) {
            if store.readOnly {
                SessionToolbarStatus(tint: Theme.warningText, text: "子代理 · 只读", symbol: "lock", detail: store.readOnlyTitle)
            } else if archived {
                SessionToolbarStatus(tint: Theme.warningText, text: "已归档 · 只读", symbol: "archivebox")
            }
            turnStatus
            connectionStatus
        }
        .fixedSize()
    }

    private var displayTitle: String {
        if let sessionTitle, !sessionTitle.isEmpty {
            return sessionTitle
        }
        return archived ? "未命名会话" : LoomCopy.newSession
    }

    private var reviewTitle: String {
        if store.pendingRequestCount > 1 {
            return "处理 \(store.pendingRequestCount) 项请求"
        }
        return store.pendingApprovals.isEmpty ? "回答问题" : "处理审批"
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func confirmShare() {
        ConfirmCenter.shared.ask(ConfirmRequest(
            title: "分享此会话？",
            message: "任何获得链接的人都能查看此会话及其工具输出。",
            confirmTitle: "复制公开链接",
            danger: false,
        ) { updateShareLink(revoke: false) })
    }

    private func confirmUnshare() {
        ConfirmCenter.shared.ask(ConfirmRequest(
            title: "撤销公开链接？",
            message: "撤销后，公开链接会立即失效。",
            confirmTitle: "撤销链接",
        ) { updateShareLink(revoke: true) })
    }

    private func updateShareLink(revoke: Bool) {
        guard !updatingShareLink else { return }
        updatingShareLink = true
        Task {
            defer { updatingShareLink = false }
            do {
                if revoke {
                    try await store.revokeShare()
                    ToastCenter.shared.post("已撤销公开链接", info: true)
                } else {
                    let link = try await store.shareLink()
                    copy(link)
                    ToastCenter.shared.post("已复制公开只读链接", info: true)
                }
            } catch {
                let operation = revoke ? "撤销" : "创建"
                ToastCenter.shared.post("无法\(operation)公开链接：\(error.localizedDescription)")
            }
        }
    }

    /// In chat the activity dock already explains in-progress states.
    @ViewBuilder private var turnStatus: some View {
        switch store.state {
        case .running, .awaitingApproval:
            if viewMode != .chat, store.pendingRequestCount == 0 {
                if store.liveActivity == .reviewingPermissions {
                    SessionToolbarStatus(tint: Theme.hint, text: LoomCopy.reviewingPermissions, symbol: "shield")
                } else {
                    SessionToolbarStatus(tint: Theme.successText, text: LoomCopy.running, symbol: "bolt")
                }
            }
        case .cancelling where viewMode != .chat:
            SessionToolbarStatus(tint: Theme.warningText, text: LoomCopy.stopping, symbol: "stop.circle")
        case .closed where !archived:
            SessionToolbarStatus(tint: Theme.muted, text: "已关闭", symbol: "checkmark")
        case .fatal:
            SessionToolbarStatus(tint: Theme.errorText, text: "会话出错", symbol: "exclamationmark.circle")
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var connectionStatus: some View {
        switch store.connection {
        case .live:
            EmptyView()
        case .connecting:
            SessionToolbarStatus(tint: Theme.muted, text: LoomCopy.connecting, symbol: "link")
        case let .offline(attempt):
            SessionToolbarStatus(tint: Theme.warningText, text: "正在重新连接…", symbol: "wifi.exclamationmark",
                                 detail: "正在尝试第 \(attempt) 次重新连接")
        case .drained:
            SessionToolbarStatus(tint: Theme.errorText, text: "服务器已停止", symbol: "wifi.slash")
        }
    }
}

/// Keep exceptional states visible without adding a metadata row.
private struct SessionToolbarStatus: View {
    let tint: Color
    let text: String
    let symbol: String
    var detail: String?

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: ControlDensity.toolbar.glyphSize, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: 18, height: ControlDensity.toolbar.minHeight)
            .help(detail.flatMap { $0.isEmpty ? nil : "\(text)\n\($0)" } ?? text)
            .accessibilityLabel(text)
            .accessibilityHint(detail ?? "")
    }
}

// MARK: - Transcript

private struct TranscriptView: View {
    /// The same ID can move from the fallback tool to the draft or saved row.
    private struct ApprovalAnchor: Equatable {
        enum Placement: Equatable {
            case message(String)
            case draft
            case fallback
        }

        let id: String
        let placement: Placement
    }

    let store: SessionStore
    @Binding var locateRequest: LocateRequest?
    var isReading: Bool
    var gutter: CGFloat
    var archived: Bool
    var reviewRequest: Int
    var editorFocused: Bool
    var gitChangeCount = 0
    var onOpenFileDiff: ((String) -> Void)?
    var onOpenWorkspaceFile: ((String) -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var canInteract: Bool {
        !archived && !store.readOnly
    }

    private enum PendingAnchor: Equatable {
        case approval(ApprovalAnchor)
        case question(String)

        var target: TranscriptScrollTarget.Target {
            switch self {
            case let .approval(anchor): .approval(anchor.id)
            case let .question(id): .question(id)
            }
        }

        var title: String {
            switch self {
            case .approval: "查看待审批"
            case .question: "查看待回答"
            }
        }

        var symbol: String {
            switch self {
            case .approval: "exclamationmark.shield"
            case .question: "questionmark.circle"
            }
        }

        var tint: Color {
            switch self {
            case .approval: Theme.warningText
            case .question: Theme.primaryText
            }
        }
    }

    private func approvalAnchor(_ approval: ApprovalRequestedPayload) -> ApprovalAnchor {
        let placement: ApprovalAnchor.Placement = if let rowId = store.transcript.pendingApprovalRows[approval.approvalId] {
            .message(rowId)
        } else if store.draft?.toolModels[approval.callId]?.approvals.pending.contains(approval) == true {
            .draft
        } else {
            .fallback
        }
        return ApprovalAnchor(id: approval.scrollId, placement: placement)
    }

    private var pendingAnchors: [PendingAnchor] {
        guard canInteract else { return [] }
        return store.pendingApprovals.map { .approval(approvalAnchor($0)) }
            + store.pendingQuestions.map { .question($0.id) }
    }

    private enum ProgressShortcut {
        case tool(String)
        case process(String)

        var title: String {
            switch self {
            case .tool: "定位运行中的工具"
            case .process: "定位执行过程"
            }
        }

        var symbol: String {
            switch self {
            case .tool: "scope"
            case .process: "slider.horizontal.3"
            }
        }
    }

    private var progressShortcut: ProgressShortcut? {
        guard isReading, store.isBusy, !targetVisibility.hasVisibleLiveTool,
              let processID = store.currentProcessID else { return nil }
        if case let .executing(execution, _) = store.liveActivity,
           store.draft?.toolModels[execution.callId]?.status == .running
        {
            return .tool(execution.callId)
        }
        return visibleProgressID == processID ? nil : .process(processID)
    }

    private var approvalActions: ToolApprovalActions? {
        guard canInteract else { return nil }
        let visibleApproval = store.pendingApprovals.first.map { targetVisibility.contains(.approval($0.scrollId)) } == true
        return ToolApprovalActions(
            shortcutsEnabled: isReading && visibleApproval && !editorFocused
                && !WindowTextInputTracker.shared.isTextInputFocused
                && store.pendingRequestCount == 1
                && ConfirmCenter.shared.current == nil,
            resolvingIds: store.resolvingApprovalIds,
            resolve: { request, decision in
                Task { await store.resolveApproval(request, decision: decision) }
            },
        )
    }

    /// Tracks the bottom sentinel in window coordinates. SwiftUI's eager
    /// transcript rows do not get viewport-based appearance callbacks.
    @State private var awayFromBottom = false
    /// A short turn near the end may not be able to scroll all the way to the top.
    @State private var selectedTurnID: String?
    @State private var isJumpingToTurn = false
    /// Explicit scrolls can transiently move away from the bottom.
    /// Keep following an inline approval (then the tail) until the user scrolls.
    @State private var requestScroll: TranscriptScrollRequest?
    @State private var observesProcessInput = false
    @State private var toolRevealRequest: ToolRevealRequest?
    @State private var draftRevealRequest: ToolRevealRequest?
    @State private var locateSequence: UInt64 = 0
    @State private var locateTask: Task<Void, Never>?
    @State private var locatingRowID: String?
    @State private var progressScroll: TranscriptScrollRequest?
    @State private var visibleProgressID: String?
    @State private var targetVisibility = TranscriptTargetVisibility()
    @State private var scrollFrame: CGRect = .zero
    @State private var sentinelMinY: CGFloat = 0
    /// Global minY of the sentinel at the content's TOP edge: the
    /// demand signal for growing the history window while the user
    /// reads upward (see the backfill loop).
    @State private var topSentinelMinY: CGFloat = 0
    /// In-conversation find bar (⌘F).
    @State private var searchOpen = false
    @State private var searchFocusToken = 0
    @State private var searchQuery = ""
    @State private var debouncedSearchQuery = ""
    @State private var searchMatchIndex = 0

    private func updateFollowingBottom() {
        if isReading {
            store.setTranscriptFollowingBottom(
                requestScroll != nil || (!awayFromBottom && !isJumpingToTurn && progressScroll == nil),
            )
        }
    }

    private func updateAwayFromBottom() {
        guard scrollFrame.height > 0, sentinelMinY != 0 else { return }
        // The 8pt tolerance absorbs fractional pinning and rubber-banding.
        awayFromBottom = sentinelMinY > scrollFrame.maxY + 8
        updateFollowingBottom()
    }

    private func didRevealTail(_ revision: UUID) {
        guard requestScroll?.revision == revision else { return }
        requestScroll = nil
        updateFollowingBottom()
    }

    /// The user is within ~240pt of the rendered content's top edge —
    /// pressing against it means they want OLDER history, so the
    /// backfill may grow the window even while away from the bottom.
    private var nearRenderedTop: Bool {
        topSentinelMinY > scrollFrame.minY - 240
    }

    /// Progressive history rendering: cold-open layout is linear in
    /// materialized rows (~5.7ms/row on a 120-row production session —
    /// 683ms materializing everything vs 164ms for the newest 30,
    /// PerfBenchmarksTests.testBenchRealSnapshotFirstLayout). First paint
    /// shows the newest rows (what the bottom anchor displays anyway),
    /// older rows backfill upward in small batches so a long session's
    /// open never blocks the main thread in one giant layout pass. Rows
    /// appended during a turn land inside the tail window by
    /// construction — streaming is never clipped.
    private static let firstPaintRows = 30
    private static let backfillBatch = 6
    @State private var tailWindow = firstPaintRows
    /// While true the transcript renders only the newest tailWindow
    /// rows; the backfill task flips it once the window covers the
    /// whole history. Without the flag a row appended after backfill
    /// completion (count > tailWindow) would clip the OLDEST row off
    /// the suffix window.
    @State private var backfilling = true

    private var visibleRows: ArraySlice<TranscriptModel.Row> {
        let rows = store.projectedRows
        guard backfilling else { return rows[...] }
        // A steer can append a row while a jump is waiting for SwiftUI to lay
        // out its target. Keep the target mounted until the jump settles.
        let pinnedCount = locatingRowID.flatMap { id in rows.firstIndex { $0.id == id } }.map { rows.count - $0 } ?? 0
        return rows.suffix(max(tailWindow, pinnedCount))
    }

    var body: some View {
        let turns = store.transcript.turnIndex
        let requests = pendingAnchors
        let hiddenRequests = requests.filter { !targetVisibility.contains($0.target) }
        let shortcut = requests.isEmpty ? progressShortcut : nil
        let tailRequest = requestScroll.flatMap { $0.target == .bottom ? $0.revision : nil }
        let locating = locateTask != nil || progressScroll != nil
        let canFollowTail = !locating && (requestScroll == nil || tailRequest != nil)
        let preservesReadingPosition = isReading && awayFromBottom && requestScroll == nil && !locating
        let searchMatches = searchOpen ? TranscriptSearchMatcher.matches(for: debouncedSearchQuery, in: store.transcript.rows) : []
        let activeSearchMatch = searchMatches.isEmpty ? nil : searchMatches[min(searchMatchIndex, searchMatches.count - 1)]
        let progressLiveToolVisible = if case let .liveTool(id) = progressScroll?.target {
            targetVisibility.contains(.liveTool(id))
        } else {
            false
        }
        let progressTargetMissing = switch progressScroll?.target {
        case let .process(id): !store.projectedRows.contains { $0.id == id }
        case let .liveTool(id): !store.isBusy || !store.showsLiveProcess || store.draft?.toolModels[id]?.status != .running
        default: false
        }
        ScrollViewReader { proxy in
            ScrollView {
                // NOT LazyVStack: a lazy container estimates unmaterialized
                // row heights, and with .defaultScrollAnchor(.bottom) the
                // estimate error pins the scroll position to a region the
                // stack never materializes — the transcript renders as a
                // persistent blank page (reproduced: 200 heavy rows, doc
                // estimated at 5.6k vs 214k real, viewport pure black until
                // the next content change). A plain VStack always reports
                // exact heights, so the bottom anchor tracks reliably.
                VStack(alignment: .leading, spacing: Theme.moduleGap + 8) {
                    // Top sentinel: approaching the rendered top edge
                    // is the demand signal that resumes the (paused)
                    // history backfill. It stays the VStack's first
                    // child as older rows insert BELOW it.
                    Color.clear
                        .frame(height: 1)
                        .onGeometryChange(for: CGRect.self) { proxy in
                            proxy.frame(in: .global)
                        } action: { frame in
                            topSentinelMinY = frame.minY
                        }

                    ForEach(Array(visibleRows.enumerated()), id: \.element.id) { index, row in
                        let isTurnBoundary = if case let .message(model) = row, model.message.opensTurn, index > 0 {
                            true
                        } else {
                            false
                        }
                        let isSearchFocused = activeSearchMatch?.rowId == row.id
                        transcriptRow(row, proxy: proxy)
                            .padding(.top, isTurnBoundary ? 10 : 0)
                            .overlay {
                                if isSearchFocused {
                                    RoundedRectangle(cornerRadius: Theme.radiusLg)
                                        .strokeBorder(Theme.focusRing, lineWidth: 1.5)
                                        .padding(-4)
                                        .allowsHitTesting(false)
                                }
                            }
                            .transformAnchorPreference(key: TranscriptRowBounds.self, value: .bounds) { anchors, bounds in
                                if preservesReadingPosition {
                                    anchors[row.id] = bounds
                                }
                            }
                    }

                    liveTranscriptTail
                    if let review = store.closingReview {
                        closingReview(review)
                    }

                    // Standalone questions stay at the turn's waiting point.
                    if canInteract {
                        ForEach(store.pendingQuestions, id: \.id) { question in
                            QuestionCard(
                                question: question,
                                answer: Binding(
                                    get: { store.questionDrafts[question.id] ?? QuestionAnswerDraft() },
                                    set: { store.setQuestionDraft($0, for: question) },
                                ),
                                submitting: store.isAnsweringQuestion(question),
                                error: store.questionAnswerErrors[question.id],
                            ) { selected, custom, skipped in
                                Task {
                                    await store.answerQuestion(
                                        question, selected: selected, customText: custom, skipped: skipped,
                                    )
                                }
                            }
                            .modifier(TranscriptScrollTarget(target: .question(question.id)))
                        }
                    }

                    if !store.isBusy, let feedback = store.turnFeedback {
                        TurnStatusView(
                            feedback: feedback,
                            failureDetails: store.visibleTurnFailure,
                            canContinue: canInteract && store.canContinueTurn,
                            canRestore: canInteract && store.canRestoreLastPrompt,
                            continueTurn: { store.prepareContinuation() },
                            restore: { store.restoreLastPrompt() },
                        )
                    }

                    Color.clear
                        .frame(height: 1)
                        .padding(.bottom, 12)
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.frame(in: .global).minY
                        } action: { minY in
                            sentinelMinY = minY
                            updateAwayFromBottom()
                        }
                }
                .padding(.top, Theme.gridStep)
                .conversationColumn(gutter: gutter)
                .environment(\.transcriptScrollRequest, progressScroll ?? requestScroll)
                .environment(\.transcriptTargetVisibility, isReading ? targetVisibility : nil)
                .backgroundPreferenceValue(TranscriptRowBounds.self) { anchors in
                    GeometryReader { geometry in
                        TranscriptInputObserver(
                            enabled: isReading && observesProcessInput,
                            readingLayout: TranscriptReadingLayout(
                                rows: anchors.mapValues { geometry[$0] },
                                tailWindow: tailWindow,
                                hasInlineApproval: !store.transcript.pendingApprovalRows.isEmpty,
                                currentProcessID: store.currentProcessID,
                            ),
                            tailRequest: tailRequest,
                            allowsTailFollowing: canFollowTail,
                            onTailRevealed: didRevealTail,
                            onScroll: cancelFollowingForManualScroll,
                            onSelection: { store.setTranscriptSelectingText($0) },
                        )
                    }
                }
            }
            // SwiftUI follows changes in transcript height; the native
            // observer also handles the viewport resizing around it.
            .defaultScrollAnchor(!awayFromBottom && canFollowTail ? .bottom : nil)
            .modifier(TranscriptUnderflowAlignment())
            .onChange(of: isReading) { _, reading in
                if !reading {
                    requestScroll = nil
                    clearTurnSelection()
                    cancelLocate()
                    store.setTranscriptSelectingText(false)
                } else {
                    updateAwayFromBottom()
                    if !awayFromBottom, let request = pendingAnchors.first {
                        revealRequest(request)
                    }
                }
            }
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                scrollFrame = frame
                updateAwayFromBottom()
            }
            .task(id: store.sessionId) {
                // History backfill: materialize older rows in small
                // batches (a batch costs a few ms of layout) until the
                // window covers the whole transcript. Session switches
                // recreate this view, restarting the window. The loop
                // also waits out the initial snapshot: on a cold open
                // the task starts before any rows exist, and exiting
                // then would pin the window at its first-paint size
                // forever. Completion flips `backfilling` so later
                // appends render in full instead of clipping the
                // oldest row off the suffix window.
                //
                // Growth is GATED ON THE READER'S POSITION: pinned at
                // the bottom the scroll anchor hides each insertion,
                // but while the user reads history an inserted batch
                // shifts the very rows under their eyes — so the
                // backfill pauses until they either return to the
                // bottom or press against the rendered top edge (the
                // demand signal for older rows; insertion there is
                // the expected "load more" behavior). A side benefit:
                // history nobody scrolls through is never
                // materialized at all (~5.7ms of layout per row).
                while !Task.isCancelled {
                    let count = store.projectedRows.count
                    let settled = store.hasLoaded || store.lastError != nil
                    if tailWindow >= count, settled {
                        break
                    }
                    // While gated (reading history, not at the top
                    // edge) poll slowly: resume latency doesn't
                    // matter, and a long read shouldn't keep a 24ms
                    // timer hot for the view's whole lifetime.
                    let gated = !isReading || isJumpingToTurn || (awayFromBottom && !nearRenderedTop)
                    try? await Task.sleep(for: .milliseconds(gated ? 200 : 24))
                    // Scrolling and snapshot updates can occur during the sleep.
                    guard !Task.isCancelled else { return }
                    if isReading, !isJumpingToTurn, tailWindow < store.projectedRows.count, !awayFromBottom || nearRenderedTop {
                        tailWindow += Self.backfillBatch
                    }
                }
                if !Task.isCancelled {
                    backfilling = false
                }
            }
            .overlay(alignment: .top) { scrollFade(fromTop: true) }
            .overlay(alignment: .bottom) { scrollFade(fromTop: false) }
            .overlay(alignment: .topTrailing) {
                if isReading, searchOpen {
                    TranscriptSearchBar(
                        query: $searchQuery,
                        focusToken: searchFocusToken,
                        matchCount: searchMatches.count,
                        currentIndex: min(searchMatchIndex, max(0, searchMatches.count - 1)),
                        onPrevious: { stepSearch(by: -1, in: searchMatches, proxy: proxy) },
                        onNext: { stepSearch(by: 1, in: searchMatches, proxy: proxy) },
                        onClose: closeSearch,
                    )
                    .padding(.top, 10)
                    .padding(.trailing, 16)
                }
            }
            .animation(reduceMotion ? nil : Theme.springSnappy, value: searchOpen)
            .overlay { transcriptPlaceholder }
            .overlayPreferenceValue(TranscriptTurnBounds.self) { anchors in
                if isReading, turns.count > 1 {
                    GeometryReader { viewport in
                        let activeID = if awayFromBottom, !isJumpingToTurn {
                            readingTurnID(in: turns, anchors: anchors, viewport: viewport)
                        } else {
                            selectedTurnID ?? turns.last?.id
                        }
                        TranscriptTurnRail(turns: turns, activeID: activeID, gutter: gutter) { id in
                            jumpToTurn(id, proxy: proxy)
                        }
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if isReading {
                    // Never let the dock change the viewport it measures.
                    navigationDock(hiddenRequests: hiddenRequests, progress: shortcut)
                        .padding(.bottom, 12)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .conversationColumn(gutter: gutter)
                }
            }
            .onChange(of: requests, initial: true) { previous, requests in
                guard isReading, canInteract else {
                    stopFollowingRequest()
                    return
                }
                if let target = requestScroll?.target, target.isPendingRequest {
                    // Keep tracking the selected request across draft → history;
                    // only choose another when that specific request resolves.
                    if let request = requests.first(where: { $0.target == target }) ?? requests.first {
                        if request.target != target || !previous.contains(request) {
                            revealRequest(request)
                        }
                    } else {
                        revealTail()
                    }
                } else if requestScroll == nil, !awayFromBottom, !locating,
                          let request = hiddenRequests.first
                {
                    revealRequest(request)
                }
            }
            .onChange(of: reviewRequest) { _, _ in
                guard isReading, let request = hiddenRequests.first ?? requests.first else { return }
                revealRequest(request)
            }
            .onChange(of: store.promptSubmissionRevision) { _, _ in
                guard isReading, canInteract else { return }
                clearTurnSelection()
                revealTail()
            }
            .onChange(of: locateRequest) { _, request in
                guard let request else { return }
                locateRequest = nil
                locate(request, proxy: proxy)
            }
            .onChange(of: turns.last?.id) { _, _ in
                if let selectedTurnID,
                   (!awayFromBottom && !isJumpingToTurn) || !turns.contains(where: { $0.id == selectedTurnID })
                {
                    clearTurnSelection()
                }
            }
            .onChange(of: visibleProgressID) { _, visibleID in
                // Only cancel when the user scrolls a previously off-screen process into view,
                // not synchronously when expanding an already-visible process disclosure.
                if let progressScroll, case let .process(id) = progressScroll.target, visibleID == id {
                    finishProgressScroll(progressScroll)
                }
            }
            .onChange(of: progressLiveToolVisible) { _, visible in
                if visible, let progressScroll, case .liveTool = progressScroll.target {
                    finishProgressScroll(progressScroll)
                }
            }
            .onChange(of: progressTargetMissing) { _, missing in
                if missing {
                    cancelLocate()
                    updateFollowingBottom()
                }
            }
            .onChange(of: store.sessionId) { _, _ in
                clearTurnSelection()
                stopFollowingRequest()
                cancelLocate()
                toolRevealRequest = nil
                draftRevealRequest = nil
                closeSearch()
            }
            .onReceive(NotificationCenter.default.publisher(for: .loomActivePaneFind)) { _ in
                guard isReading, ConfirmCenter.shared.current == nil else { return }
                withAnimation(reduceMotion ? nil : Theme.springSnappy) {
                    searchOpen = true
                }
                searchFocusToken &+= 1
            }
            .task(id: searchQuery) {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                debouncedSearchQuery = searchQuery
                searchMatchIndex = 0
                let updated = TranscriptSearchMatcher.matches(for: searchQuery, in: store.transcript.rows)
                if let first = updated.first {
                    jumpToSearchMatch(first, proxy: proxy)
                }
            }
            .onAppear {
                observesProcessInput = true
            }
            .onDisappear {
                observesProcessInput = false
                requestScroll = nil
                clearTurnSelection()
                store.setTranscriptSelectingText(false)
                cancelLocate()
                toolRevealRequest = nil
                draftRevealRequest = nil
            }
        }
    }

    @ViewBuilder private func transcriptRow(_ row: TranscriptModel.Row, proxy: ScrollViewProxy) -> some View {
        switch row {
        case let .process(process):
            processRow(process, proxy: proxy)
        case let .message(model):
            messageRow(model, id: row.id)
        case let .delivery(model):
            DeliveryRow(
                row: model,
                artifactLoader: { await store.artifactData($0) },
                onShowProcess: { callId in
                    guard let run = model.source.message.metadata?["run_id"] else { return }
                    if let callId {
                        locate(.tool(runId: run, callId: callId), proxy: proxy)
                    } else {
                        stopFollowingRequest()
                        store.setProcessExpanded(runId: run, expanded: true)
                        scrollToRow(model.source.message.id, proxy: proxy)
                    }
                },
            )
            .equatable()
            .id("chat-row-\(row.id)")
        case let .turnSummary(summary):
            closingReview(summary)
                .id("chat-row-\(row.id)")
        }
    }

    private func processRow(_ process: TranscriptModel.ProcessRowModel, proxy: ScrollViewProxy) -> some View {
        let summary = process.isLive ? store.currentProcessSummary :
            (process.runId.flatMap { store.transcript.processSummaries[$0] } ?? ProcessSummary(tools: [], durationMs: nil))
        return ProcessDisclosure(
            expanded: process.expanded, summary: summary,
            activity: process.isLive ? store.liveActivity : nil,
            toggle: {
                let previousCount = store.projectedRows.count
                if process.isLive {
                    store.setCurrentProcessExpanded(!process.expanded)
                } else if let run = process.runId {
                    store.setProcessExpanded(runId: run, expanded: !process.expanded)
                }
                if backfilling {
                    tailWindow += max(0, store.projectedRows.count - previousCount)
                }
                if !process.expanded, !awayFromBottom, requestScroll == nil {
                    // Opening a large group must not pin the viewport past
                    // the disclosure the user just clicked.
                    revealProcess(process.id)
                }
            },
            onLocate: { callId in
                if process.isLive {
                    locate(.liveTool(callId: callId, processID: process.id, runId: process.runId), proxy: proxy)
                } else if let run = process.runId {
                    locate(.tool(runId: run, callId: callId), proxy: proxy)
                }
            },
        )
        .background {
            if process.isLive, isReading, store.isBusy, process.id == store.currentProcessID {
                Color.clear
                    .onGeometryChange(for: Bool.self) { geometry in
                        guard let viewport = geometry.bounds(of: .scrollView) else { return false }
                        let frame = geometry.frame(in: .scrollView)
                        return frame.intersection(CGRect(origin: .zero, size: viewport.size)).height > 1
                    } action: { visible in
                        if visible {
                            visibleProgressID = process.id
                        } else if visibleProgressID == process.id {
                            visibleProgressID = nil
                        }
                    }
                    .onDisappear {
                        if visibleProgressID == process.id {
                            visibleProgressID = nil
                        }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .background {
            if let progressScroll, progressScroll.target == .process(process.id) {
                TranscriptScrollMarker(target: progressScroll.target) {
                    finishProgressScroll(progressScroll)
                }
                .id(progressScroll.revision)
            }
        }
        .modifier(ObserveProgressLayout(region: .process(process.id)))
        .id("chat-row-\(process.id)")
    }

    private var lastNonSummaryRowID: String? {
        store.transcript.rows.last {
            if case .turnSummary = $0 {
                return false
            }
            return true
        }?.id
    }

    private func messageRow(_ model: TranscriptModel.MessageRowModel, id: String) -> some View {
        let runId = model.message.metadata?["run_id"]
        let finals = runId.flatMap { store.transcript.processes[$0] }
        let isProcessMessage = model.message.role == .assistant
            && (model.isLiveProcess || (finals != nil && finals?.contains(model.message.id) == false))
        let isCollapsedRun = (model.isLiveProcess && !store.showsLiveProcess)
            || (runId.map { store.transcript.processes[$0] != nil && !store.processState.expandedRuns.contains($0) } ?? false)
        // Streaming mutates only the draft; skip evaluation of unchanged rows.
        return MessageRow(
            row: model,
            artifactLoader: { await store.artifactData($0) },
            hidesInterruptedStatus: store.turnFeedback != nil && !store.isBusy && id == lastNonSummaryRowID,
            isLastRow: !store.isBusy && id == lastNonSummaryRowID,
            isProcessMessage: isProcessMessage,
            showsTimelineRail: !isCollapsedRun,
            toolRevealRequest: toolRevealRequest?.rowId == id ? toolRevealRequest : nil,
            approvalActions: store.transcript.pendingApprovalRows.values.contains(id) ? approvalActions : nil,
            onOpenFileDiff: onOpenFileDiff,
            onOpenWorkspaceFile: onOpenWorkspaceFile,
        )
        .equatable()
        .id("chat-row-\(id)")
        .background(alignment: .top) {
            if model.message.opensTurn {
                Color.clear
                    .frame(height: 0)
                    .id("chat-turn-\(id)")
                    .alignmentGuide(.top) { _ in transcriptEdgeFadeHeight }
            }
        }
        .transformAnchorPreference(key: TranscriptTurnBounds.self, value: .top) { anchors, point in
            if isReading, model.message.opensTurn {
                anchors[id] = point
            }
        }
    }

    private func closingReview(_ summary: TurnSummary) -> some View {
        TurnSummaryView(
            summary: summary,
            statsLoader: { runId, force in await store.runStats(runId: runId, forceRefresh: force) },
            reverter: canInteract && !store.isBusy ? { runId in try await store.revertRun(runId: runId) } : nil,
            onOpenFileDiff: onOpenFileDiff,
        )
        .equatable()
    }

    @ViewBuilder private var liveTranscriptTail: some View {
        ForEach(store.visibleQuestionReceipts) { receipt in
            Text(receipt.skipped ? "已跳过问题" : (receipt.summary ?? "已回答问题"))
                .font(.system(size: Theme.textMd))
                .italic()
                .foregroundStyle(Theme.muted)
                .padding(.leading, 16)
        }
        if let draft = store.draft {
            DraftView(
                draft: draft, showsProcess: store.showsLiveProcess,
                artifactLoader: { await store.artifactData($0) }, approvalActions: approvalActions,
                toolRevealRequest: draftRevealRequest,
                onOpenFileDiff: onOpenFileDiff,
                onOpenWorkspaceFile: onOpenWorkspaceFile,
            )
        }
        if let approvalActions {
            ForEach(store.unmatchedApprovalTools, id: \.approvals.pending.first?.approvalId) { tool in
                ToolBlock(model: tool, approvalActions: approvalActions)
            }
        }
    }

    @ViewBuilder private var transcriptPlaceholder: some View {
        if !store.hasLoaded, store.transcript.rows.isEmpty {
            if let error = store.lastError {
                VStack(spacing: 10) {
                    Label("暂时无法载入会话", systemImage: "exclamationmark.circle")
                        .font(.system(size: Theme.textMd, weight: .semibold))
                    // Read-only sessions don't have a composer error card.
                    if !canInteract {
                        Text(error)
                            .font(.system(size: Theme.textSm))
                            .lineLimit(3)
                            .textSelection(.enabled)
                            .help(error)
                    }
                    CompactActionButton(title: "重试", systemImage: "arrow.clockwise") {
                        Task { await store.refresh() }
                    }
                }
                .foregroundStyle(Theme.warningText)
                .multilineTextAlignment(.center)
                .conversationColumn(gutter: gutter)
            } else {
                ProgressView("正在加载会话内容…")
            }
        } else if store.isEmptyConversation {
            if canInteract, store.acceptsPrompt {
                LoomWelcomeViewport(gutter: gutter) {
                    ConversationWelcomeView(store: store, gitChangeCount: gitChangeCount)
                }
            } else {
                Label("此会话暂无消息", systemImage: "bubble.left")
                    .font(.system(size: Theme.textLg, weight: .medium))
                    .foregroundStyle(Theme.muted)
            }
        }
    }

    private func revealRequest(_ request: PendingAnchor) {
        clearTurnSelection()
        cancelLocate()
        if case let .approval(approval) = request, case let .message(rowId) = approval.placement {
            materializeRow(rowId)
        }
        requestScroll = TranscriptScrollRequest(target: request.target)
        store.setTranscriptFollowingBottom(true)
    }

    private func revealTail() {
        cancelLocate()
        // Sending changes the composer and the viewport. Reveal the
        // laid-out tail rather than scrolling to the previous bounds.
        requestScroll = TranscriptScrollRequest(target: .bottom)
    }

    private func stopFollowingRequest() {
        guard requestScroll != nil else { return }
        requestScroll = nil
        updateFollowingBottom()
    }

    private func clearTurnSelection() {
        selectedTurnID = nil
        if isJumpingToTurn {
            cancelLocate()
            isJumpingToTurn = false
            updateFollowingBottom()
        }
    }

    private func cancelLocate() {
        locateTask?.cancel()
        locateTask = nil
        progressScroll = nil
        locatingRowID = nil
    }

    private func cancelFollowingForManualScroll() {
        clearTurnSelection()
        cancelLocate()
        stopFollowingRequest()
    }

    private func navigationDock(hiddenRequests: [PendingAnchor], progress: ProgressShortcut?) -> some View {
        HStack(spacing: 8) {
            if let request = hiddenRequests.first {
                TranscriptDockButton(tint: request.tint, action: { revealRequest(request) }) {
                    HStack(spacing: 6) {
                        Label(request.title, systemImage: request.symbol)
                        if hiddenRequests.count > 1 {
                            Text(hiddenRequests.count, format: .number).monospacedDigit()
                        }
                    }
                }
                .help(request.title)
                .accessibilityLabel(request.title)
                .accessibilityValue("\(hiddenRequests.count) 项不在视野内")
                .accessibilityIdentifier("chat-view-request")
                .modifier(ObserveProgressLayout(region: .requestShortcut))
            } else if let progress {
                TranscriptDockButton(tint: Theme.primaryText) {
                    switch progress {
                    case let .tool(callId): revealLiveTool(callId)
                    case let .process(id): revealProcess(id)
                    }
                } label: {
                    Label(progress.title, systemImage: progress.symbol)
                }
                .help(progress.title)
                .accessibilityIdentifier("chat-view-progress")
                .modifier(ObserveProgressLayout(region: .shortcut))
            }

            if awayFromBottom {
                TranscriptDockButton(action: {
                    clearTurnSelection()
                    revealTail()
                }) {
                    Image(systemName: "arrow.down")
                }
                .overlay(alignment: .topTrailing) {
                    if store.isBusy {
                        PulsingDot(color: Theme.success, size: 6)
                            .offset(x: 1, y: -1)
                    }
                }
                .transition(.scale(scale: 0.92).combined(with: .opacity))
                .help(store.isBusy ? "跳到最新流式输出" : "跳到最新消息")
                .accessibilityLabel("跳到最新消息")
                .accessibilityIdentifier("chat-jump-to-latest")
                .modifier(ObserveProgressLayout(region: .latestShortcut))
            }
        }
        .animation(reduceMotion ? nil : Theme.springSnappy, value: awayFromBottom)
        .animation(reduceMotion ? nil : Theme.springSnappy, value: hiddenRequests.first?.title)
    }

    private func stepSearch(by delta: Int, in matches: [TranscriptSearchMatch], proxy: ScrollViewProxy) {
        guard !matches.isEmpty else { return }
        searchMatchIndex = (searchMatchIndex + delta + matches.count) % matches.count
        jumpToSearchMatch(matches[searchMatchIndex], proxy: proxy)
    }

    private func jumpToSearchMatch(_ match: TranscriptSearchMatch, proxy: ScrollViewProxy) {
        if let runId = match.runIdToExpand, store.transcript.processes[runId] != nil {
            store.setProcessExpanded(runId: runId, expanded: true)
        }
        scrollToRow(match.rowId, proxy: proxy)
    }

    private func closeSearch() {
        searchOpen = false
        searchQuery = ""
        debouncedSearchQuery = ""
        searchMatchIndex = 0
    }

    /// The most recent opener above the reading edge still owns the visible
    /// text even when its reply fills the viewport. If the rendered suffix
    /// begins mid-turn, use the opener just before its first mounted anchor.
    private func readingTurnID(
        in turns: [TranscriptModel.TurnIndexEntry], anchors: [String: Anchor<CGPoint>], viewport: GeometryProxy,
    ) -> String? {
        var fallback = turns.last?.id
        for index in turns.indices.reversed() {
            guard let point = anchors[turns[index].id] else { continue }
            if viewport[point].y <= transcriptEdgeFadeHeight + 20 {
                return turns[index].id
            }
            fallback = turns[max(0, index - 1)].id
        }
        return fallback
    }

    private func jumpToTurn(_ id: String, proxy: ScrollViewProxy) {
        guard let index = store.projectedRows.firstIndex(where: { $0.id == id }) else { return }
        stopFollowingRequest()
        selectedTurnID = id
        store.setTranscriptFollowingBottom(false)
        if backfilling {
            tailWindow = max(tailWindow, store.projectedRows.count - index)
        }
        scrollTo("chat-turn-\(id)", first: "chat-row-\(id)", anchor: .top, proxy: proxy, turnJump: true, rowId: id)
    }

    /// Trace "Locate in conversation": scroll the tool call's row into
    /// view (falling back to the turn's user-message anchor when the
    /// callId resolves to no rendered row). Two wrinkles, both observed
    /// in the wild:
    ///
    /// 1. The target can sit OUTSIDE the rendered tail window while the
    ///    history backfill is gated — the anchor id then names no view
    ///    and scrollTo silently no-ops. Expand the window to cover it.
    /// 2. The transcript is bottom-pinned via .defaultScrollAnchor; when
    ///    the pre-locate position is at the bottom, the tab switch's
    ///    layout upheaval (composer mount) lets the anchor system
    ///    re-assert the bottom AFTER the scroll lands — the located row
    ///    centered, then got yanked back within 2ms. Retry past the
    ///    settle window; the last write sticks because the position is
    ///    no longer at the bottom. (The WebUI's jump.ts polls for up
    ///    to 4s for the same class of race.)
    private func locate(_ request: LocateRequest, proxy: ScrollViewProxy) {
        clearTurnSelection()
        stopFollowingRequest()
        let callId: String?
        let runId: String?
        let fallbackTurn: Int?
        switch request {
        case let .trace(location):
            if let tool = location.callId, location.messageId == nil, store.draft?.tool(callId: tool) != nil {
                revealDraftTool(tool, proxy: proxy)
                return
            }
            (callId, runId, fallbackTurn) = (location.callId, location.runId, location.turn)
        case let .tool(run, tool):
            (callId, runId, fallbackTurn) = (tool, run, nil)
        case let .liveTool(tool, processID, run):
            if processID == store.currentProcessID, store.draft?.tool(callId: tool) != nil {
                revealDraftTool(tool, proxy: proxy)
                return
            }
            (callId, runId, fallbackTurn) = (tool, run, nil)
        }

        if let callId, let location = store.revealTool(callId: callId, runId: runId) {
            locateSequence &+= 1
            toolRevealRequest = ToolRevealRequest(callId: callId, sequence: locateSequence, rowId: location.rowId)
            scrollToRow(location.rowId, targetId: location.scrollId, proxy: proxy)
        } else if case let .trace(location) = request, let id = location.messageId,
                  let row = store.transcript.rows.first(where: { $0.id == id })
        {
            if let runId, store.transcript.processes[runId] != nil {
                store.setProcessExpanded(runId: runId, expanded: true)
            }
            if case let .message(message) = row, message.isLiveProcess {
                store.setCurrentProcessExpanded(true)
            }
            scrollToRow(id, proxy: proxy)
        } else if let fallbackTurn, fallbackTurn > 0, fallbackTurn <= store.transcript.turnIndex.count {
            jumpToTurn(store.transcript.turnIndex[fallbackTurn - 1].id, proxy: proxy)
        } else if case let .liveTool(_, processID, _) = request {
            scrollToRow(processID, proxy: proxy)
        }
    }

    private func revealProcess(_ rowId: String) {
        clearTurnSelection()
        cancelLocate()
        stopFollowingRequest()
        materializeRow(rowId)
        locatingRowID = rowId
        progressScroll = TranscriptScrollRequest(target: .process(rowId))
        updateFollowingBottom()
    }

    private func revealLiveTool(_ callId: String) {
        guard store.draft?.toolModels[callId]?.status == .running,
              !targetVisibility.contains(.liveTool(callId)) else { return }
        clearTurnSelection()
        cancelLocate()
        stopFollowingRequest()
        progressScroll = TranscriptScrollRequest(target: .liveTool(callId))
        if !store.showsLiveProcess {
            store.setCurrentProcessExpanded(true)
        }
        updateFollowingBottom()
    }

    private func finishProgressScroll(_ request: TranscriptScrollRequest) {
        guard progressScroll?.revision == request.revision else { return }
        if case let .process(rowId) = request.target {
            // For a live heading wait for viewport evidence in case its row
            // was only just materialized. Historical headings lack that observer.
            guard !store.isBusy || store.currentProcessID != rowId || visibleProgressID == rowId else { return }
            materializeRow(rowId)
        }
        progressScroll = nil
        locatingRowID = nil
        updateFollowingBottom()
    }

    private func revealDraftTool(_ callId: String, proxy: ScrollViewProxy) {
        store.setCurrentProcessExpanded(true)
        locateSequence &+= 1
        draftRevealRequest = ToolRevealRequest(callId: callId, sequence: locateSequence, rowId: "")
        scrollTo(ToolRevealRequest.scrollId(callId: callId), proxy: proxy)
    }

    private func materializeRow(_ rowId: String) {
        let rows = store.projectedRows
        if backfilling, let index = rows.firstIndex(where: { $0.id == rowId }) {
            tailWindow = max(tailWindow, rows.count - index)
        }
    }

    private func scrollToRow(
        _ rowId: String, targetId: String? = nil, anchor: UnitPoint = .center, proxy: ScrollViewProxy,
    ) {
        materializeRow(rowId)
        let rowAnchor = "chat-row-\(rowId)"
        scrollTo(targetId ?? rowAnchor, first: rowAnchor, anchor: anchor, proxy: proxy, rowId: rowId)
    }

    private func scrollTo(
        _ targetId: String, first: String? = nil, anchor: UnitPoint = .center, proxy: ScrollViewProxy,
        turnJump: Bool = false, rowId: String? = nil,
    ) {
        if !turnJump {
            clearTurnSelection()
        }
        cancelLocate()
        isJumpingToTurn = turnJump
        locatingRowID = rowId
        locateTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            proxy.scrollTo(first ?? targetId, anchor: anchor)
            for delay in [80, 240] {
                do {
                    try await Task.sleep(for: .milliseconds(delay))
                } catch { return }
                guard !Task.isCancelled else { return }
                proxy.scrollTo(targetId, anchor: anchor)
            }
            if let rowId {
                materializeRow(rowId)
            }
            locatingRowID = nil
            locateTask = nil
            if turnJump {
                isJumpingToTurn = false
            }
            updateFollowingBottom()
        }
    }

    private func scrollFade(fromTop: Bool) -> some View {
        LinearGradient(
            colors: [Theme.bg0, Theme.bg0.opacity(0)],
            startPoint: fromTop ? .top : .bottom,
            endPoint: fromTop ? .bottom : .top,
        )
        .frame(height: transcriptEdgeFadeHeight)
        .allowsHitTesting(false)
    }
}

private struct TranscriptTurnBounds: PreferenceKey {
    static let defaultValue: [String: Anchor<CGPoint>] = [:]

    static func reduce(value: inout [String: Anchor<CGPoint>], nextValue: () -> [String: Anchor<CGPoint>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, newer in newer })
    }
}

private struct TurnIndexHoverAnchor: PreferenceKey {
    struct Mark {
        let entry: TranscriptModel.TurnIndexEntry
        let center: Anchor<CGPoint>
    }

    static let defaultValue: Mark? = nil

    static func reduce(value: inout Mark?, nextValue: () -> Mark?) {
        if let next = nextValue() {
            value = next
        }
    }
}

/// A separate scrollable rail for long sessions, overlaid in the existing gutter
/// so the transcript and composer keep the same width and alignment.
private struct TranscriptTurnRail: View {
    let turns: [TranscriptModel.TurnIndexEntry]
    let activeID: String?
    let gutter: CGFloat
    let select: (String) -> Void
    @State private var hoveredID: String?
    @FocusState private var focusedID: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let markHeight: CGFloat = 13
    private static let restingLength: CGFloat = 8

    private var railWidth: CGFloat {
        min(gutter, 26)
    }

    private var hoverAnimation: Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.16)
    }

    var body: some View {
        GeometryReader { viewport in
            let height = min(320, max(0, viewport.size.height - 2 * transcriptEdgeFadeHeight))
            if height >= Self.markHeight {
                let totalHeight = Self.markHeight * CGFloat(turns.count)
                rail(scrolls: totalHeight > height)
                    .frame(width: railWidth, height: min(totalHeight, height))
                    .onHover { inside in
                        if !inside {
                            hoveredID = nil
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("会话轮次索引")
                    // Give the flyout the transcript viewport, not the narrow rail.
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .overlayPreferenceValue(TurnIndexHoverAnchor.self) { mark in
                        GeometryReader { geometry in
                            if let mark {
                                let centerY = geometry[mark.center].y
                                if abs(centerY - geometry.size.height / 2) <= height / 2 {
                                    preview(mark.entry, centerY: centerY, viewport: geometry.size)
                                        .transition(.opacity)
                                }
                            }
                        }
                        .animation(hoverAnimation, value: mark?.entry.id)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
            }
        }
    }

    @ViewBuilder private func rail(scrolls: Bool) -> some View {
        if scrolls {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) { marks }
                }
                .scrollIndicators(.hidden)
                .onChange(of: activeID, initial: true) { _, id in
                    if hoveredID == nil, focusedID == nil, let id {
                        proxy.scrollTo(id)
                    }
                }
            }
        } else {
            VStack(spacing: 0) { marks }
        }
    }

    private var marks: some View {
        let hoveredTurn = hoveredID.flatMap { id in turns.first { $0.id == id }?.number }
        let extraLength = max(0, railWidth - 6 - Self.restingLength)
        return ForEach(turns) { entry in
            let active = entry.id == activeID
            let hovered = entry.id == hoveredID
            let focused = entry.id == focusedID
            let tint = if hovered || focused {
                Theme.heading
            } else {
                active ? Theme.primaryText : Theme.muted.opacity(0.65)
            }
            // Taper the extension across the two nearest marks on either side.
            // Only the stroke animates; the hit areas stay fixed as the mouse moves.
            let proximity = hoveredTurn.map { max(0, 1 - CGFloat(abs(entry.number - $0)) / 3) } ?? 0
            Button {
                select(entry.id)
            } label: {
                Capsule()
                    .fill(tint)
                    .frame(width: Self.restingLength + proximity * extraLength, height: 1.5)
                    .animation(hoverAnimation, value: proximity)
                    .padding(.leading, 4)
                    .frame(width: railWidth, height: Self.markHeight, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focusedID, equals: entry.id)
            .onHover { inside in
                if inside {
                    hoveredID = entry.id
                } else if hoveredID == entry.id {
                    hoveredID = nil
                }
            }
            .transformAnchorPreference(key: TurnIndexHoverAnchor.self, value: .center) { mark, center in
                if hovered {
                    mark = TurnIndexHoverAnchor.Mark(entry: entry, center: center)
                }
            }
            .accessibilityIdentifier("transcript-turn-\(entry.id)")
            .accessibilityLabel("第 \(entry.number) 轮：\(entry.prompt)")
            .accessibilityValue(entry.reply ?? "")
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityHint("跳到本轮开头")
        }
    }

    private func preview(_ entry: TranscriptModel.TurnIndexEntry, centerY: CGFloat, viewport: CGSize) -> some View {
        Color.clear.overlay(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 5) {
                Text("第 \(entry.number) 轮")
                    .font(.system(size: Theme.textXs, weight: .semibold))
                    .foregroundStyle(Theme.primaryText)
                    .monospacedDigit()
                Text(entry.prompt)
                    .font(.system(size: Theme.textMd, weight: .semibold))
                    .foregroundStyle(Theme.heading)
                    .lineLimit(2)
                if let reply = entry.reply {
                    Text(reply)
                        .font(.system(size: Theme.textSm))
                        .foregroundStyle(Theme.muted)
                        .lineLimit(3)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(width: max(0, min(288, viewport.width - railWidth - 16)), alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background(Theme.cardSurface, in: .rect(cornerRadius: Theme.radiusLg))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusLg).strokeBorder(Theme.fg.opacity(0.15)))
            .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
            .padding(.leading, railWidth + 6)
            .alignmentGuide(.top) { dimensions in
                -max(6, min(centerY - dimensions.height / 2, viewport.height - dimensions.height - 6))
            }
        }
    }
}

private struct TranscriptUnderflowAlignment: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.defaultScrollAnchor(.top, for: .alignment)
        } else {
            content
        }
    }
}

private struct ConversationWelcomeView: View {
    let store: SessionStore
    var gitChangeCount = 0

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.sectionGap) {
            LoomWelcomeHeading(
                title: "今天想做什么？",
                message: "描述一个任务，或从下面的草稿开始。",
            )
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text("起草一条消息")
                        .font(Theme.sectionLabelFont)
                        .foregroundStyle(Theme.heading)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 2)
                    Text(store.composerDraft.isEmpty ? "不会自动发送" : "输入框已有草稿")
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                }
                .padding(.horizontal, Theme.chromeInset)
                .padding(.vertical, 8)

                ForEach(ConversationStarter.starters(gitChangeCount: gitChangeCount), id: \.title) { starter in
                    Hairline(axis: .horizontal).padding(.horizontal, Theme.chromeInset)
                    ConversationStarterButton(starter: starter) {
                        if let editor = NSApp.keyWindow?.firstResponder as? ComposerNSTextView, editor.hasMarkedText() {
                            return
                        }
                        store.applyStarterPrompt(starter.prompt)
                    }
                    .disabled(!store.canApplyStarterPrompt)
                }
            }
            .padding(4)
            .outlinedSurface(Theme.cardSurface, radius: Theme.radiusLg, border: Theme.borderSubtle)
        }
    }
}

private struct ConversationStarter {
    let title: String
    let icon: String
    let prompt: String

    static func starters(gitChangeCount: Int) -> [Self] {
        let reviewTitle = gitChangeCount > 0 ? "审查当前 \(gitChangeCount) 个未提交变更" : "审查变更"
        return [
            Self(title: "了解代码库", icon: "book.closed", prompt: "请介绍这个代码库的目录结构、核心模块，以及从哪里开始阅读比较合适。"),
            Self(title: reviewTitle, icon: "checkmark.bubble", prompt: "请审查当前工作区的变更，优先指出可能的回归、遗漏的测试，以及对应的文件位置。先不要修改代码。"),
            Self(title: "拟定方案", icon: "list.bullet.rectangle", prompt: "请为下面的任务拟定实现方案，说明改动范围、取舍和验证方式。先不要修改代码。\n\n我的任务："),
        ]
    }
}

private struct ConversationStarterButton: View {
    let starter: ConversationStarter
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        RowButton(action: action) {
            HStack(spacing: 10) {
                Image(systemName: starter.icon)
                    .foregroundStyle(Theme.muted)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(starter.title)
                    .foregroundStyle(isEnabled ? Theme.fg : Theme.muted)
                Spacer(minLength: 8)
                Image(systemName: "arrow.down.left")
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.muted)
                    .accessibilityHidden(true)
            }
            .font(.system(size: Theme.textMd))
            .padding(.horizontal, Theme.chromeInset)
            .frame(minHeight: 34)
        }
        .accessibilityHint("填入输入框，不会自动发送")
    }
}

private let transcriptEdgeFadeHeight: CGFloat = 28

private struct TranscriptScrollRequest: Equatable {
    let target: TranscriptScrollTarget.Target
    let revision = UUID()
}

/// Track mounted instances, not just IDs: an approval can move from a
/// draft/fallback to a saved row before the old view's disappearance fires.
@MainActor @Observable
private final class TranscriptTargetVisibility {
    private var visible: [UUID: TranscriptScrollTarget.Target] = [:]

    var hasVisibleLiveTool: Bool {
        visible.values.contains { target in
            if case .liveTool = target {
                return true
            }
            return false
        }
    }

    func contains(_ target: TranscriptScrollTarget.Target) -> Bool {
        visible.values.contains(target)
    }

    func update(_ target: TranscriptScrollTarget.Target, source: UUID, isVisible: Bool) {
        let value = isVisible ? target : nil
        if visible[source] != value {
            visible[source] = value
        }
    }
}

private extension EnvironmentValues {
    @Entry var transcriptScrollRequest: TranscriptScrollRequest? = nil
    @Entry var transcriptTargetVisibility: TranscriptTargetVisibility? = nil
}

/// Reveals the actual laid-out card (or tail). An approval can be nested
/// inside a newly materialized history row, where ScrollViewProxy may not
/// yet resolve its ID or the bottom anchor may overwrite the scroll.
struct TranscriptScrollTarget: ViewModifier {
    enum Target: Hashable {
        case approval(String)
        case question(String)
        case liveTool(String)
        case bottom
        case diffPreview
        case process(String)

        var isPendingRequest: Bool {
            switch self {
            case .approval, .question: true
            default: false
            }
        }
    }

    let target: Target
    @Environment(\.transcriptScrollRequest) private var request
    @Environment(\.transcriptTargetVisibility) private var visibility
    @State private var visibilityID = UUID()

    func body(content: Content) -> some View {
        content.background {
            if let request, request.target == target {
                TranscriptScrollMarker(target: target)
                    .id(request.revision)
            }
            if let visibility {
                Color.clear
                    .onGeometryChange(for: Bool.self) { geometry in
                        guard let viewport = geometry.bounds(of: .scrollView), !viewport.isEmpty else { return false }
                        let card = geometry.frame(in: .scrollView)
                        guard !card.isEmpty else { return false }
                        let visibleRect = CGRect(origin: .zero, size: viewport.size)
                        // Tall cards are navigable once most of the viewport
                        // is inside them, even if their actions need more scroll.
                        let requiredHeight = min(card.height, max(1, viewport.height - transcriptEdgeFadeHeight))
                        return card.intersection(visibleRect).height + 1 >= requiredHeight
                    } action: { visibility.update(target, source: visibilityID, isVisible: $0) }
                    .onDisappear { visibility.update(target, source: visibilityID, isVisible: false) }
                    .modifier(ObserveProgressLayout(region: layoutRegion(for: target)))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private func layoutRegion(for target: Target) -> ProgressLayoutObserver.Region? {
        if case let .liveTool(id) = target {
            return .liveTool(id)
        }
        return nil
    }
}

extension View {
    /// A file row can reveal its preview without changing the transcript's
    /// approval-following state or jumping to the end of a long diff.
    func revealExpandedTurnDiff(_ expanded: Bool, statsReady: Bool) -> some View {
        background {
            if expanded {
                TranscriptScrollMarker(target: .diffPreview)
                    .id(statsReady)
            }
        }
    }
}

private struct TranscriptScrollMarker: View {
    let target: TranscriptScrollTarget.Target
    var didReveal: (() -> Void)?

    var body: some View {
        TranscriptScrollBridge(target: target, didReveal: didReveal)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct TranscriptScrollBridge: NSViewRepresentable {
    let target: TranscriptScrollTarget.Target
    let didReveal: (() -> Void)?

    func makeNSView(context _: Context) -> TranscriptScrollMarkerView {
        let preview = target == .diffPreview
        let inset: CGFloat = switch target {
        case .diffPreview, .process, .liveTool: transcriptEdgeFadeHeight
        default: 0
        }
        let view = TranscriptScrollMarkerView(
            revealHeight: preview ? 144 : .infinity,
            viewportInset: inset, didReveal: didReveal,
        )
        switch target {
        case let .approval(id): view.identifier = NSUserInterfaceItemIdentifier(id)
        case let .question(id): view.identifier = NSUserInterfaceItemIdentifier("question-\(id)")
        default: break
        }
        return view
    }

    func updateNSView(_: TranscriptScrollMarkerView, context _: Context) {}

    static func dismantleNSView(_ view: TranscriptScrollMarkerView, coordinator _: ()) {
        view.cancelReveal()
    }
}

private final class TranscriptScrollMarkerView: NSView {
    private let revealHeight: CGFloat
    private let viewportInset: CGFloat
    private let didReveal: (() -> Void)?
    private var needsReveal = true
    private var revealTask: Task<Void, Never>?

    init(revealHeight: CGFloat, viewportInset: CGFloat, didReveal: (() -> Void)?) {
        self.revealHeight = revealHeight
        self.viewportInset = viewportInset
        self.didReveal = didReveal
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleReveal()
    }

    override func layout() {
        super.layout()
        scheduleReveal()
    }

    func cancelReveal() {
        needsReveal = false
        revealTask?.cancel()
    }

    private func scheduleReveal() {
        guard needsReveal, window != nil, revealTask == nil else { return }
        // Run after the target and its enclosing viewport have been laid out.
        revealTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { revealTask = nil }
            guard !Task.isCancelled, window != nil, !bounds.isEmpty,
                  let clipView = enclosingScrollView?.contentView, clipView.bounds.height > 0
            else { return }

            // Reveal from the top of tall content. A diff only needs to
            // bring its filename and the start of the preview into view.
            let inset = min(viewportInset, clipView.bounds.height / 4)
            var target = bounds
            target.size.height = min(target.height, revealHeight, clipView.bounds.height - 2 * inset)
            if !isFlipped {
                target.origin.y = bounds.maxY - target.height
            }
            needsReveal = false
            scrollToVisible(target.insetBy(dx: 0, dy: -inset))
            didReveal?()
        }
    }
}

struct ProcessDisclosure: View {
    let expanded: Bool
    let summary: ProcessSummary
    var activity: LiveTurnActivity?
    let toggle: () -> Void
    let onLocate: (String) -> Void

    @State private var hovered = false
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var title: String {
        elapsed.map { "\(LoomCopy.executionProcess) · \($0)" } ?? LoomCopy.executionProcess
    }

    private var elapsed: String? {
        summary.durationMs.map(formatDuration)
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: toggle) {
                HStack(spacing: 7) {
                    if activity != nil {
                        PulsingDot(color: Theme.primary, size: 7)
                            .frame(width: 12, alignment: .center)
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(hovered || focused ? Theme.fg : Theme.muted)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .animation(reduceMotion ? nil : Theme.springSnappy, value: expanded)
                            .frame(width: 12, alignment: .center)
                            .accessibilityHidden(true)
                    }

                    if let activity {
                        LiveActivityLabel(activity: activity)
                            .font(.system(size: Theme.textSm))
                        if !summary.tools.isEmpty {
                            Text("· \(summary.tools.count) 步")
                                .font(.system(size: Theme.textXs))
                                .monospacedDigit()
                                .foregroundStyle(Theme.muted)
                                .fixedSize()
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Theme.muted)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .animation(reduceMotion ? nil : Theme.springSnappy, value: expanded)
                            .accessibilityHidden(true)
                    } else {
                        Text(summary.summaryHeadline)
                            .font(.system(size: Theme.textSm, weight: .medium))
                            .foregroundStyle(hovered || focused || expanded ? Theme.fg : Theme.hint)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if let elapsed {
                            Text(elapsed)
                                .font(Theme.monoXs)
                                .foregroundStyle(Theme.muted)
                                .fixedSize()
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    hovered || focused ? Theme.bg1 : .clear,
                    in: .rect(cornerRadius: Theme.radiusMd),
                )
                .controlOutline(in: .rect(cornerRadius: Theme.radiusMd), focused: focused, border: .clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressOpacityButtonStyle())
            .focused($focused)
            .onHover { hovered = $0 }
            .padding(.leading, -8)
            .help(expanded ? LoomCopy.collapseProcess : LoomCopy.revealProcess)
            .accessibilityLabel(title)
            .accessibilityValue(expanded ? LoomCopy.expanded : LoomCopy.collapsed)

            issueControl

            if case let .executing(execution, _) = activity {
                GhostButton(.inline) { onLocate(execution.callId) } label: {
                    Image(systemName: "scope")
                }
                .help("定位正在运行的工具")
                .accessibilityLabel("定位正在运行的工具")
            } else if expanded, !summary.tools.isEmpty {
                Menu {
                    ForEach(summary.tools) { tool in
                        Button { onLocate(tool.id) } label: { toolLabel(tool) }
                    }
                } label: {
                    Image(systemName: "scope")
                        .font(.system(size: Theme.textSm))
                        .foregroundStyle(Theme.muted)
                }
                .fixedSize()
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .help("定位本轮的工具调用")
                .accessibilityLabel("定位工具调用")
            }
        }
    }

    @ViewBuilder private var issueControl: some View {
        if let first = summary.firstIssue {
            let tint = summary.issues.contains { $0.status == .failed } ? Theme.errorText : Theme.warningText
            if summary.issues.count == 1 {
                GhostButton(.inline, hoverColor: tint, hoverBackground: tint.opacity(0.12)) {
                    onLocate(first.id)
                } label: {
                    issueLabel(tint: tint)
                }
                .help("查看\(first.status.issueTitle ?? "调用")详情")
                .accessibilityLabel(summary.issueLabel)
                .accessibilityHint("跳转到工具调用")
            } else {
                Menu {
                    ForEach(summary.issues) { tool in
                        Button { onLocate(tool.id) } label: { toolLabel(tool) }
                    }
                } label: {
                    issueLabel(tint: tint)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .help(summary.issueLabel)
                .accessibilityLabel("查看工具异常：\(summary.issueLabel)")
            }
        }
    }

    private func issueLabel(tint: Color) -> some View {
        Label(summary.issueLabel, systemImage: summary.firstIssue.map { issueIcon($0.status) } ?? "exclamationmark.circle")
            .font(.system(size: Theme.textSm, weight: .medium))
            .foregroundStyle(tint)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private func toolLabel(_ tool: ProcessSummary.Tool) -> some View {
        let name = tool.target.map { "\(tool.name) · \($0)" } ?? tool.name
        let title = tool.status.issueTitle.map { "\($0)：\(name)" } ?? name
        return Label(title, systemImage: tool.status.issueTitle == nil ? ToolMeta.icon(for: tool.name) : issueIcon(tool.status))
    }

    private func issueIcon(_ status: ToolRenderModel.Status) -> String {
        switch status {
        case .approvalDenied: "xmark.shield"
        case .permissionBlocked: "shield"
        case .cancelled: "nosign"
        case .unknown: "questionmark.circle"
        default: "exclamationmark.circle"
        }
    }
}

private struct TranscriptRowBounds: PreferenceKey {
    static let defaultValue: [String: Anchor<CGRect>] = [:]

    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, newer in newer })
    }
}

private struct TranscriptReadingLayout: Equatable {
    var rows: [String: CGRect] = [:]
    var tailWindow = 0
    var hasInlineApproval = false
    var currentProcessID: String?
}

/// Follow native user scrolling and transcript text selection without
/// turning unrelated buttons or keys into a persistent fold preference.
@MainActor
private struct TranscriptInputObserver: NSViewRepresentable {
    let enabled: Bool
    let readingLayout: TranscriptReadingLayout
    let tailRequest: UUID?
    let allowsTailFollowing: Bool
    let onTailRevealed: @MainActor (UUID) -> Void
    let onScroll: @MainActor () -> Void
    let onSelection: @MainActor (Bool) -> Void

    func makeNSView(context _: Context) -> TranscriptInputEventView {
        TranscriptInputEventView()
    }

    func updateNSView(_ view: TranscriptInputEventView, context _: Context) {
        view.update(
            enabled: enabled, tailRequest: tailRequest, allowsTailFollowing: allowsTailFollowing,
            onTailRevealed: onTailRevealed, onScroll: onScroll, onSelection: onSelection,
        )
        view.updateReadingLayout(readingLayout)
    }

    static func dismantleNSView(_ view: TranscriptInputEventView, coordinator _: ()) {
        view.update(
            enabled: false, tailRequest: nil, allowsTailFollowing: false,
            onTailRevealed: nil, onScroll: nil, onSelection: nil,
        )
    }
}

@MainActor
private final class TranscriptInputEventView: NSView {
    private static let followThreshold: CGFloat = 21 // 13pt bottom inset + 8pt tolerance.

    private var monitor: Any?
    private weak var observedScroll: NSScrollView?
    private weak var observedDocument: NSView?
    private weak var selectedTextView: NSTextView?
    private var enabled = false
    private var tailRequest: UUID?
    private var handledTailRequest: UUID?
    private var allowsTailFollowing = true
    private var followingTail = true
    private var viewportTask: Task<Void, Never>?
    private var lastViewportHeight: CGFloat?
    private var onTailRevealed: (@MainActor (UUID) -> Void)?
    private var onScroll: (@MainActor () -> Void)?
    private var onSelection: (@MainActor (Bool) -> Void)?
    private var mouseTracking = false
    private var endTrackingTimer: Timer?
    private var selectionReported = false
    private var readingLayout = TranscriptReadingLayout()
    private var previousReadingLayout = TranscriptReadingLayout()
    private var readingAdjustment: Task<Void, Never>?
    private var liveScrolling = false

    override var isFlipped: Bool {
        true
    }

    override var acceptsFirstResponder: Bool {
        false
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    func update(
        enabled: Bool, tailRequest: UUID?, allowsTailFollowing: Bool,
        onTailRevealed: (@MainActor (UUID) -> Void)?, onScroll: (@MainActor () -> Void)?,
        onSelection: (@MainActor (Bool) -> Void)?,
    ) {
        self.enabled = enabled
        self.tailRequest = tailRequest
        self.allowsTailFollowing = allowsTailFollowing
        self.onTailRevealed = onTailRevealed
        self.onScroll = onScroll
        self.onSelection = onSelection
        updateMonitor()
        if tailRequest != nil, tailRequest != handledTailRequest {
            scheduleViewportUpdate()
        }
    }

    override func layout() {
        super.layout()
        updateMonitor()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateMonitor()
    }

    private func updateMonitor() {
        guard enabled, window != nil, let scroll = enclosingScrollView, let document = scroll.documentView else {
            stopObserving()
            return
        }
        if observedScroll !== scroll || observedDocument !== document {
            stopObserving()
            observedScroll = scroll
            observedDocument = document
            let center = NotificationCenter.default
            let clip = scroll.contentView
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            document.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(viewportChanged), name: NSView.boundsDidChangeNotification, object: clip)
            center.addObserver(self, selector: #selector(viewportChanged), name: NSView.frameDidChangeNotification, object: clip)
            center.addObserver(self, selector: #selector(viewportChanged), name: NSView.frameDidChangeNotification, object: document)
            center.addObserver(self, selector: #selector(willStartLiveScroll), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            center.addObserver(self, selector: #selector(didScroll), name: NSScrollView.didLiveScrollNotification, object: scroll)
            center.addObserver(self, selector: #selector(didEndLiveScroll), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            center.addObserver(self, selector: #selector(selectionChanged), name: NSTextView.didChangeSelectionNotification, object: nil)
            scheduleViewportUpdate()
        }
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated { self?.observe(event) }
            return event
        }
    }

    private func stopObserving() {
        NotificationCenter.default.removeObserver(self)
        observedScroll = nil
        observedDocument = nil
        viewportTask?.cancel()
        viewportTask = nil
        lastViewportHeight = nil
        liveScrolling = false
        readingLayout = TranscriptReadingLayout()
        resetReadingAnchor()
        selectedTextView = nil
        mouseTracking = false
        selectionReported = false
        endTrackingTimer?.invalidate()
        endTrackingTimer = nil
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    @objc private func viewportChanged(_: Notification) {
        scheduleViewportUpdate()
    }

    private func scheduleViewportUpdate() {
        guard viewportTask == nil, observedScroll != nil else { return }
        // Coalesce document and clip notifications. SwiftUI can resize both in
        // one layout. A gap produced by layout is not a scroll into history.
        viewportTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer { viewportTask = nil }
            guard let scroll = observedScroll, let document = observedDocument, scroll.contentView.bounds.height > 0 else { return }
            let clip = scroll.contentView
            let viewportResized = lastViewportHeight.map { $0 != clip.bounds.height } ?? false
            lastViewportHeight = clip.bounds.height
            let request = tailRequest == handledTailRequest ? nil : tailRequest
            if allowsTailFollowing, !liveScrolling, request != nil || (followingTail && viewportResized) {
                let gap = bottomGap(in: scroll, document: document)
                if gap > 0.5 {
                    var bounds = clip.bounds
                    bounds.origin.y += document.isFlipped ? gap : -gap
                    clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
                    scroll.reflectScrolledClipView(clip)
                }
                if let request {
                    handledTailRequest = request
                    onTailRevealed?(request)
                }
            }
            followingTail = bottomGap(in: scroll, document: document) <= Self.followThreshold
        }
    }

    private func bottomGap(in scroll: NSScrollView, document: NSView) -> CGFloat {
        let visible = scroll.documentVisibleRect
        return document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
    }

    func updateReadingLayout(_ layout: TranscriptReadingLayout) {
        guard enabled, layout != readingLayout else { return }
        readingLayout = layout
        let backfillGrew = layout.tailWindow > previousReadingLayout.tailWindow
        let activeReflow = layout.tailWindow == previousReadingLayout.tailWindow && (
            layout.hasInlineApproval || previousReadingLayout.hasInlineApproval
                || layout.currentProcessID != nil || previousReadingLayout.currentProcessID != nil
        )
        guard !liveScrolling, let scroll = observedScroll, !layout.rows.isEmpty, !previousReadingLayout.rows.isEmpty,
              backfillGrew || activeReflow
        else {
            resetReadingAnchor()
            return
        }
        guard readingAdjustment == nil else { return }
        let viewport = convert(scroll.contentView.bounds, from: scroll.contentView)
        let origin = scroll.contentView.bounds.origin
        // When a running turn or inline approval reflows, retain the top stable
        // row and its offset. Backfill has its own behavior when the reader reaches
        // the top, and an explicit or native scroll takes precedence.
        readingAdjustment = Task { @MainActor [weak self, weak scroll] in
            guard let self, !Task.isCancelled else { return }
            defer {
                previousReadingLayout = readingLayout
                readingAdjustment = nil
            }
            guard let scroll, scroll === observedScroll, scroll.contentView.bounds.origin == origin else { return }
            restoreReadingAnchor(in: scroll, viewport: viewport)
        }
    }

    private func restoreReadingAnchor(in scroll: NSScrollView, viewport: NSRect) {
        let rows = readingLayout.rows
        let anchor = previousReadingLayout.rows.lazy.filter { id, frame in
            guard frame.maxY > viewport.minY, frame.minY < viewport.maxY, let updated = rows[id] else { return false }
            // A row that reflowed internally is not a stable reference.
            return abs(updated.height - frame.height) < 0.5
        }.min { $0.value.minY < $1.value.minY }
        guard let (id, oldFrame) = anchor, let newFrame = readingLayout.rows[id] else { return }
        let delta = newFrame.minY - oldFrame.minY
        guard abs(delta) >= 0.5 else { return }
        let clip = scroll.contentView
        var bounds = clip.bounds
        var origin = convert(bounds.origin, from: clip)
        origin.y += delta
        bounds.origin = clip.convert(origin, from: self)
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }

    private func resetReadingAnchor() {
        readingAdjustment?.cancel()
        readingAdjustment = nil
        previousReadingLayout = readingLayout
    }

    @objc private func willStartLiveScroll(_: Notification) {
        liveScrolling = true
        resetReadingAnchor()
    }

    @objc private func didScroll(_: Notification) {
        guard enabled, !isHiddenOrHasHiddenAncestor else { return }
        handledTailRequest = tailRequest
        resetReadingAnchor()
        onScroll?()
        if let scroll = observedScroll, let document = observedDocument {
            followingTail = bottomGap(in: scroll, document: document) <= Self.followThreshold
        }
    }

    @objc private func didEndLiveScroll(_: Notification) {
        liveScrolling = false
        scheduleViewportUpdate()
    }

    @objc private func selectionChanged(_ note: Notification) {
        guard let textView = note.object as? NSTextView, let document = observedScroll?.documentView,
              textView.isDescendant(of: document)
        else { return }
        selectedTextView = textView.selectedRange().length > 0 ? textView : nil
        reportSelection()
    }

    private func observe(_ event: NSEvent) {
        guard enabled, let window, event.window === window, let scroll = observedScroll,
              !isHiddenOrHasHiddenAncestor else { return }
        if event.type == .leftMouseDown {
            let clip = scroll.contentView
            mouseTracking = clip.bounds.contains(clip.convert(event.locationInWindow, from: nil))
            if mouseTracking {
                // Native tracking may consume mouse-up without sendEvent. Watch
                // the button only for this gesture; a normal click never pins a run.
                endTrackingTimer?.invalidate()
                let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
                    MainActor.assumeIsolated {
                        if NSEvent.pressedMouseButtons & 1 == 0 || self == nil {
                            timer.invalidate()
                            self?.finishMouseTracking()
                        }
                    }
                }
                endTrackingTimer = timer
                RunLoop.main.add(timer, forMode: .common)
            } else {
                selectedTextView = nil
            }
            reportSelection()
        } else if mouseTracking {
            // Allow AppKit to settle the selection before checking it.
            Task { @MainActor [weak self] in self?.finishMouseTracking() }
        }
    }

    private func finishMouseTracking() {
        endTrackingTimer?.invalidate()
        endTrackingTimer = nil
        mouseTracking = false
        let responder = window?.firstResponder as? NSTextView
        if let document = observedScroll?.documentView, let responder,
           responder.isDescendant(of: document), responder.selectedRange().length > 0
        {
            selectedTextView = responder
        }
        reportSelection()
    }

    private func reportSelection() {
        let selecting = mouseTracking || (selectedTextView?.selectedRange().length ?? 0) > 0
        guard selecting != selectionReported else { return }
        selectionReported = selecting
        onSelection?(selecting)
    }
}

/// A turn's terminal state belongs with its conversation, not the window chrome.
private struct TurnStatusView: View {
    let feedback: SessionStore.TurnFeedback
    let failureDetails: String?
    let canContinue: Bool
    let canRestore: Bool
    let continueTurn: () -> Void
    let restore: () -> Void

    var body: some View {
        if let failureDetails {
            VStack(alignment: .leading, spacing: 8) {
                Label(LoomCopy.responseInterrupted, systemImage: "exclamationmark.circle")
                    .font(.system(size: Theme.textMd, weight: .semibold))
                    .foregroundStyle(Theme.warningText)
                DisclosureGroup(LoomCopy.errorDetails) {
                    ScrollView {
                        Text(failureDetails)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 92)
                    .padding(.top, 5)
                }
                .font(.system(size: Theme.textSm))
                .foregroundStyle(Theme.muted)
                if canContinue {
                    HStack(spacing: 8) {
                        Button("起草继续消息", action: continueTurn)
                            .buttonStyle(PrimaryButtonStyle())
                            .help("生成一条继续任务的消息草稿，不会自动发送")
                        if canRestore {
                            Button("恢复上一条消息", action: restore)
                                .buttonStyle(OutlineButtonStyle())
                                .help("只恢复消息文本；再次发送可能会重新运行工具。")
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(Theme.moduleInset)
            .frame(maxWidth: Theme.proseWidth, alignment: .leading)
            .background(Theme.cardSurface, in: .rect(cornerRadius: Theme.radiusLg))
        } else {
            Label(isCancelled ? "已停止" : LoomCopy.responseInterrupted, systemImage: isCancelled ? "stop.circle" : "exclamationmark.circle")
                .font(.system(size: Theme.textSm))
                .foregroundStyle(Theme.muted)
        }
    }

    private var isCancelled: Bool {
        if case .cancelled = feedback {
            return true
        }
        return false
    }
}

// MARK: - Session status details

private struct StatusBarView: View {
    let store: SessionStore
    var version: String
    var gutter: CGFloat
    var showsInputHints: Bool
    @State private var showingDetails = false

    private static let title = "状态详情"
    private static let detailsHint = "查看上下文占用、Token 用量和版本"

    private var contextPercent: String? {
        store.occupancyFraction.map { $0.formatted(.percent.precision(.fractionLength(0))) }
    }

    private var contextWarning: String? {
        // Warn shortly before the server's compaction threshold, not at a fixed
        // occupancy: the threshold can differ by model and configuration.
        guard let fraction = store.occupancyFraction, fraction >= min(store.compactTriggerRatio, 1) * 0.9,
              let contextPercent else { return nil }
        return "上下文占用较高 · \(contextPercent)"
    }

    var body: some View {
        HStack(spacing: 8) {
            if showsInputHints, store.acceptsPrompt {
                HStack(spacing: 9) {
                    keyHint("↩", title: store.isBusy ? "加入队列" : "发送")
                    keyHint("⇧↩", title: "换行")
                }
                .foregroundStyle(Theme.muted)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(store.isBusy ? "回车加入队列，Shift 加回车换行" : "回车发送，Shift 加回车换行")
            }
            // Only the empty space drags the window; it must not steal button clicks.
            Color.clear
                .frame(height: 26)
                .contentShape(Rectangle())
                .windowDragSurface()
                .accessibilityHidden(true)

            if store.turnCount > 0 {
                Text("第 \(store.turnCount) 轮")
                    .monospacedDigit()
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
            }
            usageButton
        }
        .font(.system(size: Theme.textXs))
        .padding(.leading, 4)
        .conversationColumn(gutter: gutter)
        .padding(.bottom, 3)
    }

    private func keyHint(_ shortcut: String, title: String) -> some View {
        HStack(spacing: 4) {
            ShortcutKey(shortcut)
            Text(title)
        }
        .fixedSize()
    }

    private var usageButton: some View {
        GhostButton(.inline) {
            showingDetails.toggle()
        } label: {
            if let fraction = store.occupancyFraction, let contextPercent {
                let tint = contextWarning == nil ? Theme.muted : Theme.warningText
                HStack(spacing: 5) {
                    if contextWarning != nil {
                        Image(systemName: "exclamationmark.triangle")
                            .accessibilityHidden(true)
                    } else {
                        Circle()
                            .strokeBorder(Theme.borderStrong, lineWidth: 1.5)
                            .overlay {
                                Circle()
                                    .trim(from: 0, to: min(fraction, 1))
                                    .stroke(Theme.primaryText, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                                    .padding(0.75)
                            }
                            .frame(width: 12, height: 12)
                            .accessibilityHidden(true)
                    }
                    Text("上下文 \(contextPercent)").monospacedDigit()
                }
                .foregroundStyle(tint)
                .fixedSize()
            } else {
                Label("用量", systemImage: "info.circle").fixedSize()
            }
        }
        .help(contextWarning ?? Self.detailsHint)
        .accessibilityLabel(Self.title)
        .accessibilityValue(contextWarning ?? contextPercent.map { "\(LoomCopy.contextUsage) \($0)" } ?? "")
        .accessibilityHint(Self.detailsHint)
        .popover(isPresented: $showingDetails, arrowEdge: .top) { details }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(Self.title)
                .font(.system(size: Theme.textMd, weight: .semibold))
                .foregroundStyle(Theme.fg)
                .accessibilityAddTraits(.isHeader)

            contextDetails
            if let usage = store.usage {
                detailRow("输入", value: "\(formatTokenCount(usage.inputTokens)) Token")
                detailRow("输出", value: "\(formatTokenCount(usage.outputTokens)) Token")
                if let context = usage.contextTokens, context > 0 {
                    let cached = Double(usage.cachedInputTokens ?? 0) / Double(context)
                    detailRow("缓存比例", value: min(max(cached, 0), 1).formatted(.percent.precision(.fractionLength(0))))
                }
            } else if contextPercent == nil {
                Text("暂无用量数据")
            }
            if store.turnCount > 0 {
                detailRow("当前轮次", value: "第 \(store.turnCount) 轮")
            }
            if !version.isEmpty {
                detailRow("版本", value: version)
            }
        }
        .font(.system(size: Theme.textSm))
        .foregroundStyle(Theme.muted)
        .padding(14)
        .frame(width: 312, alignment: .leading)
        .background(Theme.bg1)
    }

    @ViewBuilder private var contextDetails: some View {
        if let fraction = store.occupancyFraction, let contextPercent,
           let occupancy = store.occupancy, let window = store.contextWindow
        {
            VStack(alignment: .leading, spacing: 5) {
                detailRow(LoomCopy.contextUsage, value: contextPercent)
                ProgressView(value: min(fraction, 1))
                    .tint(contextWarning == nil ? Theme.primary : Theme.warningText)
                    .accessibilityHidden(true)
                Text("\(formatTokenCount(occupancy)) / \(formatTokenCount(Int64(window))) Token")
                    .monospacedDigit()
                if let trigger = store.window?.compactTrigger, trigger > 0 {
                    Text("约在 \(formatTokenCount(Int64(trigger))) Token 时压缩上下文")
                }
            }
        }
    }

    private func detailRow(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).fixedSize()
            Spacer(minLength: 4)
            Text(value)
                .foregroundStyle(Theme.fg)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }
}
