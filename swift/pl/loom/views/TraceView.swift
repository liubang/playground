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

// MARK: - Trace: the session's execution trace as a dense event list

//
// Port of the WebUI's trace tab (webui/src/components/trace/TraceView.tsx
// + styles/trace.css): one line per prompt / assistant message / tool
// call, grouped into turns by a gutter rail. Sits between the chat tab
// (full fidelity) and the maze tab (macro shape) — the debugging view.
// Badges color by actor (Input=info / Model=purple / Tools=highlight),
// orthogonal to the maze's verdict coloring.

enum TraceRowKind {
    case user, assistant, reasoning, tool, notice, error

    var title: String {
        switch self {
        case .user: "用户"
        case .assistant: "回复"
        case .reasoning: LoomCopy.reasoning
        case .tool: "工具"
        case .notice: "系统"
        case .error: "错误"
        }
    }

    var badgeForeground: Color {
        switch self {
        case .user: Theme.infoText
        case .assistant: Theme.purpleText
        case .reasoning, .notice: Theme.muted
        case .tool: Theme.highlightText
        case .error: Theme.errorText
        }
    }

    /// .trace-dot color (t-think renders the purple dot at 50%).
    var dotColor: Color {
        switch self {
        case .user: Theme.info
        case .assistant, .reasoning: Theme.purple
        case .tool: Theme.highlight
        case .notice: Theme.muted
        case .error: Theme.error
        }
    }
}

/// TraceView.tsx TraceRow: one render unit of the event list.
struct TraceRow: Identifiable {
    let id: String
    let kind: TraceRowKind
    let turn: Int
    var text = ""
    /// Seconds since the first prompt (user/assistant); -1 when unknown.
    var ts: Double = -1
    /// Streaming assistant text or an open
    /// reasoning segment — the semantic "this row is alive" flag.
    var live = false
    var reasoningMs: Int64?
    var tool: ToolRenderModel?
    /// .trace-row.is-warn (notice rows).
    var warn = false
    var messageId: String?
    var messageSequence: Int64?
    var runId: String?

    var conversationLocation: TraceConversationLocation? {
        let callId = tool?.callId
        guard messageId != nil || callId != nil else { return nil }
        return TraceConversationLocation(turn: turn, messageId: messageId, runId: runId, callId: callId)
    }
}

struct TraceTurnGroup: Identifiable {
    let turn: Int
    /// Seconds since the first prompt; -1 when unknown.
    var inputTs: Double
    var rows: [TraceRow]
    var id: Int {
        turn
    }
}

struct TraceConversationLocation: Equatable {
    let turn: Int
    let messageId: String?
    let runId: String?
    let callId: String?
}

struct TraceTarget: Equatable {
    let turn: Int
    var messageSequence: Int64?
    var callIds: [String] = []

    func row(in groups: [TraceTurnGroup]) -> TraceRow? {
        let rows = groups.lazy.flatMap(\.rows)
        let sameMessage = messageSequence.flatMap { sequence in
            sequence > 0 ? rows.filter { $0.messageSequence == sequence } : nil
        } ?? []
        for callId in callIds where !callId.isEmpty {
            if let row = sameMessage.first(where: { $0.tool?.callId == callId }) {
                return row
            }
            let matching = rows.filter { $0.tool?.callId == callId }
            // Call IDs are sometimes reused; use the known turn before accepting a global match.
            if let row = matching.first(where: { $0.turn == turn }) ?? (matching.count == 1 ? matching.first : nil) {
                return row
            }
        }
        return sameMessage.first(where: { $0.kind == .assistant }) ?? sameMessage.first
    }
}

@MainActor
struct SessionTraceView: View {
    let store: SessionStore
    let mazeStore: MazeStore
    let isActive: Bool
    let locateInChat: (TraceConversationLocation) -> Void
    @Binding var target: TraceTarget?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var query = ""
    @State private var debouncedQuery = ""
    @State private var expanded: Set<String> = []
    @State private var following = true
    @State private var bottomMeasured = false
    @State private var locatedRow: String?
    @State private var seekTask: Task<Void, Never>?
    /// Arbitration for the bottom sentinel leaving the viewport (see its
    /// onDisappear): cancelled when the sentinel reappears in time.
    @State private var detachArbiter: Task<Void, Never>?
    @State private var exporting = false
    @FocusState private var searchFocused: Bool

