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

/// Session header and reading column above the transcript, composer, and status bar.
///
/// Each pane is its own View reading only the SessionStore properties
/// it needs: @Observable tracks access per property, so a streaming
/// draft frame re-evaluates only the transcript; the header and status bar
/// don't rebuild at token rate.
struct ChatView: View {
    let store: SessionStore
    var sessionTitle: String?
    var workspaceName: String?
    var version: String = ""
    /// Model catalog for the composer picker (SessionListStore.models).
    var models: [MetaModels.ModelInfo] = []
    var gutter: CGFloat = Theme.conversationGutter
    var archived = false
    @Binding var viewMode: SessionViewMode
    let onReviewRequests: () -> Void
    @State private var reviewRequest = 0
    @State private var locateRequest: LocateRequest?
    @State private var traceTarget: TraceTarget?
    @State private var lastExecutionMode: SessionViewMode = .trace
    @State private var openedExecution = false
    @State private var editorFocused = false

    var body: some View {
        VStack(spacing: 0) {
            SessionHeaderView(
                store: store, sessionTitle: sessionTitle, workspaceName: workspaceName,
                archived: archived, viewMode: $viewMode, lastExecutionMode: lastExecutionMode,
                onReviewRequests: {
                    onReviewRequests()
                    viewMode = .chat
                    reviewRequest &+= 1
                },
            )
            .conversationColumn(gutter: gutter)

            sessionContent
        }
        .background(Theme.bg0)
        .onChange(of: viewMode, initial: true) { _, mode in
            if mode != .chat {
                openedExecution = true
                lastExecutionMode = mode
            }
        }
    }

    private var sessionContent: some View {
        VStack(spacing: 0) {
            ZStack {
                // Keep the transcript mounted to preserve its scroll position across view switches.
                TranscriptView(
                    store: store, locateRequest: $locateRequest, isReading: viewMode == .chat,
                    gutter: gutter, archived: archived, reviewRequest: reviewRequest, editorFocused: editorFocused,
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
            if viewMode == .chat {
                ActivityDock(store: store, gutter: gutter, locate: { locateRequest = .live(callId: $0) })
            }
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
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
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
            StatusBarView(store: store, version: version, gutter: gutter)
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
                    SessionNavigationTab(title: "时间线", icon: "list.bullet.rectangle", active: mode == .trace) { mode = .trace }
                    SessionNavigationTab(title: "执行图", icon: "point.3.connected.trianglepath.dotted", active: mode == .maze) { mode = .maze }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.bg1)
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

private struct SessionNavigationTab: View {
    let title: String
    var icon: String?
    let active: Bool
    let action: () -> Void
    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon).accessibilityHidden(true)
                }
                Text(title)
            }
            .font(.system(size: Theme.textSm, weight: active ? .semibold : .medium))
            .foregroundStyle(active ? Theme.primaryText : Theme.hint)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(active ? Theme.primary.opacity(0.13) : hovered ? Theme.bg2 : .clear,
                        in: .rect(cornerRadius: Theme.radiusSm))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.radiusSm)
                    .strokeBorder(focused ? Theme.primaryText : .clear)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private enum LocateRequest: Equatable {
    case trace(TraceConversationLocation)
    case tool(runId: String, callId: String)
    case live(callId: String?)
}

// MARK: - Live activity

private struct ActivityDock: View {
    let store: SessionStore
    let gutter: CGFloat
    let locate: (String) -> Void

    var body: some View {
        if let activity = store.liveActivity {
            HStack(spacing: 8) {
                activityContent(activity)
                Spacer(minLength: 4)
                if case let .executing(execution, _) = activity {
                    GhostButton(size: 11, minWidth: 24, minHeight: 26) {
                        locate(execution.callId)
                    } label: {
                        Image(systemName: "scope")
                    }
                    .help("定位正在运行的工具")
                    .accessibilityLabel("定位正在运行的工具")
                }
                Button(store.showsLiveProcess ? LoomCopy.collapseProcess : LoomCopy.revealProcess) {
                    store.setLiveProcessVisible(!store.showsLiveProcess)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Theme.primaryText)
                .fixedSize()
            }
            .font(.system(size: Theme.textSm))
            .padding(.horizontal, 12)
            .frame(height: 28)
            .conversationColumn(gutter: gutter)
        }
    }

