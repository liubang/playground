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
    @State private var traceTurn: Int?
    @State private var editorFocused = false

    var body: some View {
        VStack(spacing: 0) {
            SessionHeaderView(
                store: store, sessionTitle: sessionTitle, workspaceName: workspaceName,
                archived: archived, viewMode: $viewMode,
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
                if viewMode == .trace {
                    SessionTraceView(store: store, locateInChat: { turn, callId in
                        locateRequest = LocateRequest(turn: turn, callId: callId)
                        viewMode = .chat
                    }, targetTurn: $traceTurn)
                } else if viewMode == .maze {
                    SessionMazeView(store: store, locateInTrace: { turn in
                        traceTurn = turn
                        viewMode = .trace
                    })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Keep ComposerView mounted when switching Chat ↔ Trace/Maze so
            // PlanPanel state (expanded/retired/elapsed) survives tab switches.
            if archived || store.readOnly {
                if viewMode == .chat {
                    Label(
                        archived ? "Archived session · Read-only" : "Sub-agent session · Read-only",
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
            Hairline(axis: .horizontal)
            StatusBarView(store: store, version: version, gutter: gutter)
        }
    }
}

enum SessionViewMode: Hashable {
    case chat, trace, maze

    var activityTitle: String {
        switch self {
        case .chat: "Activity"
        case .trace: "Trace"
        case .maze: "Maze"
        }
    }
}

/// A trace-side "Locate in conversation" request: the tool call's row
/// when the trace row has a callId, else the turn's user-message anchor.
private struct LocateRequest: Equatable {
    let turn: Int
    let callId: String?
}

// MARK: - Session header

private struct SessionHeaderView: View {
    let store: SessionStore
    var sessionTitle: String?
    var workspaceName: String?
    var archived: Bool
    @Binding var viewMode: SessionViewMode
    let onReviewRequests: () -> Void

    @State private var updatingShareLink = false
    @State private var conversationHovered = false
    @FocusState private var conversationFocused: Bool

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
                .allowsHitTesting(false)
        }
    }

    private var titleCluster: some View {
        VStack(alignment: .leading, spacing: 2) {
            ViewThatFits(in: .horizontal) {
                sessionMetadata(compact: false)
                sessionMetadata(compact: true)
            }
            Text(displayTitle)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Theme.fg)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
                .help(displayTitle)
        }
    }

    private func sessionMetadata(compact: Bool) -> some View {
        HStack(spacing: 7) {
            Label(workspaceName ?? "Workspace", systemImage: "folder")
                .font(.system(size: Theme.textXs, weight: .medium))
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(workspaceName ?? "Workspace")
            statusPills(compact: compact)
        }
    }

    private var navigation: some View {
        HStack(spacing: 2) {
            Button {
                viewMode = .chat
            } label: {
                navigationLabel("Conversation", active: viewMode == .chat, hovered: conversationHovered)
                    .overlay {
                        RoundedRectangle(cornerRadius: Theme.radiusSm)
                            .strokeBorder(conversationFocused ? Theme.primaryText : .clear)
                            .allowsHitTesting(false)
                    }
            }
            .buttonStyle(.plain)
            .focused($conversationFocused)
            .onHover { conversationHovered = $0 }
            .accessibilityAddTraits(viewMode == .chat ? .isSelected : [])

            Menu {
                Button { viewMode = .trace } label: {
                    Label("Execution Trace", systemImage: viewMode == .trace ? "checkmark" : "list.bullet.rectangle")
                }
                Button { viewMode = .maze } label: {
                    Label("Agent Graph (Maze)", systemImage: viewMode == .maze ? "checkmark" : "point.3.connected.trianglepath.dotted")
                }
            } label: {
                navigationLabel(viewMode.activityTitle, active: viewMode != .chat, showsChevron: true)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .help("Explore the execution trace or agent graph")
            .accessibilityLabel("Activity")
            .accessibilityValue(viewMode == .chat ? "Choose an activity view" : viewMode.activityTitle)
            .accessibilityAddTraits(viewMode != .chat ? .isSelected : [])
        }
        .padding(3)
        .background(Theme.bg1, in: .rect(cornerRadius: Theme.radiusMd))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusMd)
                .strokeBorder(Theme.lineSoft)
                .allowsHitTesting(false)
        }
        .fixedSize()
    }

    private func navigationLabel(_ title: String, active: Bool, showsChevron: Bool = false, hovered: Bool = false) -> some View {
        HStack(spacing: 5) {
            Text(title)
            if showsChevron {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
        }
        .font(.system(size: Theme.textSm, weight: active ? .semibold : .medium))
        .foregroundStyle(active ? Theme.primaryText : Theme.muted)
        .padding(.horizontal, 9)
        .frame(height: 25)
        .background(active ? Theme.primary.opacity(0.13) : hovered ? Theme.bg2 : .clear, in: .rect(cornerRadius: Theme.radiusSm))
        .contentShape(Rectangle())
    }

    private var reviewButton: some View {
        Button(action: onReviewRequests) {
            Label(store.pendingRequestCount > 1 ? "Review \(store.pendingRequestCount)" : "Review", systemImage: "exclamationmark.bubble")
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
                Text("Share").fontWeight(.medium)
            }
            .fixedSize()
        }
        .disabled(updatingShareLink)
        .help(updatingShareLink ? "Updating public link…" : "Copy a public read-only link to this session")
        .accessibilityLabel("Share session")
        .accessibilityValue(updatingShareLink ? "Updating public link" : "")
    }

    private var sessionMenu: some View {
        Menu {
            Button("Copy Session ID") {
                copy(store.sessionId)
                ToastCenter.shared.post("Session ID copied", info: true)
            }
            Button("Compact Context on Next Turn") {
                viewMode = .chat
                Task { await store.requestCompaction() }
            }
            .disabled(archived || store.readOnly || store.state != .idle)
            Divider()
            Button("Revoke Public Share Link…", role: .destructive, action: confirmUnshare)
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
        .help("More session actions")
        .accessibilityLabel("More session actions")
    }

    private func statusPills(compact: Bool) -> some View {
        HStack(spacing: 5) {
            if store.readOnly {
                StatusPill(color: Theme.warningText, text: "Sub-agent · read-only", symbol: "lock", compact: compact)
                    .help(store.readOnlyTitle)
            } else if archived {
                StatusPill(color: Theme.warningText, text: "Archived · read-only", symbol: "archivebox", compact: compact)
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
        return archived ? "Untitled session" : "New session"
    }

    private var reviewTitle: String {
        if store.pendingRequestCount > 1 {
            return "Review \(store.pendingRequestCount) requests"
        }
        return store.pendingApprovals.isEmpty ? "Answer question" : "Review approval"
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func confirmShare() {
        ConfirmCenter.shared.ask(ConfirmRequest(
            title: "Share this session?",
            message: "Anyone with the link can read this conversation and its tool output.",
            confirmTitle: "Copy Public Link",
            danger: false,
        ) { updateShareLink(revoke: false) })
    }

    private func confirmUnshare() {
        ConfirmCenter.shared.ask(ConfirmRequest(
            title: "Revoke this link?",
            message: "The public link will stop working immediately.",
            confirmTitle: "Revoke Link",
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
                    ToastCenter.shared.post("Public link revoked", info: true)
                } else {
                    let link = try await store.shareLink()
                    copy(link)
                    ToastCenter.shared.post("Public read-only link copied", info: true)
                }
            } catch {
                let operation = revoke ? "revoke" : "create"
                ToastCenter.shared.post("Couldn’t \(operation) the public link. \(error.localizedDescription)")
            }
        }
    }

    /// Turn state, exceptional cases only (idle is the default and
    /// stays quiet). Pulses while the turn is in flight.
    @ViewBuilder private func statePill(compact: Bool) -> some View {
        switch store.state {
        case .running where store.pendingRequestCount == 0:
            StatusPill(color: Theme.successText, text: "Running", symbol: "bolt", compact: compact, pulses: true)
        case .awaitingApproval where store.pendingRequestCount == 0:
            StatusPill(color: Theme.warningText, text: "Awaiting approval", symbol: "exclamationmark.bubble", compact: compact)
        case .cancelling:
            StatusPill(color: Theme.warningText, text: "Stopping…", symbol: "stop.circle", compact: compact, pulses: true)
        case .closed where !archived:
            StatusPill(color: Theme.muted, text: "Closed", symbol: "checkmark", compact: compact)
        case .fatal:
            StatusPill(color: Theme.errorText, text: "Session error", symbol: "exclamationmark.circle", compact: compact)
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
            StatusPill(color: Theme.muted, text: "Connecting…", symbol: "link", compact: compact)
        case let .offline(attempt):
            StatusPill(color: Theme.warningText, text: "Reconnecting…", symbol: "wifi.exclamationmark", compact: compact)
                .help("Reconnecting to the server (attempt \(attempt))")
        case .drained:
            StatusPill(color: Theme.errorText, text: "Server shut down", symbol: "wifi.slash", compact: compact)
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

    private var pendingAnchor: String? {
        guard canInteract else { return nil }
        if let approval = store.pendingApprovals.first {
            return "approval-\(approval.approvalId)"
        }
        if let question = store.pendingQuestions.first {
            return "question-\(question.id)"
        }
        return nil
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
        awayFromBottom = sentinelMinY > scrollFrame.maxY + 8
        if #available(macOS 15.0, *), scrollFrame.height > 0, sentinelMinY != 0 {
            store.setTranscriptFollowingBottom(isReading && !awayFromBottom)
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
                        switch row {
                        case let .process(runId, expanded):
                            ProcessDisclosure(expanded: expanded) {
                                let previousCount = store.projectedRows.count
                                store.setProcessExpanded(runId: runId, expanded: !expanded)
                                if backfilling {
                                    tailWindow += max(0, store.projectedRows.count - previousCount)
                                }
                            }
                        case let .message(model):
                            MessageRow(
                                row: model,
                                artifactLoader: { await store.artifactData($0) },
                                hidesInterruptedStatus: store.turnFeedback != nil && !store.isBusy
                                    && row.id == store.transcript.rows.last?.id,
                                toolRevealRequest: toolRevealRequest,
                            )
                            // Rows are values precomputed at turn
                            // boundaries: a streaming frame only mutates
                            // the draft, so unchanged rows skip body
                            // evaluation entirely.
                            .equatable()
                            .id("chat-row-\(row.id)")
                            .background(alignment: .top) {
                                if model.message.role == .user {
                                    Color.clear.frame(height: 0).id("chat-turn-\(row.id)")
                                }
                            }
                        case let .delivery(model):
                            DeliveryRow(
                                row: model,
                                artifactLoader: { await store.artifactData($0) },
                                onShowProcess: { callId in
                                    guard let run = model.source.message.metadata?["run_id"] else { return }
                                    let previousCount = store.projectedRows.count
                                    store.setProcessExpanded(runId: run, expanded: true)
                                    if backfilling {
                                        tailWindow += max(0, store.projectedRows.count - previousCount)
                                        if let index = store.projectedRows.firstIndex(where: { $0.id == model.source.message.id }),
                                           index < store.projectedRows.count - tailWindow
                                        {
                                            tailWindow = store.projectedRows.count
                                        }
                                    }
                                    locateTask?.cancel()
                                    locateSequence &+= 1
                                    let reveal = ToolRevealRequest(callId: callId, sequence: locateSequence)
                                    store.revealTool(reveal)
                                    toolRevealRequest = reveal
                                    locateTask = Task { @MainActor in
                                        await Task.yield()
                                        guard !Task.isCancelled, toolRevealRequest == reveal else { return }
                                        proxy.scrollTo("chat-row-\(model.source.message.id)", anchor: .center)
                                        for delay in [80, 240] {
                                            do {
                                                try await Task.sleep(for: .milliseconds(delay))
                                            } catch { return }
                                            guard !Task.isCancelled, toolRevealRequest == reveal else { return }
                                            proxy.scrollTo(callId.map { ToolRevealRequest.scrollId(callId: $0) }
                                                ?? "chat-row-\(model.source.message.id)", anchor: .center)
                                        }
                                    }
                                },
                            )
                            .equatable()
                            .id("chat-row-\(row.id)")
                        case let .turnSummary(summary):
                            // .block-turn-summary: the turn's closing
                            // review card. Revert stays hidden for
                            // read-only (sub-agent) sessions.
                            TurnSummaryView(
                                summary: summary,
                                statsLoader: { runId, force in
                                    await store.runStats(runId: runId, forceRefresh: force)
                                },
                                reverter: canInteract ? { runId in await store.revertRun(runId: runId) } : nil,
                            )
                            .equatable()
                        }
                    }

                    // Resolved pending cards fold into one-line
                    // receipts where the interaction happened —
                    // between the settled history and the live draft
                    // (WebUI collapseApproval / collapseQuestion).
                    ForEach(store.visibleResolvedReceipts) { receipt in
                        ResolvedReceiptView(receipt: receipt)
                    }

                    if let draft = store.draft, !draft.isEmpty {
                        DraftView(
                            draft: draft,
                            artifactLoader: { await store.artifactData($0) },
                        )
                    } else if store.state == .running || store.state == .cancelling {
                        ThinkingDots()
                    }

                    // Pending requests render IN the flow at the
                    // transcript tail: the agent is parked waiting for
                    // the answer, so nothing can arrive after them
                    // (WebUI addApprovalCard/addQuestionCard append to
                    // the block stream). Docking them above the
                    // composer severed the question from the
                    // conversation it belongs to.
                    if canInteract {
                        ForEach(store.pendingApprovals, id: \.approvalId) { approval in
                            ApprovalCard(
                                approval: approval,
                                shortcutsEnabled: isReading && !editorFocused && store.pendingRequestCount == 1
                                    && ConfirmCenter.shared.current == nil,
                            ) { decision, always, trust in
                                Task {
                                    await store.resolveApproval(approval, decision: decision, always: always, trust: trust)
                                }
                            }
                            .id("approval-\(approval.approvalId)")
                        }
                        ForEach(store.pendingQuestions, id: \.id) { question in
                            QuestionCard(question: question) { selected, custom, skipped in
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

                    // Bottom sentinel: its global (window) frame
                    // drives the jump button's visibility (see
                    // awayFromBottom).
                    Color.clear
                        .frame(height: 1)
                        .id(Self.bottomId)
                        .onGeometryChange(for: CGRect.self) { proxy in
                            proxy.frame(in: .global)
                        } action: { frame in
                            sentinelMinY = frame.minY
                            updateAwayFromBottom()
                        }
                }
                .padding(.top, 24)
                .padding(.bottom, 12)
                .conversationColumn(gutter: gutter)
            }
            // Pins the view to the latest content, including while a turn
            // streams — but releases as soon as the user scrolls up, unlike
            // a scrollToBottom-on-every-change loop. Backfilled history is
            // inserted ABOVE the visible region, so the anchor's exact
            // VStack heights keep the pinned end stable while it grows.
            .defaultScrollAnchor(.bottom)
            .modifier(ProcessReadingIntent {
                // Explicit wheel/trackpad input, not a changing layout sentinel.
                store.holdCurrentProcessOpen()
            })
            .background {
                ProcessInputObserver(enabled: isReading && observesProcessInput) {
                    store.holdCurrentProcessOpen()
                }
            }
            .onChange(of: isReading) { _, reading in
                if !reading {
                    store.holdCurrentProcessOpen()
                }
                updateAwayFromBottom()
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
                    if tailWindow < count, !gated {
                        tailWindow += Self.backfillBatch
                    }
                }
                if !Task.isCancelled {
                    backfilling = false
                }
            }
            .overlay {
                if !store.hasLoaded, store.transcript.rows.isEmpty, store.lastError == nil {
                    ProgressView("Loading conversation…")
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
                    .help(pendingCount > 0 ? "Jump to the pending request" : "Jump to the latest message")
                    .accessibilityLabel(pendingCount > 0 ? "Jump to pending request" : "Jump to bottom")
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .conversationColumn(gutter: gutter)
                    .padding(.bottom, 12)
                    .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: awayFromBottom)
            .onChange(of: reviewRequest) { _, _ in
                guard isReading, pendingAnchor != nil else { return }
                revealLatest(proxy: proxy)
            }
            .onChange(of: locateRequest) { _, request in
                guard let request else { return }
                locateRequest = nil
                locate(request, proxy: proxy)
            }
            .onChange(of: store.sessionId) { _, _ in
                locateTask?.cancel()
                locateTask = nil
                toolRevealRequest = nil
            }
            .onAppear {
                observesProcessInput = true
            }
            .onDisappear {
                observesProcessInput = false
                store.holdCurrentProcessOpen()
                store.setTranscriptFollowingBottom(false)
                locateTask?.cancel()
                locateTask = nil
                toolRevealRequest = nil
            }
        }
    }

    private var emptyConversation: some View {
        VStack(spacing: 9) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(Theme.primaryText)
                .accessibilityHidden(true)
            Text(canInteract ? "What are we working on?" : "No messages in this session")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(Theme.fg)
                .accessibilityAddTraits(.isHeader)
            if canInteract {
                Text("Describe a task or ask a question about this workspace.")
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
        locateTask?.cancel()
        if let pendingAnchor {
            // Show the request's context first, not only the buttons at the tail.
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                proxy.scrollTo(pendingAnchor, anchor: .top)
            }
        } else {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                proxy.scrollTo(Self.bottomId, anchor: .bottom)
            }
        }
    }

    /// The jump-to-bottom button: a plain arrow at rest, but a tinted
    /// "N ↓" capsule while unresolved requests wait at the tail —
    /// off-screen pending cards are the one thing a scrolled-up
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
            if case let .message(model) = row, model.message.role == .user,
               !model.message.isInternalContinuation
            {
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
        locateTask?.cancel()
        locateSequence &+= 1
        let reveal = ToolRevealRequest(callId: request.callId, sequence: locateSequence)
        store.revealTool(reveal)
        toolRevealRequest = reveal
        let rows = store.projectedRows
        var targetId: String?
        var targetRowId: String?
        var anchor: UnitPoint = .center
        if let callId = request.callId,
           let location = store.transcript.toolLocation(callId: callId)
        {
            targetId = location.scrollId
            targetRowId = location.rowId
        } else if let messageId = turnAnchors[request.turn] {
            targetId = "chat-turn-\(messageId)"
            targetRowId = messageId
            anchor = .top
        }
        guard let targetId, let targetRowId else { return }

        if backfilling,
           let index = rows.firstIndex(where: { $0.id == targetRowId }),
           index < rows.count - tailWindow
        {
            tailWindow = rows.count
        }

        // First materialize the enclosing row (also works with a lazy stack).
        // The tool anchor only exists after the group's reveal has laid out.
        locateTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, toolRevealRequest == reveal else { return }
            proxy.scrollTo("chat-row-\(targetRowId)", anchor: anchor)
            for delay in [80, 240] {
                do {
                    try await Task.sleep(for: .milliseconds(delay))
                } catch {
                    return
                }
                guard !Task.isCancelled, toolRevealRequest == reveal else { return }
                proxy.scrollTo(targetId, anchor: anchor)
            }
        }
    }

    private func scrollFade(fromTop: Bool) -> some View {
        LinearGradient(
            colors: [Theme.bg0, Theme.bg0.opacity(0)],
            startPoint: fromTop ? .top : .bottom,
            endPoint: fromTop ? .bottom : .top,
        )
        .frame(height: 28)
        .allowsHitTesting(false)
    }
}

private struct ProcessDisclosure: View {
    let expanded: Bool
    let toggle: () -> Void
    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 5) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                Text(expanded ? "Hide processing details" : "View processing details")
            }
            .font(.system(size: Theme.textXs))
            .foregroundStyle(hovered || focused ? Theme.fg : Theme.muted)
            .padding(.horizontal, 6)
            .frame(minHeight: 28)
            .contentShape(Rectangle())
            .background(hovered ? Theme.bg2 : Color.clear, in: RoundedRectangle(cornerRadius: Theme.radiusSm))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusSm).strokeBorder(focused ? Theme.muted : Color.clear))
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { hovered = $0 }
        .help(expanded ? "Hide this turn's process" : "Show this turn's process")
        .accessibilityLabel(expanded ? "Hide processing details" : "View processing details")
        .accessibilityHint("Toggle this turn's process")
    }
}

