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

/// Session detail beneath the window-wide toolbar: the transcript with
/// edge scroll-fades, pending cards, the composer, and a 28px statusbar.
///
/// Each pane is its own View reading only the SessionStore properties
/// it needs: @Observable tracks access per property, so a streaming
/// draft frame re-evaluates ONLY the transcript — the header and
/// statusbar no longer rebuild at token rate (and token-counter ticks
/// no longer re-layout the transcript).
struct ChatView: View {
    let store: SessionStore
    var version: String = ""
    /// Model catalog for the composer picker (SessionListStore.models).
    var models: [MetaModels.ModelInfo] = []
    @State private var viewMode: SessionViewMode = .chat
    @State private var locateRequest: LocateRequest?
    @State private var traceTurn: Int?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(SessionViewMode.allCases) { mode in
                    Button {
                        viewMode = mode
                    } label: {
                        Text(mode.rawValue)
                            .font(.system(size: Theme.textSm, weight: viewMode == mode ? .semibold : .regular))
                            .foregroundStyle(viewMode == mode ? Theme.primary : Theme.muted)
                            .padding(.horizontal, 13)
                            .frame(height: 34)
                            // Without an explicit hit shape only the glyphs are
                            // clickable — the transparent padding is dead space.
                            .contentShape(Rectangle())
                            .overlay(alignment: .bottom) {
                                if viewMode == mode {
                                    Rectangle().fill(Theme.primary).frame(height: 2)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(viewMode == mode ? .isSelected : [])
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .background(Theme.bg1)
            Hairline(axis: .horizontal)

            ZStack {
                // Keep the transcript mounted so switching tabs preserve its scroll position.
                TranscriptView(store: store, locateRequest: $locateRequest, isReading: viewMode == .chat)
                    .opacity(viewMode == .chat ? 1 : 0)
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
            ComposerView(store: store, models: models)
                .opacity(viewMode == .chat ? 1 : 0)
                .frame(height: viewMode == .chat ? nil : 0)
                .clipped()
                .allowsHitTesting(viewMode == .chat)
                .accessibilityHidden(viewMode != .chat)
            Hairline(axis: .horizontal)
            StatusBarView(store: store, version: version)
        }
        .background(Theme.bg0)
    }
}

private enum SessionViewMode: String, CaseIterable, Identifiable {
    case chat = "Chat", trace = "Trace", maze = "Maze"
    var id: String {
        rawValue
    }
}

/// A trace-side "Locate in conversation" request: the tool call's row
/// when the trace row has a callId, else the turn's user-message anchor.
private struct LocateRequest: Equatable {
    let turn: Int
    let callId: String?
}

// MARK: - Header (mac toolbar idiom)

/// Chat-side toolbar. RootView places it after the sidebar chrome when
/// expanded, or after the traffic-light region when collapsed.
struct ChatHeaderView: View {
    let store: SessionStore
    var sessionTitle: String?
    var workspaceName: String?
    var archived: Bool
    /// Right workspace-explorer panel (RootView owns the collapse
    /// flag; the badge reads the explorer's git change count).
    let explorer: WorkspaceExplorerStore
    @Binding var explorerCollapsed: Bool

    /// WebUI loom_theme: "dark" (default) or "light"; LoomApp applies
    /// it as the window's preferredColorScheme.
    @AppStorage("loom.theme") private var theme = "dark"
    @State private var copiedSessionId = false
    @State private var copiedShareLink = false
    /// True while the share-link request is in flight (the share
    /// button spins and is disabled against double-minting).
    @State private var sharing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 8) {
                titleCluster
                    .layoutPriority(1)

                Spacer(minLength: 12)
                if geometry.size.width >= 620 {
                    statusPills
                } else if !statusSummary.isEmpty {
                    compactStatus
                }

                HStack(spacing: 2) {
                    themeButton
                    shareButton
                    compactButton
                    explorerButton
                }
            }
            .padding(.leading, 4)
            .padding(.trailing, 16)
            .frame(height: Theme.toolbarHeight)
            .windowDragSurface()
        }
        .frame(height: Theme.toolbarHeight)
    }

    // MARK: Document title