    @ViewBuilder private func activityContent(_ activity: LiveTurnActivity) -> some View {
        switch activity {
        case .synchronizing:
            status("正在同步执行状态…", icon: "arrow.trianglehead.clockwise")
        case .disconnected:
            status("连接已断开", icon: "wifi.slash", tint: Theme.warningText)
        case .preparing:
            status("正在准备本轮请求…", icon: "sparkle")
        case .callingModel:
            status("正在调用模型…", icon: "sparkle")
        case .compacting:
            status(LoomCopy.compactingContext, icon: "arrow.down.right.and.arrow.up.left")
        case .coordinatingTools:
            status("正在调度工具…", icon: "gearshape")
        case .working:
            status(LoomCopy.running, icon: "sparkle")
        case .stopping:
            status(LoomCopy.stopping, icon: "stop.circle", tint: Theme.warningText)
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
                status(execution.name, icon: ToolMeta.icon(for: execution.name), detail: detail)
            }
        }
    }

    private func status(_ title: String, icon: String, detail: String? = nil, tint: Color = Theme.primaryText) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .frame(width: 14)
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

// MARK: - Session header

private struct SessionHeaderView: View {
    let store: SessionStore
    var sessionTitle: String?
    var workspaceName: String?
    var archived: Bool
    @Binding var viewMode: SessionViewMode
    let lastExecutionMode: SessionViewMode
    let onReviewRequests: () -> Void

    @State private var updatingShareLink = false

    var body: some View {
        HStack(spacing: 8) {
            titleCluster
                .frame(maxWidth: .infinity, alignment: .leading)
            navigation
            if !archived, !store.readOnly, store.pendingRequestCount > 0 {
                reviewButton
            }
            shareButton
            sessionMenu
        }
        .frame(height: Theme.sessionHeaderHeight)
        .overlay(alignment: .bottom) {
            Hairline(axis: .horizontal)
                .opacity(0.65)
                .allowsHitTesting(false)
        }
    }