/// Observe input before a drag selection can outlive the running turn. This
/// background view neither receives clicks nor changes the first responder.
@MainActor
private struct ProcessInputObserver: NSViewRepresentable {
    let enabled: Bool
    let interact: @MainActor () -> Void

    func makeNSView(context _: Context) -> ProcessInputEventView {
        let view = ProcessInputEventView()
        view.update(enabled: enabled, interact: interact)
        return view
    }

    func updateNSView(_ nsView: ProcessInputEventView, context _: Context) {
        nsView.update(enabled: enabled, interact: interact)
    }

    static func dismantleNSView(_ nsView: ProcessInputEventView, coordinator _: ()) {
        nsView.update(enabled: false, interact: nil)
    }
}

@MainActor
private final class ProcessInputEventView: NSView {
    private var monitor: Any?
    private var enabled = false
    private var interact: (@MainActor () -> Void)?

    override var acceptsFirstResponder: Bool {
        false
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    func update(enabled: Bool, interact: (@MainActor () -> Void)?) {
        self.enabled = enabled
        self.interact = enabled ? interact : nil
        updateMonitor()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateMonitor()
    }

    private func updateMonitor() {
        guard enabled, window != nil else {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            return
        }
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            // AppKit delivers local monitors synchronously on the main thread;
            // do not defer the hold until after text selection has started.
            MainActor.assumeIsolated {
                self?.observe(event)
            }
            return event
        }
    }