    /// The title stays on one line. Its tooltip retains the workspace
    /// and full session ID; clicking it still copies the ID.
    private var titleCluster: some View {
        Button(action: copySessionId) {
            Text(displayTitle)
                .font(.system(size: Theme.textMd, weight: .semibold))
                .foregroundStyle(copiedSessionId ? Theme.successText : (hasTitle ? Theme.fg : Theme.muted))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .buttonStyle(.plain)
        .help(copiedSessionId ? "Copied" : "\(workspaceName.map { "\($0) · " } ?? "")\(store.sessionId) — click to copy the session ID")
        .accessibilityLabel("Session \(displayTitle), click to copy session ID")
    }

    // MARK: Actions and exceptional status

    private var shareButton: some View {
        GhostButton(action: shareSession) {
            // The toast confirms that the link has reached the clipboard.
            if sharing {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 15, height: 15)
            } else {
                Image(systemName: copiedShareLink ? "checkmark" : "square.and.arrow.up")
                    .foregroundStyle(copiedShareLink ? Theme.successText : Theme.muted)
            }
        }
        .disabled(sharing)
        .help(sharing
            ? "Creating share link…"
            : copiedShareLink
            ? "Share link copied — anyone with the link can view this session read-only"
            : "Share session: copy a public read-only link (Shift+click to unshare)")
        .accessibilityLabel("Share session")
        .overlay(alignment: .bottomTrailing) {
            if copiedShareLink {
                ShareCopiedToast()
                    .offset(y: 34)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: copiedShareLink)
    }

    private var themeButton: some View {
        GhostButton {
            theme = theme == "dark" ? "light" : "dark"
        } label: {
            Image(systemName: "circle.lefthalf.filled")
        }
        .help(theme == "dark" ? "Switch to light mode" : "Switch to dark mode")
        .accessibilityLabel("Toggle color theme")
    }

    private var compactButton: some View {
        GhostButton {
            Task { await store.requestCompaction() }
        } label: {
            Image(systemName: "rectangle.compress.vertical")
        }
        .help("Compact context on next turn")
        .accessibilityLabel("Compact context")
        .disabled(store.isBusy)
    }

    /// Trailing-edge panel toggle (Xcode inspector idiom); the small
    /// count surfaces pending working-tree changes while it is shut.
    private var explorerButton: some View {
        GhostButton {
            explorerCollapsed.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "sidebar.right")
                if explorer.changeCount > 0 {
                    Text("\(explorer.changeCount)")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(Theme.warningText)
                }
            }
        }
        .help(explorerCollapsed ? "Show workspace panel (⌥⌘0)" : "Hide workspace panel (⌥⌘0)")
        .accessibilityLabel("Toggle workspace panel")
    }

    private var statusPills: some View {
        HStack(spacing: 6) {
            if store.readOnly {
                StatusPill(color: Theme.warningText, text: "sub-agent · read-only")
                    .help(store.readOnlyTitle)
            } else if archived {
                StatusPill(color: Theme.warningText, text: "archived · read-only")
            }
            statePill
            connectionPill
        }
    }

    private var compactStatus: some View {
        let style = compactStatusStyle
        return Group {
            if style.pulses {
                PulsingDot(color: style.color, size: 7)
            } else {
                Circle()
                    .fill(style.color)
                    .frame(width: 7, height: 7)
            }
        }
        .frame(width: 28, height: 28)
        .help(statusSummary)
        .accessibilityLabel(statusSummary)
    }

    /// Highest-severity active condition drives the compact dot's color
    /// and pulse so running/error/warning states remain distinguishable.
    private var compactStatusStyle: (color: Color, pulses: Bool) {
        if store.state == .fatal || store.connection == .drained {
            return (Theme.errorText, false)
        }
        switch store.connection {
        case .connecting, .offline:
            return (Theme.warningText, true)
        case .live, .drained:
            break
        }
        switch store.state {
        case .awaitingApproval, .cancelling:
            return (Theme.warningText, true)
        case .running:
            return (Theme.successText, true)
        default:
            break
        }
        if store.readOnly || archived {
            return (Theme.warningText, false)
        }
        return (Theme.muted, false)
    }

    private var statusSummary: String {
        var details: [String] = []
        if store.readOnly {
            details.append("Sub-agent · read-only")
        } else if archived {
            details.append("Archived · read-only")
        }
        switch store.state {
        case .running: details.append("Running")
        case .awaitingApproval: details.append("Awaiting approval")
        case .cancelling: details.append("Cancelling")
        case .booting: details.append("Booting")
        case .closed: details.append("Closed")
        case .fatal: details.append("Fatal")
        default: break
        }
        switch store.connection {
        case .live: break
        case .connecting: details.append("Connecting")
        case let .offline(attempt): details.append("Reconnecting (\(attempt))")
        case .drained: details.append("Server shut down")
        }
        return details.joined(separator: " · ")
    }

    private var hasTitle: Bool {
        sessionTitle?.isEmpty == false
    }

    /// The derived title once the conversation has started; a quiet
    /// placeholder before that (the full ID remains in the tooltip).
    private var displayTitle: String {
        hasTitle ? sessionTitle! : "New Session"
    }

    private func copySessionId() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(store.sessionId, forType: .string)
        copiedSessionId = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copiedSessionId = false
        }
    }

    private func shareSession() {
        if NSEvent.modifierFlags.contains(.shift) {
            confirmUnshare()
            return
        }
        guard !sharing else { return }
        sharing = true
        Task {
            let link = await store.shareLink()
            sharing = false
            // Failure: shareLink() already sets store.lastError,
            // shown beside the composer rather than over the transcript.
            guard let link else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(link, forType: .string)
            copiedShareLink = true
            try? await Task.sleep(for: .seconds(2.5))
            copiedShareLink = false
        }
    }

    /// The WebUI's unshare confirm dialog (shareSession shift-click).
    private func confirmUnshare() {
        ConfirmCenter.shared.ask(ConfirmRequest(
            title: "Unshare",
            message: "The shared link stops working immediately (sharing again creates a new link).",
            confirmTitle: "Unshare",
            action: {
                Task { await store.revokeShare() }
            },
        ))
    }

    /// Turn state, exceptional cases only (idle is the default and
    /// stays quiet). Pulses while the turn is in flight.
    @ViewBuilder private var statePill: some View {
        switch store.state {
        case .running:
            StatusPill(color: Theme.successText, text: "running", pulses: true)
        case .awaitingApproval:
            StatusPill(color: Theme.warningText, text: "awaiting approval", pulses: true)
        case .cancelling:
            StatusPill(color: Theme.warningText, text: "cancelling", pulses: true)
        case .booting:
            StatusPill(color: Theme.muted, text: "booting")
        case .closed:
            StatusPill(color: Theme.muted, text: "closed")
        case .fatal:
            StatusPill(color: Theme.errorText, text: "fatal")
        default:
            EmptyView()
        }
    }

    /// Connection state, exceptional cases only (live is the default
    /// and stays quiet — the WebUI's always-on "live" badge was
    /// noise).
    @ViewBuilder private var connectionPill: some View {
        switch store.connection {
        case .live:
            EmptyView()
        case .connecting:
            StatusPill(color: Theme.warningText, text: "connecting…", pulses: true)
        case let .offline(attempt):
            StatusPill(color: Theme.warningText, text: "reconnecting (\(attempt))", pulses: true)
        case .drained:
            StatusPill(color: Theme.errorText, text: "server shut down")
        }
    }
}