    private static let bottomId = "trace-bottom"

    var body: some View {
        Group {
            if isActive {
                activeBody
            } else {
                // Skip all trace grouping, search scanning, and view diffing while
                // hidden in Chat/Maze so streaming turns don't burn CPU in the background.
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(isActive ? 1 : 0)
        .allowsHitTesting(isActive)
        .disabled(!isActive)
        .accessibilityHidden(!isActive)
        .onChange(of: isActive) { _, active in
            if !active {
                searchFocused = false
                cancelAutoScroll()
                bottomMeasured = false
            }
        }
        .onDisappear { cancelAutoScroll() }
    }

    private var activeBody: some View {
        let rawGroups = groups
        let visible = visibleGroups(from: rawGroups)
        let totalRows = rawGroups.reduce(0) { $0 + $1.rows.count }
        let m = computeMetrics(from: rawGroups)
        let hits = searching ? visible.reduce(0) { $0 + $1.rows.count } : -1
        return VStack(spacing: 0) {
            toolbar(metrics: m, hitCount: hits)
            Hairline(axis: .horizontal)
            if let maze = mazeStore.data, let lane = maze.lanes.first, lane.stats.steps > 0 {
                // Turn anchors come from the unfiltered groups (TraceView.tsx
                // inputs): searching must not shift the strip's seek targets.
                let stripInputs: [(turn: Int, ts: Double)] = rawGroups.compactMap { group in
                    group.inputTs >= 0 ? (turn: group.turn, ts: group.inputTs) : nil
                }
                RhythmStrip(data: maze, inputs: stripInputs) { turn in
                    target = TraceTarget(turn: turn)
                }
                Hairline(axis: .horizontal)
            }
            if totalRows == 0 {
                ContentUnavailableView(LoomCopy.noExecution, systemImage: "waveform.path",
                                       description: Text("发送消息后，执行事件会显示在时间线中。"))
            } else {
                eventList(visible, rawGroups: rawGroups, totalRows: totalRows)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg0)
        .onReceive(NotificationCenter.default.publisher(for: .loomActivePaneFind)) { _ in
            guard isActive, ConfirmCenter.shared.current == nil else { return }
            searchFocused = true
        }
        .task(id: query) {
            // Search debounce (TraceView.tsx 150ms): a tool row's haystack
            // holds full output text, so per-keystroke scans stall frames.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            debouncedQuery = query
        }
    }

    private func cancelAutoScroll() {
        seekTask?.cancel()
        seekTask = nil
        detachArbiter?.cancel()
        detachArbiter = nil
    }

    // MARK: Row model (TraceView.tsx buildGroups)

    private var groups: [TraceTurnGroup] {
        var groups: [TraceTurnGroup] = []
        var turn = 0
        var firstUserDate: Date?

        func push(_ row: TraceRow) {
            if groups.isEmpty {
                groups.append(TraceTurnGroup(turn: 0, inputTs: -1, rows: []))
            }
            groups[groups.count - 1].rows.append(row)
        }

        for row in store.transcript.rows {
            guard case let .message(model) = row else { continue }
            let message = model.message
            let runId = message.metadata?["run_id"]
            switch message.role {
            case .user where message.opensTurn:
                turn += 1
                if firstUserDate == nil {
                    firstUserDate = message.createdAt
                }
                groups.append(TraceTurnGroup(
                    turn: turn,
                    inputTs: message.createdAt?.timeIntervalSince1970 ?? -1,
                    rows: [TraceRow(
                        id: message.id, kind: .user, turn: turn,
                        text: message.copyText,
                        ts: message.createdAt?.timeIntervalSince1970 ?? -1,
                        messageId: message.id, messageSequence: message.sequence, runId: runId,
                    )],
                ))
            case .user:
                push(TraceRow(id: message.id, kind: .notice, turn: turn, text: message.copyText,
                              messageId: message.id, messageSequence: message.sequence, runId: runId))
            case .assistant:
                func pushMessageRow(_ row: TraceRow) {
                    var row = row
                    row.messageId = message.id
                    row.messageSequence = message.sequence
                    row.runId = runId
                    push(row)
                }
                for (index, item) in model.items.enumerated() {
                    let id = "\(message.id)-\(index)"
                    switch item {
                    case let .markdown(text):
                        pushMessageRow(TraceRow(
                            id: id, kind: .assistant, turn: turn, text: text,
                            ts: message.createdAt?.timeIntervalSince1970 ?? -1,
                        ))
                    case let .answerMarkdown(blocks):
                        let text = blocks.compactMap { block -> String? in
                            switch block {
                            case let .prose(s): s
                            case let .heading(_, s): s
                            case let .code(lang, code): "```\(lang ?? "")\n\(code)\n```"
                            case let .quote(s): s
                            case let .list(items): items.map(\.text).joined(separator: "\n")
                            case let .table(headers, rows):
                                ([headers.joined(separator: " | ")] + rows.map { $0.joined(separator: " | ") }).joined(separator: "\n")
                            case let .answerImage(_, caption): caption.isEmpty ? "[图片]" : "[图片: \(caption)]"
                            case .rule: nil
                            }
                        }.joined(separator: "\n\n")
                        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            pushMessageRow(TraceRow(
                                id: id, kind: .assistant, turn: turn, text: text,
                                ts: message.createdAt?.timeIntervalSince1970 ?? -1,
                            ))
                        }
                    case let .reasoning(reasoning):
                        let text = reasoning.redacted == true ? LoomCopy.reasoningRedacted : (reasoning.text ?? "")
                        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            pushMessageRow(TraceRow(
                                id: id, kind: .reasoning, turn: turn,
                                text: text, reasoningMs: reasoning.durationMs,
                            ))
                        }
                    case let .tool(tool):
                        pushMessageRow(TraceRow(id: id, kind: .tool, turn: turn, tool: tool))
                    case let .toolGroup(group):
                        for (offset, tool) in group.tools.enumerated() {
                            pushMessageRow(TraceRow(id: "\(id)-\(offset)", kind: .tool, turn: turn, tool: tool))
                        }
                    default:
                        break // image / artifact: no trace row
                    }
                }
                if message.status == .interrupted {
                    push(TraceRow(id: "\(message.id)-interrupted", kind: .error,
                                  turn: turn, text: LoomCopy.responseInterrupted))
                }
            case .system:
                push(TraceRow(id: message.id, kind: .notice, turn: turn, text: message.copyText))
            case .unknown:
                break
            }
        }
        // Pending gates are live notices (TraceView.tsx approval/question blocks).
        if !store.pendingApprovals.isEmpty {
            push(TraceRow(id: "pending-approval", kind: .notice, turn: turn,
                          text: LoomCopy.awaitingApproval, warn: true))
        }
        if !store.pendingQuestions.isEmpty {
            push(TraceRow(id: "pending-question", kind: .notice, turn: turn,
                          text: LoomCopy.awaitingAnswer, warn: true))
        }
        if let draft = store.draft {
            let activeTurn = draft.turnIndex ?? max(1, turn)
            for segment in draft.segments {
                switch segment {
                case let .text(text) where !text.text.isEmpty:
                    push(TraceRow(id: segment.id, kind: .assistant, turn: activeTurn,
                                  text: text.text, live: text.live))
                case let .reasoning(reasoning) where !reasoning.text.isEmpty:
                    push(TraceRow(id: segment.id, kind: .reasoning, turn: activeTurn,
                                  text: reasoning.text, live: reasoning.live))
                case let .tool(tool):
                    push(TraceRow(id: segment.id, kind: .tool, turn: activeTurn,
                                  tool: ToolRenderModel(live: tool), runId: store.activeRunId))
                default:
                    break
                }
            }
        }
        if let error = store.lastError {
            push(TraceRow(id: "last-error", kind: .error, turn: max(turn, 1), text: error))
        }

        // Rebase timestamps to seconds since the first prompt (maze's origin).
        let origin = firstUserDate?.timeIntervalSince1970 ?? -1
        for index in groups.indices {
            if groups[index].inputTs >= 0, origin >= 0 {
                groups[index].inputTs -= origin
            } else {
                groups[index].inputTs = -1
            }
            for rowIndex in groups[index].rows.indices {
                let ts = groups[index].rows[rowIndex].ts
                if ts >= 0, origin >= 0 {
                    groups[index].rows[rowIndex].ts = ts - origin
                }
            }
        }
        return groups
    }

    // MARK: Filtering (TraceView.tsx rowHaystack / visible)

    private var trimmedQuery: String {
        debouncedQuery.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private var searching: Bool {
        !trimmedQuery.isEmpty
    }

    private func haystack(_ row: TraceRow) -> String {
        if let tool = row.tool {
            return [tool.name, tool.target ?? "", tool.output ?? "", tool.fullOutput ?? ""]
                .joined(separator: "\n")
                .lowercased()
        }
        return row.text.lowercased()
    }

    private func visibleGroups(from rawGroups: [TraceTurnGroup]) -> [TraceTurnGroup] {
        guard searching else { return rawGroups }
        let q = trimmedQuery
        return rawGroups.compactMap { group in
            let rows = group.rows.filter { haystack($0).contains(q) }
            return rows.isEmpty ? nil : TraceTurnGroup(turn: group.turn, inputTs: group.inputTs, rows: rows)
        }
    }

    // MARK: Metrics (.trace-metrics)

    private func computeMetrics(from rawGroups: [TraceTurnGroup]) -> (turns: Int, calls: Int, duration: Double) {
        var turns = 0
        var calls = 0
        var minTs = -1.0
        var maxTs = -1.0
        for group in rawGroups {
            for row in group.rows {
                if row.kind == .user {
                    turns += 1
                }
                if row.kind == .tool {
                    calls += 1
                }
                if row.kind == .user || row.kind == .assistant, row.ts >= 0 {
                    if minTs < 0 || row.ts < minTs {
                        minTs = row.ts
                    }
                    maxTs = max(maxTs, row.ts)
                }
            }
        }
        return (turns, calls, minTs >= 0 ? maxTs - minTs : -1)
    }

    private func toolbar(metrics m: (turns: Int, calls: Int, duration: Double), hitCount: Int) -> some View {
        ExecutionToolbar {
            HStack(spacing: 14) {
                HStack(spacing: 4) {
                    Image(systemName: "clock")
                    Text(formatElapsedTime(m.duration))
                }
                .help("从首条消息到最近一次活动的用时")
                HStack(spacing: 4) {
                    Image(systemName: "bubble.left.and.bubble.right")
                    Text("\(m.turns) 轮")
                }
                HStack(spacing: 4) {
                    Image(systemName: "wrench")
                    Text(LoomCopy.toolCallCount(m.calls))
                }
            }
            .font(.system(size: Theme.textXs))
            .monospacedDigit()
            .foregroundStyle(Theme.muted)
            Spacer(minLength: 8)
            MiniSearchField(placeholder: "搜索时间线…", text: $query,
                            externalFocus: $searchFocused)
                .onExitCommand {
                    if !query.isEmpty {
                        query = ""
                    }
                    searchFocused = false
                }
                .layoutPriority(1)
            if hitCount >= 0 {
                Text(LoomCopy.matchCount(hitCount))
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.primaryText)
                    .layoutPriority(1)
            }
            if exporting {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: ControlDensity.compact.minWidth, height: ControlDensity.compact.minHeight)
                    .accessibilityLabel("正在导出会话日志")
            } else {
                CompactActionButton(
                    title: "导出会话日志",
                    systemImage: "arrow.down.to.line",
                    help: "导出原始事件日志（NDJSON）",
                ) { exportLog() }
                    .layoutPriority(1)
            }
        }
    }