    private func observe(_ event: NSEvent) {
        guard enabled, let window, event.window === window,
              !isHiddenOrHasHiddenAncestor else { return }
        // Keyboard selection can use a field editor outside this NSView's
        // ancestry. Conservatively protect the whole same window for keyDown.
        guard event.type == .keyDown || bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        interact?()
    }
}

/// Scroll phases report user input; geometry alone also changes during layout.
/// On older systems without phases, automatic folding stays disabled.
private struct ProcessReadingIntent: ViewModifier {
    let interact: () -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.onScrollPhaseChange { _, phase in
                if phase == .tracking || phase == .interacting {
                    interact()
                }
            }
        } else {
            content
        }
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
                Label("Response interrupted", systemImage: "exclamationmark.circle")
                    .font(.system(size: Theme.textMd, weight: .semibold))
                    .foregroundStyle(Theme.warningText)
                DisclosureGroup("Error details") {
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
                        Button("Draft continuation", action: continueTurn)
                            .buttonStyle(PrimaryButtonStyle())
                            .help("Prepare an editable continuation without sending it")
                        if canRestore {
                            Button("Restore last prompt", action: restore)
                                .buttonStyle(OutlineButtonStyle())
                                .help("Restore text only. If you send it again, tools may run again.")
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(12)
            .frame(maxWidth: Theme.proseWidth, alignment: .leading)
            .background(Theme.warning.opacity(0.07), in: .rect(cornerRadius: Theme.radiusMd))
        } else {
            Label(isCancelled ? "Stopped" : "Response interrupted", systemImage: isCancelled ? "stop.circle" : "exclamationmark.circle")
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

/// A resolved pending card's folded one-line record: the WebUI's
/// .resolved block (✓/✗ + bold Allowed/Denied + actor) and its
/// question notice (muted italic), both padded like the WebUI's
/// notice rows.
private struct ResolvedReceiptView: View {
    let receipt: ResolvedReceipt

    var body: some View {
        Group {
            switch receipt.kind {
            case let .approval(allowed, actor):
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: allowed ? "checkmark" : "xmark")
                        .font(.system(size: Theme.textSm, weight: .bold))
                        .foregroundStyle(allowed ? Theme.successText : Theme.errorText)
                    Text(allowed ? "Allowed " : "Denied ").fontWeight(.bold)
                        + Text("approval · \(actor)")
                }
                .foregroundStyle(Theme.muted)
                .accessibilityElement(children: .combine)
            case let .question(skipped, summary):
                Text(skipped ? "Question skipped" : (summary ?? "Question answered"))
                    .italic()
                    .foregroundStyle(Theme.muted)
            }
        }
        .font(.system(size: Theme.textMd))
        .padding(.leading, 16)
    }
}