/// Transient confirmation floating under the share button after the
/// link lands on the clipboard: explicit text feedback so the 2.5s
/// check-icon dwell never reads as "the button disappeared".
private struct ShareCopiedToast: View {
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "checkmark")
                .font(.system(size: 9, weight: .bold))
            Text("Link copied")
        }
        .font(.system(size: Theme.textXs, weight: .medium))
        .foregroundStyle(Theme.successText)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Theme.bg1, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.bg2, lineWidth: 1))
        .shadow(color: .black.opacity(0.3), radius: 6, y: 2)
        .fixedSize()
    }
}

/// The header's status capsule: a small dot + 11pt label on a 12%
/// tint of the same hue. Replaces the WebUI's bare dot-and-text
/// badges — the tint gives a state a stable, scannable shape, and
/// because pills only appear for exceptional states, one showing up
/// actually means something.
private struct StatusPill: View {
    let color: Color
    let text: String
    var pulses = false

    var body: some View {
        HStack(spacing: 5) {
            if pulses {
                PulsingDot(color: color, size: 6)
            } else {
                Circle().fill(color).frame(width: 6, height: 6)
            }
            Text(text)
        }
        .font(.system(size: Theme.textXs, weight: .medium))
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.12), in: Capsule())
        .fixedSize()
    }
}

// MARK: - Transcript (with the WebUI's edge scroll-fades)