    /// TracePage downloadLog: GET /v1/sessions/{id}/export → save NDJSON.
    private func exportLog() {
        guard !exporting else { return }
        exporting = true
        Task {
            defer { exporting = false }
            do {
                let data = try await store.exportSessionLog()
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "loom-session-\(store.sessionId).jsonl"
                let response = await panel.begin()
                guard response == .OK, let url = panel.url else { return }
                do {
                    try data.write(to: url)
                    ToastCenter.shared.post("会话日志已保存为 \(url.lastPathComponent)", info: true)
                } catch {
                    ToastCenter.shared.post("无法保存会话日志：\(error.localizedDescription)")
                }
            } catch {
                ToastCenter.shared.post("无法导出会话日志：\(error.localizedDescription)")
            }
        }
    }

    // MARK: Event list (.trace-list)

    private func eventList(_ groups: [TraceTurnGroup], rawGroups: [TraceTurnGroup], totalRows: Int) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(groups) { group in
                        turnGroup(group)
                    }
                    // Bottom sentinel: drives follow mode + the jump
                    // button. Its 17pt height doubles as the list's bottom
                    // spacing — anchor-.bottom scrolls land it INSIDE the
                    // viewport (a 1pt sentinel sat exactly on the edge with
                    // the padding below it, so the next stream flush pushed
                    // it out and follow disengaged mid-run).
                    Color.clear
                        .frame(height: 17)
                        .id(Self.bottomId)
                        .onAppear {
                            guard isActive, seekTask == nil else { return }
                            detachArbiter?.cancel()
                            detachArbiter = nil
                            bottomMeasured = true
                            following = true
                        }
                        .onDisappear {
                            // Content growth pushes the sentinel out one
                            // beat before snapToBottom pulls it back — that
                            // is not the user scrolling away. Disengage
                            // follow only if the sentinel stays gone.
                            guard isActive else { return }
                            detachArbiter?.cancel()
                            detachArbiter = Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(100))
                                guard !Task.isCancelled else { return }
                                bottomMeasured = true
                                following = false
                            }
                        }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear {
                // On a long idle trace starting at row 1, LazyVStack never realizes
                // bottomId, so onAppear/onDisappear never fires; infer not-at-bottom
                // after the first layout tick unless bottomId already appeared.
                if !store.isBusy {
                    Task { @MainActor in
                        await Task.yield()
                        if !bottomMeasured, !store.isBusy {
                            following = false
                            bottomMeasured = true
                        }
                    }
                }
            }
            .overlay(alignment: .top) {
                if groups.isEmpty, searching {
                    Text("没有匹配的事件")
                        .font(.system(size: Theme.textSm))
                        .foregroundStyle(Theme.hint)
                        .padding(20)
                }
            }
            .overlay(alignment: .bottom) {
                if !following, !searching {
                    Button {
                        cancelAutoScroll()
                        locatedRow = nil
                        following = true
                        if reduceMotion {
                            proxy.scrollTo(Self.bottomId, anchor: .bottom)
                        } else {
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo(Self.bottomId, anchor: .bottom)
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.down")
                            Text("跳到最新事件")
                        }
                        .font(.system(size: Theme.textXs, weight: .medium))
                        .foregroundStyle(Theme.primaryText)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .outlinedSurface(in: Capsule())
                        .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 12)
                    .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: following)
            .onChange(of: isActive, initial: true) { _, active in
                guard active else { return }
                if target != nil {
                    seek(in: groups, unfiltered: rawGroups, proxy: proxy)
                } else if store.isBusy, following {
                    snapToBottom(proxy)
                }
            }
            .onChange(of: target) { _, _ in
                seek(in: groups, unfiltered: rawGroups, proxy: proxy)
            }
            // Continuous follow: every applied stream flush bumps
            // store.streamRevision (~25fps while streaming) — the
            // viewport tracks the growing tail row continuously instead
            // of jumping per 256-char bucket; structural additions
            // (new rows) snap the tail too. Scrolling up or searching
            // holds the viewport still.
            .onChange(of: store.streamRevision) { _, _ in
                snapToBottom(proxy)
            }
            .onChange(of: totalRows) { _, _ in
                if target != nil {
                    seek(in: groups, unfiltered: rawGroups, proxy: proxy)
                } else {
                    snapToBottom(proxy)
                }
            }
        }
    }

    private func seek(in visible: [TraceTurnGroup], unfiltered: [TraceTurnGroup], proxy: ScrollViewProxy) {
        guard isActive, let target else { return }
        self.target = nil
        let row = target.row(in: unfiltered)
        // Use the actual containing group: a partial live turn may not have its opener yet.
        let turn = row.flatMap { row in unfiltered.first { $0.rows.contains { $0.id == row.id } }?.turn }
            ?? max(target.turn, 0)
        guard unfiltered.contains(where: { $0.turn == turn }) else {
            ToastCenter.shared.post("时间线还没有这一步的事件。", info: true)
            return
        }
        let visibleGroup = visible.first { $0.turn == turn }
        if visibleGroup == nil || row.map({ row in visibleGroup?.rows.contains { $0.id == row.id } != true }) == true {
            query = ""
            debouncedQuery = ""
        }
        cancelAutoScroll()
        following = false
        locatedRow = row?.id
        if let row {
            expanded.insert(row.id)
        }
        seekTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            proxy.scrollTo(turn, anchor: .top)
            if let row {
                // A nested row only becomes addressable after its lazy turn has been laid out.
                for delay in [16, 80] {
                    try? await Task.sleep(for: .milliseconds(delay))
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(row.id, anchor: .top)
                }
            }
            seekTask = nil
        }
    }

    private func snapToBottom(_ proxy: ScrollViewProxy) {
        // No isBusy gate: the follow contract is "while pinned to the
        // tail, keep the tail in view". The turn-end snapshot swap flips
        // isBusy false in the same beat it grows the list — gating on it
        // stranded the viewport mid-growth and wedged follow for good.
        guard isActive, following, !searching, target == nil, seekTask == nil else { return }
        proxy.scrollTo(Self.bottomId, anchor: .bottom)
    }

    /// .trace-turn: the gutter rail connects the first dot to the last.
    private func turnGroup(_ group: TraceTurnGroup) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(group.rows) { row in
                TraceRowView(
                    row: row,
                    expanded: expanded.contains(row.id),
                    highlighted: locatedRow == row.id, isActive: isActive,
                    onToggle: { toggle(row.id) }, onLocateInChat: locateInChat,
                )
                .id(row.id)
            }
        }
        .padding(.top, 4)
        .padding(.bottom, 8)
        // The rail sits BEHIND the dots (trace-turn::before): each dot
        // occludes the line where it sits, so it reads as a connector
        // between rows, not a line drawn over them.
        .background(alignment: .leading) {
            Rectangle()
                .fill(Theme.bg2)
                .frame(width: 2)
                .clipShape(RoundedRectangle(cornerRadius: 1))
                .padding(.vertical, 15)
                .padding(.leading, 15)
                .allowsHitTesting(false)
        }
        .id(group.id)
    }

    private func toggle(_ id: String) {
        if expanded.contains(id) {
            expanded.remove(id)
        } else {
            expanded.insert(id)
        }
    }
}