    private var titleCluster: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(displayTitle)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Theme.heading)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
                .help(displayTitle)
            ViewThatFits(in: .horizontal) {
                sessionMetadata(compact: false)
                sessionMetadata(compact: true)
            }
        }
    }

    private func sessionMetadata(compact: Bool) -> some View {
        HStack(spacing: 7) {
            Label(workspaceName ?? LoomCopy.defaultWorkspace, systemImage: "folder")
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(workspaceName ?? LoomCopy.defaultWorkspace)
            statusPills(compact: compact)
        }
    }

    private var navigation: some View {
        HStack(spacing: 2) {
            SessionNavigationTab(title: "会话", active: viewMode == .chat) { viewMode = .chat }
            SessionNavigationTab(title: "执行", active: viewMode != .chat) { viewMode = lastExecutionMode }
                .help("查看时间线和执行图")
        }
        .fixedSize()
    }

    private var reviewButton: some View {
        Button(action: onReviewRequests) {
            Label(store.pendingRequestCount > 1 ? "处理 \(store.pendingRequestCount) 项" : reviewTitle,
                  systemImage: "exclamationmark.bubble")
                .fixedSize()
        }
        .buttonStyle(OutlineButtonStyle(color: Theme.warningText))
        .help(reviewTitle)
        .accessibilityLabel(reviewTitle)
    }

    private var shareButton: some View {
        GhostButton(size: Theme.textSm, minHeight: 30, action: confirmShare) {
            HStack(spacing: 5) {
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
            .fixedSize()
        }
        .disabled(updatingShareLink)
        .help(updatingShareLink ? "正在更新公开链接…" : "复制此会话的公开只读链接")
        .accessibilityLabel("分享会话")
        .accessibilityValue(updatingShareLink ? "正在更新公开链接" : "")
    }

    private var sessionMenu: some View {
        Menu {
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
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Theme.muted)
                .frame(width: 26, height: 28)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("更多会话操作")
        .accessibilityLabel("更多会话操作")
    }

    private func statusPills(compact: Bool) -> some View {
        HStack(spacing: 5) {
            if store.readOnly {
                StatusPill(color: Theme.warningText, text: "子代理 · 只读", symbol: "lock", compact: compact)
                    .help(store.readOnlyTitle)
            } else if archived {
                StatusPill(color: Theme.warningText, text: "已归档 · 只读", symbol: "archivebox", compact: compact)
            }
            statePill(compact: compact)
            connectionPill(compact: compact)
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

    /// Turn state, exceptional cases only (idle is the default and
    /// stays quiet). Pulses while the turn is in flight.
    @ViewBuilder private func statePill(compact: Bool) -> some View {
        switch store.state {
        case .running where viewMode != .chat && store.pendingRequestCount == 0:
            StatusPill(color: Theme.successText, text: LoomCopy.running, symbol: "bolt", compact: compact, pulses: true)
        case .awaitingApproval where viewMode != .chat && store.pendingRequestCount == 0:
            StatusPill(color: Theme.warningText, text: LoomCopy.awaitingApproval, symbol: "exclamationmark.bubble", compact: compact)
        case .cancelling where viewMode != .chat:
            StatusPill(color: Theme.warningText, text: LoomCopy.stopping, symbol: "stop.circle", compact: compact, pulses: true)
        case .closed where !archived:
            StatusPill(color: Theme.muted, text: "已关闭", symbol: "checkmark", compact: compact)
        case .fatal:
            StatusPill(color: Theme.errorText, text: "会话出错", symbol: "exclamationmark.circle", compact: compact)
        default:
            EmptyView()
        }
    }

    /// Connection state, exceptional cases only (live is the default
    /// and stays quiet — the WebUI's always-on "live" badge was
    /// noise).
    @ViewBuilder private func connectionPill(compact: Bool) -> some View {
        switch store.connection {
        case .live:
            EmptyView()
        case .connecting:
            StatusPill(color: Theme.muted, text: LoomCopy.connecting, symbol: "link", compact: compact)
        case let .offline(attempt):
            StatusPill(color: Theme.warningText, text: "正在重新连接…", symbol: "wifi.exclamationmark", compact: compact)
                .help("正在尝试第 \(attempt) 次重新连接")
        case .drained:
            StatusPill(color: Theme.errorText, text: "服务器已停止", symbol: "wifi.slash", compact: compact)
        }
    }
}

/// Compact metadata keeps the meaning of each badge without crowding out the title.
private struct StatusPill: View {
    let color: Color
    let text: String
    let symbol: String
    let compact: Bool
    var pulses = false

    var body: some View {
        HStack(spacing: 4) {
            if pulses, !compact {
                PulsingDot(color: color, size: 6)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .medium))
            }
            if !compact {
                Text(text)
            }
        }
        .font(.system(size: Theme.textXs, weight: .medium))
        .foregroundStyle(color)
        .padding(.horizontal, compact ? 5 : 7)
        .frame(height: 18)
        .background(color.opacity(0.12), in: Capsule())
        .help(text)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

// MARK: - Transcript (with the WebUI's edge scroll-fades)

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

    private var canInteract: Bool {
        !archived && !store.readOnly
    }

    private var pendingApprovalAnchor: ApprovalAnchor? {
        guard canInteract, let approval = store.pendingApprovals.first else { return nil }
        let placement: ApprovalAnchor.Placement = if let rowId = store.transcript.pendingApprovalRows[approval.approvalId] {
            .message(rowId)
        } else if store.draft?.toolModels[approval.callId]?.approvals.pending.contains(approval) == true {
            .draft
        } else {
            .fallback
        }
        return ApprovalAnchor(id: approval.scrollId, placement: placement)
    }

    private var approvalActions: ToolApprovalActions? {
        guard canInteract else { return nil }
        return ToolApprovalActions(
            shortcutsEnabled: isReading && !editorFocused && store.pendingRequestCount == 1
                && ConfirmCenter.shared.current == nil,
            resolvingIds: store.resolvingApprovalIds,
            resolve: { request, decision in
                Task { await store.resolveApproval(request, decision: decision) }
            },
        )
    }

    /// Tracks the bottom sentinel's visibility: scrolling up reveals
    /// the jump-to-bottom button; returning hides it. Measured
    /// GEOMETRICALLY via onGeometryChange in GLOBAL (window)
    /// coordinates: the transcript is an eager VStack — see the
    /// ScrollView comment — and eager children get no
    /// viewport-tracked onAppear/onDisappear, while the
    /// named-space/PreferenceKey variant depends on ScrollView
    /// background sizing semantics that differ across macOS
    /// releases. Global frames have no such ambiguity.
    @State private var awayFromBottom = false
    /// An inline approval may move a following reader away from the bottom.
    /// Keep following the pending approvals (then the tail) until they scroll.
    @State private var approvalScroll: TranscriptScrollRequest?
    @State private var observesProcessInput = false
    @State private var toolRevealRequest: ToolRevealRequest?
    @State private var locateSequence: UInt64 = 0
    @State private var locateTask: Task<Void, Never>?
    @State private var scrollFrame: CGRect = .zero
    @State private var sentinelMinY: CGFloat = 0
    /// Global minY of the sentinel at the content's TOP edge: the
    /// demand signal for growing the history window while the user
    /// reads upward (see the backfill loop).
    @State private var topSentinelMinY: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let bottomId = "transcript-bottom"

    /// At rest the sentinel's top sits just inside the viewport's
    /// bottom edge; requiring it to pass 8pt BEYOND means only a
    /// deliberate scroll-up reveals the button (fractional pinning
    /// and rubber-banding never flash it).
    private func updateAwayFromBottom() {
        guard scrollFrame.height > 0, sentinelMinY != 0 else { return }
        awayFromBottom = sentinelMinY > scrollFrame.maxY + 8
        // A programmatic jump to an approval (and back) is still following
        // the turn, even though it briefly moves away from the physical tail.
        if !awayFromBottom, approvalScroll?.target == .bottom {
            approvalScroll = nil
        }
        if isReading {
            store.setTranscriptFollowingBottom(!awayFromBottom || approvalScroll != nil)
        }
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
        backfilling ? store.projectedRows.suffix(tailWindow) : store.projectedRows[...]
    }

    var body: some View {
        let preservesReadingPosition = isReading && awayFromBottom && approvalScroll == nil && locateTask == nil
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
                VStack(alignment: .leading, spacing: 20) {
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

                    ForEach(visibleRows) { row in
                        transcriptRow(row, proxy: proxy)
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
                            .id("question-\(question.id)")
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

                    // Include the bottom inset in the scroll target; otherwise
                    // jumping here leaves the viewport short of the actual tail.
                    // Its global frame also drives the jump button's visibility.
                    Color.clear
                        .frame(height: 1)
                        .padding(.bottom, 12)
                        .id(Self.bottomId)
                        .modifier(TranscriptScrollTarget(target: .bottom))
                        .onGeometryChange(for: CGRect.self) { proxy in
                            proxy.frame(in: .global)
                        } action: { frame in
                            sentinelMinY = frame.minY
                            updateAwayFromBottom()
                        }
                }
                .padding(.top, 24)
                .conversationColumn(gutter: gutter)
                .environment(\.transcriptScrollRequest, approvalScroll)
                .backgroundPreferenceValue(TranscriptRowBounds.self) { anchors in
                    GeometryReader { geometry in
                        TranscriptInputObserver(
                            enabled: isReading && observesProcessInput,
                            readingLayout: TranscriptReadingLayout(
                                rows: anchors.mapValues { geometry[$0] },
                                tailWindow: tailWindow,
                                hasInlineApproval: !store.transcript.pendingApprovalRows.isEmpty,
                            ),
                            onScroll: { stopFollowingApproval() },
                            onSelection: { store.setTranscriptSelectingText($0) },
                        )
                    }
                }
            }
            // Follow the tail while streaming, but do not let content-size
            // changes (such as a fallback approval at the tail) snap a reader
            // out of history. The approval marker handles explicit jumps.
            .defaultScrollAnchor(awayFromBottom ? nil : .bottom)
            .onChange(of: isReading) { _, reading in
                if !reading {
                    approvalScroll = nil
                    store.setTranscriptSelectingText(false)
                } else {
                    updateAwayFromBottom()
                    if !awayFromBottom, pendingApprovalAnchor != nil {
                        revealLatest(proxy: proxy)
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
                    let gated = awayFromBottom && !nearRenderedTop
                    try? await Task.sleep(for: .milliseconds(gated ? 200 : 24))
                    // Scrolling and snapshot updates can occur during the sleep.
                    guard !Task.isCancelled else { return }
                    if tailWindow < store.projectedRows.count, !awayFromBottom || nearRenderedTop {
                        tailWindow += Self.backfillBatch
                    }
                }
                if !Task.isCancelled {
                    backfilling = false
                }
            }
            .overlay {
                if !store.hasLoaded, store.transcript.rows.isEmpty, store.lastError == nil {
                    ProgressView("正在加载会话内容…")
                } else if store.hasLoaded, store.turnCount == 0, store.transcript.rows.isEmpty,
                          !store.isBusy, store.pendingRequestCount == 0, store.turnFeedback == nil
                {
                    emptyConversation
                }
            }
            .overlay(alignment: .top) { scrollFade(fromTop: true) }
            .overlay(alignment: .bottom) { scrollFade(fromTop: false) }
            .overlay(alignment: .bottomTrailing) {
                if awayFromBottom {
                    Button {
                        revealLatest(proxy: proxy)
                    } label: {
                        jumpButtonLabel
                    }
                    .buttonStyle(.plain)
                    .help(pendingCount > 0 ? "跳到待处理请求" : "跳到最新消息")
                    .accessibilityLabel(pendingCount > 0 ? "跳到待处理请求" : "跳到最新消息")
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .conversationColumn(gutter: gutter)
                    .padding(.bottom, 12)
                    .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: awayFromBottom)
            .onChange(of: pendingApprovalAnchor, initial: true) { _, approval in
                guard isReading, canInteract else {
                    stopFollowingApproval()
                    return
                }
                // The bottom anchor follows content size, not a card that
                // appeared higher in the transcript or moved into a saved row.
                if approvalScroll != nil || (approval != nil && !awayFromBottom) {
                    revealLatest(proxy: proxy)
                }
            }
            .onChange(of: reviewRequest) { _, _ in
                guard isReading, pendingCount > 0 else { return }
                revealLatest(proxy: proxy)
            }
            .onChange(of: locateRequest) { _, request in
                guard let request else { return }
                locateRequest = nil
                locate(request, proxy: proxy)
            }
            .onChange(of: store.sessionId) { _, _ in
                stopFollowingApproval()
                locateTask?.cancel()
                locateTask = nil
                toolRevealRequest = nil
            }
            .onAppear {
                observesProcessInput = true
            }
            .onDisappear {
                observesProcessInput = false
                approvalScroll = nil
                store.setTranscriptSelectingText(false)
                locateTask?.cancel()
                locateTask = nil
                toolRevealRequest = nil
            }
        }
    }

    @ViewBuilder private func transcriptRow(_ row: TranscriptModel.Row, proxy: ScrollViewProxy) -> some View {
        switch row {
        case let .process(runId, expanded):
            if let summary = store.transcript.processSummaries[runId] {
                ProcessDisclosure(
                    expanded: expanded, summary: summary,
                    keepsOpenForApproval: store.transcript.pendingApprovalRuns.contains(runId),
                    toggle: {
                        let previousCount = store.projectedRows.count
                        store.setProcessExpanded(runId: runId, expanded: !expanded)
                        if backfilling {
                            tailWindow += max(0, store.projectedRows.count - previousCount)
                        }
                    },
                    onLocate: { locate(.tool(runId: runId, callId: $0), proxy: proxy) },
                )
            }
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
                        stopFollowingApproval()
                        store.setProcessExpanded(runId: run, expanded: true)
                        scrollToRow(model.source.message.id, proxy: proxy)
                    }
                },
            )
            .equatable()
            .id("chat-row-\(row.id)")
        case let .turnSummary(summary):
            closingReview(summary)
        }
    }

    private func messageRow(_ model: TranscriptModel.MessageRowModel, id: String) -> some View {
        // Streaming mutates only the draft; skip evaluation of unchanged rows.
        MessageRow(
            row: model,
            artifactLoader: { await store.artifactData($0) },
            hidesInterruptedStatus: store.turnFeedback != nil && !store.isBusy && id == store.transcript.rows.last?.id,
            toolRevealRequest: toolRevealRequest?.rowId == id ? toolRevealRequest : nil,
            approvalActions: store.transcript.pendingApprovalRows.values.contains(id) ? approvalActions : nil,
        )
        .equatable()
        .id("chat-row-\(id)")
        .background(alignment: .top) {
            if model.message.role == .user {
                Color.clear.frame(height: 0).id("chat-turn-\(id)")
            }
        }
    }

    private func closingReview(_ summary: TurnSummary) -> some View {
        TurnSummaryView(
            summary: summary,
            statsLoader: { runId, force in await store.runStats(runId: runId, forceRefresh: force) },
            reverter: canInteract && !store.isBusy ? { runId in try await store.revertRun(runId: runId) } : nil,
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
            )
        }
        if let approvalActions {
            ForEach(store.unmatchedApprovalTools, id: \.approvals.pending.first?.approvalId) { tool in
                ToolBlock(model: tool, approvalActions: approvalActions)
            }
        }
    }

    private var emptyConversation: some View {
        VStack(spacing: 9) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(Theme.primaryText)
                .accessibilityHidden(true)
            Text(canInteract ? "想做些什么？" : "此会话暂无消息")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(Theme.fg)
                .accessibilityAddTraits(.isHeader)
            if canInteract {
                Text("描述要完成的任务，或就此工作区提问。")
                    .font(.system(size: Theme.textMd))
                    .foregroundStyle(Theme.muted)
            }
        }
        .multilineTextAlignment(.center)
        .padding(gutter)
    }

    private var pendingCount: Int {
        canInteract ? store.pendingRequestCount : 0
    }

    private func revealLatest(proxy: ScrollViewProxy) {
        if let approval = pendingApprovalAnchor {
            locateTask?.cancel()
            locateTask = nil
            if case let .message(rowId) = approval.placement {
                materializeRow(rowId)
            }
            approvalScroll = TranscriptScrollRequest(target: .approval(approval.id))
            store.setTranscriptFollowingBottom(true)
        } else if canInteract, let question = store.pendingQuestions.first {
            stopFollowingApproval()
            scrollTo("question-\(question.id)", anchor: .top, proxy: proxy)
        } else if approvalScroll?.target != nil {
            if !awayFromBottom {
                approvalScroll = nil
            } else if approvalScroll?.target != .bottom {
                approvalScroll = TranscriptScrollRequest(target: .bottom)
            }
        } else {
            stopFollowingApproval()
            locateTask?.cancel()
            locateTask = nil
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                proxy.scrollTo(Self.bottomId, anchor: .bottom)
            }
        }
    }

    private func stopFollowingApproval() {
        guard approvalScroll != nil else { return }
        approvalScroll = nil
        updateAwayFromBottom()
    }

    /// The jump-to-bottom button: a plain arrow at rest, but a tinted
    /// "N ↓" capsule while requests are waiting — off-screen
    /// pending controls are the one thing a scrolled-up
    /// reader must not miss. A waiting approval escalates the tint to
    /// warning, mirroring the two cards' accents.
    @ViewBuilder private var jumpButtonLabel: some View {
        if pendingCount > 0 {
            let tint = store.pendingApprovals.isEmpty ? Theme.primary : Theme.warningText
            HStack(spacing: 6) {
                Image(systemName: store.pendingApprovals.isEmpty ? "questionmark" : "exclamationmark")
                    .font(.system(size: 10, weight: .bold))
                Text("\(pendingCount)")
                    .font(.system(size: Theme.textXs, weight: .semibold))
                Image(systemName: "arrow.down")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Theme.bg1, in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(0.6), lineWidth: 1))
            .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
        } else {
            Image(systemName: "arrow.down")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.muted)
                .frame(width: 28, height: 28)
                .background(Theme.bg1, in: Circle())
                .overlay(Circle().strokeBorder(Theme.bg2, lineWidth: 1))
                .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
        }
    }

    private var turnAnchors: [Int: String] {
        var result: [Int: String] = [:]
        var turn = 0
        for row in store.transcript.rows {
            if case let .message(model) = row, model.message.opensTurn {
                turn += 1
                result[turn] = row.id
            }
        }
        return result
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
        stopFollowingApproval()
        let callId: String?
        let runId: String?
        let fallbackTurn: Int?
        switch request {
        case let .trace(location):
            if let tool = location.callId, location.messageId == nil, store.draft?.tool(callId: tool) != nil {
                store.setLiveProcessVisible(true)
                scrollTo(ToolRevealRequest.scrollId(callId: tool), proxy: proxy)
                return
            }
            (callId, runId, fallbackTurn) = (location.callId, location.runId, location.turn)
        case let .tool(run, tool):
            (callId, runId, fallbackTurn) = (tool, run, nil)
        case let .live(tool):
            store.setLiveProcessVisible(true)
            if let tool, store.draft?.tool(callId: tool) != nil {
                scrollTo(ToolRevealRequest.scrollId(callId: tool), proxy: proxy)
                return
            }
            (callId, runId, fallbackTurn) = (tool, store.activeRunId, nil)
        }

        if let callId, let location = store.revealTool(callId: callId, runId: runId) {
            locateSequence &+= 1
            toolRevealRequest = ToolRevealRequest(callId: callId, sequence: locateSequence, rowId: location.rowId)
            scrollToRow(location.rowId, targetId: location.scrollId, proxy: proxy)
        } else if case let .trace(location) = request, let id = location.messageId,
                  store.transcript.rows.contains(where: { $0.id == id })
        {
            if let runId, store.transcript.processes[runId] != nil {
                store.setProcessExpanded(runId: runId, expanded: true)
            }
            if runId == store.activeRunId, store.isBusy {
                store.setLiveProcessVisible(true)
            }
            scrollToRow(id, proxy: proxy)
        } else if let fallbackTurn, let messageId = turnAnchors[fallbackTurn] {
            scrollToRow(messageId, targetId: "chat-turn-\(messageId)", anchor: .top, proxy: proxy)
        } else if case .live = request {
            scrollTo(Self.bottomId, anchor: .bottom, proxy: proxy)
        }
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
        scrollTo(targetId ?? rowAnchor, first: rowAnchor, anchor: anchor, proxy: proxy)
    }

    private func scrollTo(
        _ targetId: String, first: String? = nil, anchor: UnitPoint = .center, proxy: ScrollViewProxy,
    ) {
        locateTask?.cancel()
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
            locateTask = nil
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

private let transcriptEdgeFadeHeight: CGFloat = 28

private struct TranscriptScrollRequest: Equatable {
    let target: TranscriptScrollTarget.Target
    let revision = UUID()
}

private extension EnvironmentValues {
    @Entry var transcriptScrollRequest: TranscriptScrollRequest? = nil
}

/// Reveals the actual laid-out card (or tail). An approval can be nested
/// inside a newly materialized history row, where ScrollViewProxy may not
/// yet resolve its ID or the bottom anchor may overwrite the scroll.
struct TranscriptScrollTarget: ViewModifier {
    enum Target: Equatable {
        case approval(String)
        case bottom
        case diffPreview
    }

    let target: Target
    @Environment(\.transcriptScrollRequest) private var request

    func body(content: Content) -> some View {
        content.background {
            if let request, request.target == target {
                TranscriptScrollMarker(target: target)
                    .id(request.revision)
            }
        }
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

    var body: some View {
        TranscriptScrollBridge(target: target)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct TranscriptScrollBridge: NSViewRepresentable {
    let target: TranscriptScrollTarget.Target

    func makeNSView(context _: Context) -> TranscriptScrollMarkerView {
        let preview = target == .diffPreview
        let view = TranscriptScrollMarkerView(
            revealHeight: preview ? 144 : .infinity,
            viewportInset: preview ? transcriptEdgeFadeHeight : 0,
        )
        if case let .approval(id) = target {
            view.identifier = NSUserInterfaceItemIdentifier(id)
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
    private var needsReveal = true
    private var revealTask: Task<Void, Never>?

    init(revealHeight: CGFloat, viewportInset: CGFloat) {
        self.revealHeight = revealHeight
        self.viewportInset = viewportInset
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
        // Run after the layout pass, including the activity dock resizing the viewport.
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
        }
    }
}

struct ProcessDisclosure: View {
    let expanded: Bool
    let summary: ProcessSummary
    let keepsOpenForApproval: Bool
    let toggle: () -> Void
    let onLocate: (String) -> Void

    var title: String {
        elapsed.map { "\(LoomCopy.executionProcess) · \($0)" } ?? LoomCopy.executionProcess
    }

    private var elapsed: String? {
        summary.durationMs.map(formatDuration)
    }

    var body: some View {
        HStack(spacing: 6) {
            GhostButton(size: Theme.textSm, minWidth: 24, minHeight: 24, action: toggle) {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .accessibilityHidden(true)
                    Text(LoomCopy.executionProcess).fontWeight(.medium)
                    if let elapsed {
                        Text("· \(elapsed)")
                            .monospacedDigit()
                            .foregroundStyle(Theme.muted)
                    }
                }
                .lineLimit(1)
            }
            .disabled(keepsOpenForApproval)
            .help(keepsOpenForApproval ? "等待审批，暂不能折叠" : (expanded ? LoomCopy.collapseProcess : LoomCopy.revealProcess))
            .accessibilityLabel(title)
            .accessibilityValue(expanded ? LoomCopy.expanded : LoomCopy.collapsed)

            if let issue = summary.firstIssue {
                Button { onLocate(issue.id) } label: {
                    Label(summary.issueLabel, systemImage: "exclamationmark.triangle")
                        .font(.system(size: Theme.textSm, weight: .medium))
                        .foregroundStyle(Theme.warningText)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 26)
                        .background(Theme.warningText.opacity(0.10), in: .rect(cornerRadius: Theme.radiusSm))
                }
                .buttonStyle(.plain)
                .help("定位第一个失败或取消的工具调用")
                .accessibilityLabel("\(summary.issueLabel)。定位第一个失败或取消的工具调用")
                .fixedSize()
            }

            if expanded, !summary.tools.isEmpty {
                Menu {
                    ForEach(summary.tools) { tool in
                        Button { onLocate(tool.id) } label: {
                            let name = tool.target.map { "\(tool.name) · \($0)" } ?? tool.name
                            switch tool.status {
                            case .failed:
                                Label("失败：\(name)", systemImage: "exclamationmark.triangle")
                            case .cancelled:
                                Label("已取消：\(name)", systemImage: "nosign")
                            default:
                                Label(name, systemImage: ToolMeta.icon(for: tool.name))
                            }
                        }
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
}

/// Follow native user scrolling and transcript text selection without
/// turning unrelated buttons or keys into a persistent fold preference.
@MainActor
private struct TranscriptInputObserver: NSViewRepresentable {
    let enabled: Bool
    let readingLayout: TranscriptReadingLayout
    let onScroll: @MainActor () -> Void
    let onSelection: @MainActor (Bool) -> Void

    func makeNSView(context _: Context) -> TranscriptInputEventView {
        TranscriptInputEventView()
    }

    func updateNSView(_ view: TranscriptInputEventView, context _: Context) {
        view.update(enabled: enabled, onScroll: onScroll, onSelection: onSelection)
        view.updateReadingLayout(readingLayout)
    }

    static func dismantleNSView(_ view: TranscriptInputEventView, coordinator _: ()) {
        view.update(enabled: false, onScroll: nil, onSelection: nil)
    }
}

@MainActor
private final class TranscriptInputEventView: NSView {
    private var monitor: Any?
    private weak var observedScroll: NSScrollView?
    private weak var selectedTextView: NSTextView?
    private var enabled = false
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
        enabled: Bool, onScroll: (@MainActor () -> Void)?, onSelection: (@MainActor (Bool) -> Void)?,
    ) {
        self.enabled = enabled
        self.onScroll = onScroll
        self.onSelection = onSelection
        updateMonitor()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateMonitor()
    }

    private func updateMonitor() {
        guard enabled, window != nil, let scroll = enclosingScrollView else {
            stopObserving()
            return
        }
        if observedScroll !== scroll {
            stopObserving()
            observedScroll = scroll
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(willStartLiveScroll), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            center.addObserver(self, selector: #selector(didScroll), name: NSScrollView.didLiveScrollNotification, object: scroll)
            center.addObserver(self, selector: #selector(didEndLiveScroll), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            center.addObserver(self, selector: #selector(selectionChanged), name: NSTextView.didChangeSelectionNotification, object: nil)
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

    func updateReadingLayout(_ layout: TranscriptReadingLayout) {
        guard enabled, layout != readingLayout else { return }
        readingLayout = layout
        guard !liveScrolling, let scroll = observedScroll, !layout.rows.isEmpty, !previousReadingLayout.rows.isEmpty,
              layout.tailWindow == previousReadingLayout.tailWindow,
              layout.hasInlineApproval || previousReadingLayout.hasInlineApproval
        else {
            resetReadingAnchor()
            return
        }
        guard readingAdjustment == nil else { return }
        let viewport = convert(scroll.contentView.bounds, from: scroll.contentView)
        let origin = scroll.contentView.bounds.origin
        // After an inline approval reflows, retain the top stable row and
        // its offset. Backfill has its own behavior when the reader reaches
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
        resetReadingAnchor()
        onScroll?()
    }

    @objc private func didEndLiveScroll(_: Notification) {
        liveScrolling = false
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
            .padding(12)
            .frame(maxWidth: Theme.proseWidth, alignment: .leading)
            .background(Theme.warning.opacity(0.07), in: .rect(cornerRadius: Theme.radiusMd))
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
        HStack(spacing: 0) {
            GhostButton(size: Theme.textXs, minHeight: 26) {
                showingDetails.toggle()
            } label: {
                if let contextWarning {
                    Label(contextWarning, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Theme.warningText)
                } else {
                    Label(Self.title, systemImage: "info.circle")
                }
            }
            .help(Self.detailsHint)
            .accessibilityLabel(contextWarning ?? Self.title)
            .accessibilityHint(Self.detailsHint)
            .popover(isPresented: $showingDetails, arrowEdge: .top) {
                details
            }

            // Only the empty space drags the window; it must not steal button clicks.
            Color.clear
                .frame(height: 26)
                .contentShape(Rectangle())
                .windowDragSurface()
                .accessibilityHidden(true)
        }
        .conversationColumn(gutter: gutter)
        .padding(.bottom, 3)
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