private struct TranscriptView: View {
    let store: SessionStore
    @Binding var locateRequest: LocateRequest?
    var isReading = true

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
                                reverter: store.readOnly
                                    ? nil
                                    : { runId in await store.revertRun(runId: runId) },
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
                    ForEach(store.pendingApprovals, id: \.approvalId) { approval in
                        ApprovalCard(
                            approval: approval,
                            shortcutsEnabled: isReading && store.pendingApprovals.count == 1,
                        ) { decision, always, trust in
                            Task {
                                await store.resolveApproval(
                                    approval, decision: decision, always: always, trust: trust,
                                )
                            }
                        }
                    }
                    ForEach(store.pendingQuestions, id: \.id) { question in
                        QuestionCard(question: question) { selected, custom, skipped in
                            Task {
                                await store.answerQuestion(
                                    question, selected: selected, customText: custom, skipped: skipped,
                                )
                            }
                        }
                    }

                    if !store.isBusy, let feedback = store.turnFeedback {
                        TurnStatusView(
                            feedback: feedback,
                            canContinue: store.canContinueTurn,
                            canRetry: store.canRetryLastTurn,
                            continueTurn: { store.prepareContinuation() },
                            retry: { store.retryLastTurn() },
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
                .frame(maxWidth: Theme.contentWidth)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Theme.conversationGutter)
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
                        .accessibilityLabel("Loading conversation")
                }
            }
            .overlay(alignment: .top) { scrollFade(fromTop: true) }
            .overlay(alignment: .bottom) { scrollFade(fromTop: false) }
            .overlay(alignment: .bottomTrailing) {
                if awayFromBottom {
                    Button {
                        if reduceMotion {
                            proxy.scrollTo(Self.bottomId, anchor: .bottom)
                        } else {
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo(Self.bottomId, anchor: .bottom)
                            }
                        }
                    } label: {
                        jumpButtonLabel
                    }
                    .buttonStyle(.plain)
                    .help(pendingCount > 0 ? "Jump to the pending request" : "Jump to the latest message")
                    .accessibilityLabel(pendingCount > 0 ? "Jump to pending request" : "Jump to bottom")
                    .padding(.trailing, 20)
                    .padding(.bottom, 12)
                    .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: awayFromBottom)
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

    /// Unresolved approvals/questions waiting at the transcript tail.
    private var pendingCount: Int {
        store.pendingApprovals.count + store.pendingQuestions.count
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
    let canContinue: Bool
    let canRetry: Bool
    let continueTurn: () -> Void
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isCancelled ? "stop.circle" : "exclamationmark.circle")
                .foregroundStyle(isCancelled ? Theme.muted : Theme.warningText)
            Text(isCancelled ? "Stopped" : "Response interrupted")
                .foregroundStyle(Theme.muted)
            if !isCancelled, canContinue {
                Button(action: continueTurn) {
                    Label("Continue…", systemImage: "arrow.right")
                        .fontWeight(.semibold)
                        .foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(Theme.primary, in: RoundedRectangle(cornerRadius: Theme.radiusSm))
                        .contentShape(RoundedRectangle(cornerRadius: Theme.radiusSm))
                }
                .buttonStyle(.plain)
                .help("Prepare a continuation in the composer for review")
                .accessibilityLabel("Continue interrupted response")
            }
            if !isCancelled, canRetry {
                Button(action: retry) {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .fontWeight(.medium)
                        .foregroundStyle(Theme.primary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(Theme.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.radiusSm))
                        .overlay(RoundedRectangle(cornerRadius: Theme.radiusSm)
                            .strokeBorder(Theme.primary.opacity(0.35), lineWidth: 1))
                        .contentShape(RoundedRectangle(cornerRadius: Theme.radiusSm))
                }
                .buttonStyle(.plain)
                .help("Run the last prompt again; tools may run again")
                .accessibilityLabel("Retry interrupted response")
            }
        }
        .font(.system(size: Theme.textSm))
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

    var body: some View {
        HStack(spacing: 14) {
            Text(usageText)
                .font(Theme.monoXs)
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
        .padding(.horizontal, 16)
        .frame(minHeight: 28)
        .background(Theme.bg1)
        .windowDragSurface()
    }

    /// WebUI StatusBar: "12.3k in / 1.4k out · cache 82%".
    private var usageText: String {
        guard let usage = store.usage else { return "" }
        var text = "\(formatTokenCount(usage.inputTokens)) in / \(formatTokenCount(usage.outputTokens)) out"
        if let context = usage.contextTokens, context > 0 {
            let pct = min(100, Int(((Double(usage.cachedInputTokens ?? 0) / Double(context)) * 100).rounded()))
            text += " · cache \(pct)%"
        }
        return text
    }
}