// MARK: - Rhythm strip (.trace-strip)

/// Three mini swimlanes (Input/Model/Tools) on the session timeline,
/// painted from the maze payload; click jumps to the matching turn.
private struct RhythmStrip: View {
    let data: MazeData
    /// Turn input times with their real turn numbers, seconds since the first prompt.
    let inputs: [(turn: Int, ts: Double)]
    let onSeek: (Int) -> Void

    private static let laneHeight: CGFloat = 15
    private static let barHeight: CGFloat = 9

    var body: some View {
        HStack(spacing: 8) {
            // Keep each label centered on its matching bar, with room for Chinese glyphs.
            VStack(alignment: .leading, spacing: 0) {
                Text("输入").frame(height: Self.laneHeight)
                Text("模型").frame(height: Self.laneHeight)
                Text("工具").frame(height: Self.laneHeight)
            }
            .font(.system(size: 10))
            .foregroundStyle(Theme.muted)
            GeometryReader { geo in
                Canvas { ctx, size in
                    let total = max(data.tmax, 1)
                    func x(_ s: Double) -> CGFloat {
                        CGFloat(s / total) * size.width
                    }
                    func bar(_ s: Double, _ e: Double, lane: CGFloat) -> CGRect {
                        let rawX0 = x(s)
                        let clampedX0 = min(max(rawX0, 0), max(0, size.width - 4))
                        let width = min(max(x(e) - clampedX0, 4), max(0, size.width - clampedX0))
                        let y = lane * Self.laneHeight + (Self.laneHeight - Self.barHeight) / 2
                        return CGRect(x: clampedX0, y: y, width: width, height: Self.barHeight)
                    }
                    for input in inputs {
                        let rect = bar(input.ts, input.ts + total * 0.004, lane: 0)
                        ctx.fill(Path(rect), with: .color(Theme.info))
                    }
                    for node in data.lanes[0].main + data.lanes[0].detours {
                        let rect = bar(node.s, node.e, lane: 1)
                        ctx.fill(Path(rect), with: .color(Theme.purple))
                        for tool in node.tools {
                            guard let span = tool.executionSpan(asOf: node.e) else { continue }
                            let toolRect = bar(span.lowerBound, span.upperBound, lane: 2)
                            ctx.fill(Path(toolRect), with: .color(Theme.highlight))
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { point in
                    seek(atX: point.x, width: geo.size.width)
                }
            }
            .frame(height: Self.laneHeight * 3)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .help("点击可跳到对应轮次")
    }

    /// Strip click → the turn owning that moment (TraceView.tsx onClick).
    private func seek(atX x: CGFloat, width: CGFloat) {
        let total = max(data.tmax, 1)
        guard width > 0, let first = inputs.first else { return }
        let t = Double(x / width) * total
        var target = first.turn
        for input in inputs {
            if input.ts <= t {
                target = input.turn
            } else {
                break
            }
        }
        onSeek(target)
    }
}

// MARK: - Event rows (.trace-row)

private struct TraceRowView: View {
    let row: TraceRow
    let expanded: Bool
    let highlighted: Bool
    let isActive: Bool
    let onToggle: () -> Void
    let onLocateInChat: (TraceConversationLocation) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RowButton(highlighted: highlighted, hoverBackground: Theme.cardSurface, action: onToggle) {
                HStack(spacing: 8) {
                    TraceDot(color: row.kind.dotColor, dim: row.kind == .reasoning,
                             live: isActive && isLive)
                        .padding(.leading, 12)
                    StatusPill(title: row.kind.title, foreground: row.kind.badgeForeground)
                    rowText
                        .frame(maxWidth: .infinity, alignment: .leading)
                    durLabel
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.muted)
                }
                .padding(.vertical, 3)
                .padding(.trailing, 8)
            }
            .accessibilityLabel(accessibilityText)
            .accessibilityValue(expanded ? LoomCopy.expanded : LoomCopy.collapsed)
            if expanded {
                TraceRowDetail(row: row, onLocateInChat: onLocateInChat)
            }
        }
    }

    /// Semantic liveness — running tool / streaming text / open reasoning
    /// segment. Position is never consulted: the tail row and the live row
    /// routinely disagree (a streaming reply sits below finished tools,
    /// parallel calls keep several rows alive at once).
    private var isLive: Bool {
        switch row.kind {
        case .tool: row.tool?.status == .running
        case .assistant, .reasoning: row.live
        default: false
        }
    }

    private var accessibilityText: String {
        "\(row.kind.title)：\(row.tool.map { "\($0.name) \($0.target ?? "")" } ?? row.text)"
    }

    @ViewBuilder
    private var rowText: some View {
        if let tool = row.tool {
            // .trace-text.mono: toolname + target + " → result".
            let failed = tool.status == .failed
            let result = tool.status == .running
                ? ""
                : Self.firstLine(tool.errorMessage ?? tool.output ?? "")
            (Text(tool.name).font(.system(size: Theme.textXs, design: .monospaced).weight(.semibold))
                .foregroundStyle(Theme.primaryText)
                + Text(" \(Self.firstLine(tool.target ?? ""))")
                .font(Theme.monoXs)
                .foregroundStyle(Theme.fg)
                + Text(result.isEmpty ? "" : " → \(result)")
                .font(Theme.monoXs)
                .foregroundStyle(failed ? Theme.errorText : Theme.muted))
                .lineLimit(1)
                .truncationMode(.tail)
        } else {
            let text = Self.firstLine(row.text)
            Text(text.isEmpty ? "（无内容）" : text)
                .font(.system(size: Theme.textSm))
                .foregroundStyle(row.kind == .error ? Theme.errorText
                    : (row.kind == .notice && row.warn) ? Theme.warningText : Theme.fg)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    @ViewBuilder
    private var durLabel: some View {
        let label: String? = switch row.kind {
        case .tool:
            row.tool?.status == .running
                ? LoomCopy.running
                : row.tool?.durationMs.map(Self.fmtMs)
        case .reasoning:
            row.reasoningMs.flatMap { $0 > 0 ? Self.fmtMs($0) : nil }
        case .assistant:
            row.live ? LoomCopy.generatingReply : nil
        default:
            nil
        }
        if let label, !label.isEmpty {
            Text(label)
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
        }
    }

    static func firstLine(_ s: String) -> String {
        s.firstIndex(of: "\n").map { String(s[..<$0]) } ?? s
    }

    static func fmtMs(_ ms: Int64) -> String {
        formatDuration(ms)
    }
}

/// Gutter dot. A live row emits a sonar ring at the shared 1.6s cadence
/// (plan node, maze is-live) — an ambient "the agent is here" signal,
/// never an alarm. Reduce Motion degrades the ring to a static halo.
/// The opaque base occludes the gutter rail (the dim reasoning dot used
/// to let it show through; composite color unchanged).
private struct TraceDot: View {
    let color: Color
    let dim: Bool
    let live: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rippling = false

    var body: some View {
        ZStack {
            Circle().fill(Theme.bg0)
            Circle()
                .fill(color)
                .opacity(dim ? 0.5 : 1)
            if live {
                Circle()
                    .stroke(color.opacity(0.55), lineWidth: 1)
                    .scaleEffect(reduceMotion ? 1.6 : rippling ? 2.1 : 1)
                    .opacity(reduceMotion ? 1 : rippling ? 0 : 0.9)
            }
        }
        .frame(width: 8, height: 8)
        .onAppear { startRipple() }
        .onChange(of: live) { _, new in
            if new {
                startRipple()
            } else {
                rippling = false
            }
        }
    }

    private func startRipple() {
        guard live, !reduceMotion, !rippling else { return }
        withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) {
            rippling = true
        }
    }
}

// MARK: - Inline expansion (.trace-expand)

private struct TraceRowDetail: View {
    let row: TraceRow
    let onLocateInChat: (TraceConversationLocation) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch row.kind {
            case .assistant:
                MarkdownText(source: row.text)
            case .tool:
                if let tool = row.tool {
                    if let target = tool.target, !target.isEmpty {
                        block(LoomCopy.toolArguments, text: target)
                    }
                    if let diff = tool.diff, !diff.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("文件变更")
                                    .font(.system(size: Theme.textXs))
                                    .foregroundStyle(Theme.muted)
                                Spacer()
                                GhostButton(.compact) {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(diff, forType: .string)
                                    ToastCenter.shared.post("已复制文件变更", info: true)
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                }
                                .help("复制文件变更")
                                .accessibilityLabel("复制文件变更")
                            }
                            let parsed = DiffParseCache.parse(diff)
                            let scrolls = parsed.lines.count > 12
                            DiffLines(lines: parsed.lines[...], scrollsVertically: scrolls)
                                .frame(height: scrolls ? 240 : nil)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSm))
                        }
                    }
                    if tool.status != .running {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(LoomCopy.toolResult)
                                .font(.system(size: Theme.textXs))
                                .foregroundStyle(Theme.muted)
                            if let error = tool.errorMessage, !error.isEmpty {
                                Text(error)
                                    .font(.system(size: Theme.textXs))
                                    .foregroundStyle(Theme.errorText)
                            }
                            pre(tool.fullOutput ?? tool.output ?? "（无输出）")
                        }
                    }
                }
            case .user, .reasoning, .error, .notice:
                pre(row.text)
            }
            if let location = row.conversationLocation {
                CompactActionButton(title: "在会话中定位", systemImage: "arrow.turn.down.right") { onLocateInChat(location) }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .outlinedSurface(radius: Theme.radiusSm)
        .padding(.leading, 24)
        .padding(.bottom, 6)
        .padding(.top, 2)
    }

    private func block(_ title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
            pre(text)
        }
    }

    /// .trace-expand-pre: mono block on bg0, hugs short text and scrolls past 240px.
    private func pre(_ text: String) -> some View {
        let content = Text(text)
            .font(Theme.monoXs)
            .foregroundStyle(Theme.fg)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        return ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView {
                content.fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxHeight: 240)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Theme.bg0, in: RoundedRectangle(cornerRadius: Theme.radiusSm))
    }
}