// MARK: - Statusbar (.statusbar)

private struct StatusBarView: View {
    let store: SessionStore
    var version: String
    var gutter: CGFloat

    var body: some View {
        HStack(spacing: 14) {
            if let usageText {
                Text(usageText)
                    .font(Theme.monoXs)
            }
            if store.turnCount > 0 {
                Text("turn \(store.turnCount)")
            }
            Spacer()
            // No "x / y context" figure here: it duplicated the composer
            // gauge, whose hover card already carries the exact numbers
            // (matching the WebUI's statusbar).
            if !version.isEmpty {
                Text(version)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(version)
            }
        }
        .font(.system(size: Theme.textXs))
        .foregroundStyle(Theme.muted)
        .conversationColumn(gutter: gutter)
        .frame(minHeight: 28)
        .background(Theme.bg1)
        .contentShape(Rectangle())
        .windowDragSurface()
    }

    /// WebUI StatusBar: "12.3k in / 1.4k out · cache 82%".
    private var usageText: String? {
        guard let usage = store.usage else { return nil }
        var text = "\(formatTokenCount(usage.inputTokens)) in / \(formatTokenCount(usage.outputTokens)) out"
        if let context = usage.contextTokens, context > 0 {
            let pct = min(100, Int(((Double(usage.cachedInputTokens ?? 0) / Double(context)) * 100).rounded()))
            text += " · cache \(pct)%"
        }
        return text
    }
}
