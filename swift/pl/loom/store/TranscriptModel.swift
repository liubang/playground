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
import CryptoKit
import Foundation

/// Navigation is an event, not just a target: repeating the same call must
/// reveal it again after the user manually collapses its group.
struct ToolRevealRequest: Equatable {
    let callId: String
    let sequence: UInt64
    let rowId: String

    static func scrollId(callId: String, rowId: String? = nil) -> String {
        // Providers can reuse call IDs in another message or the live draft.
        if let rowId {
            return "chat-row-tool-\(rowId.utf8.count):\(rowId):\(callId)"
        }
        return "chat-tool-\(callId)"
    }
}

/// Never substitute the catalog default for a known session model whose
/// provider is missing. A bare name is preferable to a false qualified ref.
func currentModelReference(provider: String, model: String, defaultRef: String?) -> String {
    guard !model.isEmpty else { return defaultRef ?? "" }
    return provider.isEmpty ? model : "\(provider)/\(model)"
}

/// Owned by one warm SessionStore. Auto-fold protection is temporary;
/// a deliberate toggle on a live or completed turn is a lasting choice.
struct TurnProcessState: Equatable {
    private(set) var followingBottom = true
    private(set) var selectingText = false
    private(set) var observedRuns: Set<String> = []
    private(set) var expandedRuns: Set<String> = []
    private(set) var rowIDOverrides: [String: String] = [:]
    private var decidedRuns: Set<String> = []
    private var deferredRuns: Set<String> = []
    private var runOrder: [String] = []
    static let maximumRuns = 400
    var retainedRunCount: Int {
        runOrder.count
    }

    private mutating func retain(_ run: String) {
        runOrder.removeAll { $0 == run }
        runOrder.append(run)
        while runOrder.count > Self.maximumRuns {
            let evicted = runOrder.removeFirst()
            decidedRuns.remove(evicted)
            deferredRuns.remove(evicted)
            expandedRuns.remove(evicted)
            observedRuns.remove(evicted)
            rowIDOverrides.removeValue(forKey: evicted)
        }
    }

    mutating func observeRun(_ run: String, rowID: String? = nil) {
        if let rowID {
            rowIDOverrides[run] = rowID == TranscriptModel.ProcessRowModel.id(for: run) ? nil : rowID
        }
        if observedRuns.insert(run).inserted {
            retain(run)
        }
    }

    private var canFold: Bool {
        followingBottom && !selectingText
    }

    mutating func setFollowingBottom(_ following: Bool) -> Bool {
        followingBottom = following
        return foldDeferredIfSafe()
    }

    mutating func setSelectingText(_ selecting: Bool) -> Bool {
        selectingText = selecting
        return foldDeferredIfSafe()
    }

    private mutating func foldDeferredIfSafe() -> Bool {
        guard canFold, !deferredRuns.isEmpty else { return false }
        expandedRuns.subtract(deferredRuns)
        deferredRuns.removeAll()
        return true
    }

    mutating func setExpanded(runId: String, expanded: Bool) {
        retain(runId)
        decidedRuns.insert(runId)
        deferredRuns.remove(runId)
        if expanded {
            expandedRuns.insert(runId)
        } else {
            expandedRuns.remove(runId)
        }
    }

    mutating func reconcile(eligibleRuns: Set<String>) {
        // Cold history needs no state entry; leave the bounded cache for
        // runs we saw live and explicit user choices.
        for run in eligibleRuns.intersection(observedRuns).subtracting(decidedRuns) {
            decidedRuns.insert(run)
            if !canFold {
                deferredRuns.insert(run)
                expandedRuns.insert(run)
            }
        }
    }
}

/// A compact, navigable index of the process's recorded tool calls. These
/// are counts of actions, not claims about verification or their side effects.
struct ProcessSummary: Equatable {
    struct Tool: Equatable, Identifiable {
        let id: String
        let name: String
        let target: String?
        let status: ToolRenderModel.Status
    }

    struct ActionCount: Equatable, Identifiable {
        let label: String
        let count: Int

        var id: String {
            label
        }
    }

    let tools: [Tool]
    let durationMs: Int64?
    let issues: [Tool]
    let issueLabel: String
    /// Semantic verb counts (e.g. 读取 2、搜索 1、编辑 1、运行命令 1) for collapsed summaries.
    let actionCounts: [ActionCount]

    var firstIssue: Tool? {
        issues.first
    }

    /// Concise collapsed summary line: `"共 N 步 · 读取 2、编辑 1"` when tools exist.
    var summaryHeadline: String {
        guard !tools.isEmpty else { return LoomCopy.executionProcess }
        let breakdown = actionCounts.prefix(4).map { "\($0.label) \($0.count)" }.joined(separator: "、")
        return breakdown.isEmpty ? "共 \(tools.count) 步" : "共 \(tools.count) 步 · \(breakdown)"
    }

    init(tools: [Tool], durationMs: Int64?) {
        self.tools = tools
        self.durationMs = durationMs.flatMap { $0 > 0 ? $0 : nil }
        var counts: [ToolRenderModel.Status: Int] = [:]
        issues = tools.filter { tool in
            guard tool.status.issueTitle != nil else { return false }
            counts[tool.status, default: 0] += 1
            return true
        }
        issueLabel = [ToolRenderModel.Status.failed, .preparationFailed, .approvalDenied, .permissionBlocked, .cancelled, .unknown]
            .compactMap { status -> String? in
                guard let count = counts[status], let title = status.issueTitle else { return nil }
                return "\(count) 次\(title)"
            }.joined(separator: " · ")

        var order: [String] = []
        var byAction: [String: Int] = [:]
        for tool in tools {
            let bucket = Self.actionLabel(for: tool.name)
            if byAction[bucket] == nil {
                order.append(bucket)
            }
            byAction[bucket, default: 0] += 1
        }
        actionCounts = order.map { ActionCount(label: $0, count: byAction[$0] ?? 0) }
    }

    private static func actionLabel(for toolName: String) -> String {
        switch toolName {
        case "read_file", "list_dir", "view_image": "读取"
        case "glob", "grep", "search", "search_text", "web_search", "kb_search", "kb_read": "搜索"
        case "edit", "write", "apply_patch", "multi_edit", "MultiEdit", "write_file": "编辑"
        case "run_cmd", "exec_session", "write_stdin": "命令"
        case "delegate_task": "委派"
        case "web_fetch": "网页"
        case "read_skill": "技能"
        case "update_plan", "update_goal": "计划"
        default: ToolMeta.verb(for: toolName)
        }
    }

    static func merge(saved: [Tool], draft: [Tool], durationMs: Int64?) -> ProcessSummary {
        var tools: [Tool] = []
        var indexByID: [String: Int] = [:]
        for tool in saved + draft {
            if let index = indexByID[tool.id] {
                // A terminal snapshot wins. An event can still finish a call
                // the snapshot only knew as scheduled.
                if !tools[index].status.isTerminal, tool.status.isTerminal {
                    tools[index] = tool
                }
            } else {
                indexByID[tool.id] = tools.count
                tools.append(tool)
            }
        }
        return ProcessSummary(tools: tools, durationMs: durationMs)
    }
}

struct ToolApprovalKey: Equatable, Hashable {
    let callId: String
    let runId: String?
}

struct ToolApprovals: Equatable, Sendable {
    var pending: [ApprovalRequestedPayload] = []
    var results: [ApprovalResolvedPayload] = []

    var isEmpty: Bool {
        pending.isEmpty && results.isEmpty
    }
}

// MARK: - Transcript model (derived render data, built on state change)

/// Everything the transcript view needs, derived from the authoritative
/// message list in ONE pass. Previously these were SwiftUI computed
/// properties (toolResults / visibleMessages / actionMessageIds, plus a
/// per-row assistantItems and the ToolBlock model — LCS diff included),
/// which meant every streaming frame re-walked the entire history
/// three times and re-ran every edit's 400x400 LCS DP. SessionStore
/// rebuilds this model only when `messages` or `state` actually change
/// (turn boundaries), and the per-tool render model is memoized by
/// call content, so a body re-evaluation is pure lookup.
struct TranscriptModel: Equatable {
    /// One transcript line: a message row, or a turn-summary card
    /// appended at a finished turn's boundary (WebUI closeTurn — the
    /// card has no message of its own; it is keyed by run_id).
    enum Row: Identifiable, Equatable {
        case message(MessageRowModel)
        case delivery(DeliveryRowModel)
        case turnSummary(TurnSummary)
        case process(ProcessRowModel)

        var id: String {
            switch self {
            case let .message(model):
                model.message.id
            case let .delivery(model):
                "delivery-\(model.source.message.id)"
            case let .process(model):
                model.id
            case let .turnSummary(summary):
                "tsm-\(summary.runId ?? "turn\(summary.turn ?? 0)")"
            }
        }
    }

    struct ProcessRowModel: Identifiable, Equatable {
        let id: String
        let runId: String?
        let expanded: Bool
        var isLive = false

        static func id(for runId: String) -> String {
            "process-\(runId)"
        }
    }

    /// The message-row payload (the old Row struct): the source
    /// message plus its precomputed render items and the
    /// turn-boundary action flag.
    struct MessageRowModel: Equatable {
        let message: Message
        let items: [Item]
        let showActions: Bool
        var isLiveProcess = false

        func containsTool(callId: String) -> Bool {
            items.contains { item in
                switch item {
                case let .tool(tool): tool.callId == callId
                case let .toolGroup(group): group.containsTool(callId: callId)
                default: false
                }
            }
        }
    }

    /// A result-only reference to the original row, never a rewritten message.
    /// Tool media is already normalized (inline precedence / model-only / command streams).
    struct DeliveryRowModel: Equatable {
        let source: MessageRowModel
        let isFinal: Bool
        let showsReview: Bool

        var items: [Item] {
            source.items.filter { item in
                switch item {
                case .image, .artifact: !isFinal
                // A completed presentation is either in the answer or stays in its tool card.
                case let .tool(tool):
                    !tool.requiresFullToolBlock && tool.name != presentImageTool && tool.hasDelivery(showsReview: showsReview)
                case let .toolGroup(group): group.tools.contains { $0.hasDelivery(showsReview: showsReview) }
                default: false
                }
            }
        }
    }

    /// One render unit inside an assistant row (tool_call + tool_result
    /// already merged, tool render model precomputed).
    enum Item: Equatable {
        case markdown(String)
        case answerMarkdown([MarkdownText.Block])
        case reasoning(ContentPart.Reasoning)
        case tool(ToolRenderModel)
        case toolGroup(ToolGroupModel)
        case toolDelivery(ToolRenderModel)
        case image(ContentPart.ImageContent)
        case artifact(ContentPart.Artifact)
    }

    struct TurnIndexEntry: Identifiable, Equatable {
        let id: String // The opening user message's row ID.
        let number: Int
        let prompt: String
        let reply: String?
    }

    static let empty = TranscriptModel(rows: [])

    let rows: [Row]
    /// Independent of process folding and the view's history window.
    private(set) var turnIndex: [TurnIndexEntry] = []
    /// For each foldable run, the message IDs whose answer content stays visible.
    var processes: [String: Set<String>] = [:]
    var processSummaries: [String: ProcessSummary] = [:]
    var currentProcessTools: [ProcessSummary.Tool] = []
    var pendingApprovalRows: [String: String] = [:] // approval ID → message ID
    var approvalToolOwners: [String: [ToolApprovalKey: Int]] = [:]
    var runsWithAnswerImages: Set<String> = []

    private static let presentImageTool = "present_image"

    /// An explicit run never falls through to a tool in another run. Untagged
    /// approvals from older servers are safe only when the call has one owner.
    private static func approvalTool(
        callId: String, runId: String?, owners: [String: [ToolApprovalKey: Int]],
    ) -> ToolApprovalKey? {
        guard let calls = owners[callId] else { return nil }
        if let runId, !runId.isEmpty {
            let key = ToolApprovalKey(callId: callId, runId: runId)
            return calls[key] == 1 ? key : nil
        }
        guard calls.count == 1, let (key, count) = calls.first, count == 1 else { return nil }
        return key
    }

    func containsApprovalOwner(callId: String, runId: String?) -> Bool {
        guard let calls = approvalToolOwners[callId] else { return false }
        guard let runId, !runId.isEmpty else { return true }
        return calls[ToolApprovalKey(callId: callId, runId: runId)] != nil
    }

    private static func isProcessItem(_ item: Item, isFinal: Bool) -> Bool {
        switch item {
        case .reasoning, .tool, .toolGroup: true
        case .markdown, .answerMarkdown, .image, .artifact, .toolDelivery: !isFinal
        }
    }

    /// Visibility is a separate flat projection: hidden rows do not consume the
    /// first-paint/backfill window, and expanded rows keep their source IDs/order.
    func projectedRows(
        expandedRuns: Set<String>, currentProcess: ProcessRowModel? = nil,
        currentPromptID: String? = nil, processRowIDs: [String: String] = [:],
    ) -> [Row] {
        var output: [Row] = []
        var emitted: Set<String> = []
        // turn.finished and the saved messages can become available in either order.
        var inline = currentProcess.flatMap { process in
            process.runId.flatMap { processes[$0] } == nil ? process : nil
        }

        func emitInlineProcess() {
            if let process = inline {
                output.append(.process(process))
                inline = nil
            }
        }

        func emitCompletedProcess(_ run: String) {
            guard processes[run] != nil, emitted.insert(run).inserted else { return }
            output.append(.process(ProcessRowModel(
                id: processRowIDs[run] ?? ProcessRowModel.id(for: run), runId: run,
                expanded: expandedRuns.contains(run),
            )))
        }
        var anchors: [String: String] = [:]
        var deliveries: [String: [Row]] = [:]
        var summaries: [String: Row] = [:]
        var summariesBeforeAnswer: [String: Row] = [:]
        for row in rows {
            if case let .turnSummary(summary) = row, let run = summary.runId,
               processes[run] != nil, !(summary.changes ?? []).isEmpty
            {
                if runsWithAnswerImages.contains(run) {
                    if expandedRuns.contains(run) {
                        summariesBeforeAnswer[run] = row
                    }
                } else if !expandedRuns.contains(run) {
                    summaries[run] = row
                }
            }
            if case let .message(model) = row, let run = model.message.metadata?["run_id"],
               let finals = processes[run], finals.contains(model.message.id)
            {
                anchors[run] = row.id
            }
        }
        for row in rows {
            guard case let .message(model) = row, model.message.role == .assistant,
                  let run = model.message.metadata?["run_id"], let finals = processes[run],
                  !expandedRuns.contains(run)
            else { continue }
            let delivery = DeliveryRowModel(source: model, isFinal: finals.contains(model.message.id),
                                            showsReview: summaries[run] == nil && !runsWithAnswerImages.contains(run))
            if !delivery.items.isEmpty {
                deliveries[run, default: []].append(.delivery(delivery))
            }
        }
        for row in rows {
            if case let .message(model) = row {
                let message = model.message
                let run = message.metadata?["run_id"]
                if message.opensTurn {
                    output.append(row)
                    if let run {
                        emitCompletedProcess(run)
                    }
                    if message.id == currentPromptID || (run != nil && run == inline?.runId) {
                        emitInlineProcess()
                    }
                    continue
                }
                if message.role == .assistant || message.isInternalContinuation || message.isSteering {
                    if let run {
                        emitCompletedProcess(run)
                    }
                    if model.isLiveProcess || (inline?.runId != nil && inline?.runId == run) {
                        emitInlineProcess()
                    }
                }
            }
            if currentProcess?.expanded == false, case let .message(model) = row, model.isLiveProcess,
               !model.message.isSteering
            {
                let items = model.items.compactMap { item -> Item? in
                    switch item {
                    case .reasoning: nil
                    case let .tool(tool) where !tool.requiresFullToolBlock:
                        tool.isVisibleDuringWork ? .toolDelivery(tool) : nil
                    default: item
                    }
                }
                if !items.isEmpty {
                    output.append(.message(MessageRowModel(
                        message: model.message, items: items, showActions: model.showActions, isLiveProcess: true,
                    )))
                }
                continue
            }
            if case let .turnSummary(summary) = row, let run = summary.runId,
               summaries[run] != nil || runsWithAnswerImages.contains(run)
            {
                continue
            }
            guard case let .message(model) = row,
                  model.message.role == .assistant || model.message.isInternalContinuation,
                  let run = model.message.metadata?["run_id"],
                  let finals = processes[run]
            else { output.append(row); continue }
            if model.message.isInternalContinuation {
                if expandedRuns.contains(run) {
                    output.append(row)
                }
                continue
            }
            let isFinal = finals.contains(model.message.id)
            if expandedRuns.contains(run) {
                if isFinal, let summary = summariesBeforeAnswer.removeValue(forKey: run) {
                    output.append(summary)
                }
                output.append(row)
            } else {
                let items = model.items.filter { item in
                    // Keep the waiter, not the surrounding process or other tools in its row.
                    if case let .tool(tool) = item, tool.requiresFullToolBlock {
                        return true
                    }
                    return !Self.isProcessItem(item, isFinal: isFinal)
                }
                if !items.isEmpty {
                    output.append(.message(MessageRowModel(
                        message: model.message, items: items, showActions: isFinal && model.showActions,
                    )))
                }
                if anchors[run] == row.id {
                    output.append(contentsOf: deliveries[run] ?? [])
                    if let summary = summaries[run] {
                        output.append(summary)
                    }
                }
            }
        }
        // The run may be preparing, with nothing saved beyond the prompt yet.
        emitInlineProcess()
        return output
    }

    struct ToolLocation: Equatable {
        let rowId: String
        let scrollId: String
        var processRunId: String?
        var isLiveProcess = false
    }

    func toolLocation(callId: String, runId: String? = nil) -> ToolLocation? {
        for case let .message(model) in rows {
            let message = model.message
            let run = message.metadata?["run_id"]
            if runId == nil || run == runId, model.containsTool(callId: callId) {
                return ToolLocation(
                    rowId: message.id, scrollId: ToolRevealRequest.scrollId(callId: callId, rowId: message.id),
                    processRunId: run.flatMap { processes[$0] != nil ? $0 : nil }, isLiveProcess: model.isLiveProcess,
                )
            }
        }
        return nil
    }

    /// Builds the model from the authoritative history. `midTurn` is
    /// the ChatView gate (running/cancelling/awaitingApproval) that
    /// keeps the action row off the transcript tail while a turn is
    /// in flight (WebUI closeTurn). `turnSummaries` is the snapshot's
    /// per-turn file-change projection: each becomes a closing card
    /// appended at its turn boundary.
    static func build(
        messages: [Message], midTurn: Bool, turnSummaries: [TurnSummary] = [],
        turnClosures: [TurnClosure] = [], activeRunId: String? = nil, closingProcessRunId: String? = nil,
        pendingApprovals: [ApprovalRequestedPayload] = [], approvalResults: [ApprovalResolvedPayload] = [],
    ) -> TranscriptModel {
        // Folding requires strict same-run evidence. Display prefers same-run
        // results but preserves legacy last-by-call-ID pairing for recovery and
        // untagged history; recovery may stamp the result with a new run ID.
        let byRun = Dictionary(grouping: messages.filter { $0.role == .assistant }, by: { $0.metadata?["run_id"] })
        var resultsByRun: [String?: [String: [ContentPart.ToolResult]]] = [:]
        var globalResults: [String: ContentPart.ToolResult] = [:]
        var approvalToolOwners: [String: [ToolApprovalKey: Int]] = [:]
        for message in messages where message.role == .assistant {
            let run = message.metadata?["run_id"]
            for part in message.parts {
                if case let .toolResult(result) = part {
                    resultsByRun[run, default: [:]][result.callId, default: []].append(result)
                    globalResults[result.callId] = result
                } else if case let .toolCall(call) = part, !call.id.isEmpty {
                    let key = ToolApprovalKey(callId: call.id, runId: run)
                    approvalToolOwners[call.id, default: [:]][key, default: 0] += 1
                }
            }
        }
        var approvalsByTool: [ToolApprovalKey: ToolApprovals] = [:]
        for request in pendingApprovals {
            if let key = approvalTool(callId: request.callId, runId: request.runId, owners: approvalToolOwners) {
                approvalsByTool[key, default: .init()].pending.append(request)
            }
        }
        for result in approvalResults {
            if let callId = result.callId,
               let key = approvalTool(callId: callId, runId: result.runId, owners: approvalToolOwners)
            {
                approvalsByTool[key, default: .init()].results.append(result)
            }
        }
        let pairedResults = resultsByRun.mapValues { results in results.compactMapValues { $0.last } }
        // Success and needs_user both require an explicit terminal answer before folding.
        var processes: [String: Set<String>] = [:]
        let byId = Dictionary(grouping: messages, by: \.id)
        let continuationRuns = Set(messages.filter(\.isInternalContinuation).compactMap { $0.metadata?["run_id"] })
        var processDurations: [String: Int64] = [:]
        for closure in turnClosures {
            // A new turn may not have a run ID or any saved messages yet.
            // Only the identified active run can invalidate terminal evidence.
            guard let run = closure.runId, !run.isEmpty,
                  closure.outcome == "succeeded" || closure.outcome == "needs_user",
                  !(midTurn && activeRunId == run),
                  let ids = closure.finalAnswerMessageIds, !ids.isEmpty,
                  Set(ids).count == ids.count,
                  ids.allSatisfy({ id in
                      guard !id.isEmpty, let matches = byId[id], matches.count == 1, let message = matches.first
                      else { return false }
                      return message.role == .assistant && message.status == .final
                          && message.metadata?["run_id"] == run
                          && message.parts.contains(where: isAnswerPart)
                  }),
                  !(byRun[run] ?? []).contains(where: { $0.status != .final }),
                  toolsAreComplete(messages: byRun[run] ?? [], results: resultsByRun[run] ?? [:])
            else { continue }
            let finals = Set(ids)
            let hasProcess = continuationRuns.contains(run)
                || (byRun[run] ?? []).contains { message in
                    message.parts.contains { part in
                        switch part {
                        case .reasoning, .toolCall: true
                        case .toolResult, .unknown: false
                        default: !finals.contains(message.id)
                        }
                    }
                }
            if hasProcess {
                processes[run] = finals
                processDurations[run] = closure.durationMs
            }
        }
        // Conflicting/duplicate terminal records are not trustworthy.
        for (run, records) in Dictionary(grouping: turnClosures, by: { $0.runId ?? "" })
            where records.count > 1
        {
            processes.removeValue(forKey: run)
        }
        var answerImagesByRun: [String: AnswerImageProjection] = [:]
        for (run, finals) in processes {
            // Only the terminal record's own answer IDs can select an image.
            answerImagesByRun[run] = projectAnswerImages(
                messages: byRun[run] ?? [], finals: finals, results: pairedResults[run] ?? [:],
            )
        }
        preserveClosingTaskAnswers(messages: messages, processes: &processes)
        // WebUI closeTurn: the action row attaches to the LAST text
        // segment of a finished turn — settled at the next user message,
        // and at the transcript tail only when no turn is in flight.
        var actionIds: Set<String> = []
        var candidate: String?
        var turnIndex: [TurnIndexEntry] = []
        var prompt: Message?
        var reply: String?

        func indexTurn(includeReply: Bool) {
            guard let prompt else { return }
            let hasImage = prompt.parts.contains { part in
                switch part {
                case .image: true
                case let .artifact(artifact): !artifact.modelOnly && artifact.mediaType?.hasPrefix("image/") == true
                default: false
                }
            }
            turnIndex.append(TurnIndexEntry(
                id: prompt.id, number: turnIndex.count + 1,
                prompt: turnExcerpt(prompt.copyText, limit: 120) ?? (hasImage ? "图片消息" : "无文本消息"),
                reply: includeReply ? reply.flatMap { turnExcerpt($0, limit: 260) } : nil,
            ))
        }

        for message in messages {
            switch message.role {
            case .user:
                guard message.opensTurn else { continue }
                if let candidate {
                    actionIds.insert(candidate)
                }
                indexTurn(includeReply: true)
                prompt = message
                candidate = nil
                reply = nil
            case .assistant:
                let text = message.copyText
                if !text.isEmpty {
                    candidate = message.id
                    // Use visible answer text, not a hidden progress message from a folded run.
                    let finals = message.metadata?["run_id"].flatMap { processes[$0] }
                    if prompt != nil, finals?.contains(message.id) ?? true, !text.allSatisfy(\.isWhitespace) {
                        reply = text
                    }
                }
            default:
                break
            }
        }
        if !midTurn, let candidate {
            actionIds.insert(candidate)
        }
        indexTurn(includeReply: !midTurn)

        // Per-turn file-change projection (WebUI transcript.ts): keyed
        // by run_id — the same run_id stamped into assistant message
        // metadata — each summary becomes a closing card emitted at
        // its turn boundary (before the next user bubble; at the tail).
        var summariesByRun: [String: TurnSummary] = [:]
        for summary in turnSummaries {
            if let runId = summary.runId, !(summary.changes ?? []).isEmpty {
                summariesByRun[runId] = summary
            }
        }
        var emitted: Set<String> = []
        var lastRunId = ""

        var rows: [Row] = []
        rows.reserveCapacity(messages.count + summariesByRun.count)
        var renderableProcessRuns: Set<String> = []
        var processTools: [String: [ProcessSummary.Tool]] = [:]
        var currentProcessTools: [ProcessSummary.Tool] = []
        var pendingApprovalRows: [String: String] = [:]
        // Preserve the immediate next assistant's run (including nil metadata)
        // without repeatedly scanning suffixes containing only user/system rows.
        var nextAssistantRuns = [String?](repeating: nil, count: messages.count)
        var nextAssistantRun: String?
        for index in messages.indices.reversed() {
            nextAssistantRuns[index] = nextAssistantRun
            if messages[index].role == .assistant {
                nextAssistantRun = messages[index].metadata?["run_id"]
            }
        }

        func emitSummary() {
            guard !lastRunId.isEmpty, !emitted.contains(lastRunId),
                  let summary = summariesByRun[lastRunId]
            else { return }
            emitted.insert(lastRunId)
            rows.append(.turnSummary(summary))
        }

        // A busy snapshot may not include the new prompt yet. If its run is
        // known, do not use an earlier turn's opener as the fallback boundary.
        let displayRun = midTurn ? activeRunId : closingProcessRunId
        let closedRuns = Set(turnClosures.compactMap(\.runId))
        let activeTurnStart: Int = if let displayRun {
            messages.firstIndex { $0.metadata?["run_id"] == displayRun } ?? messages.count
        } else if midTurn {
            messages.lastIndex(where: \.opensTurn) ?? 0
        } else {
            messages.count
        }
        func belongsToLiveTurn(at index: Int, runId: String?) -> Bool {
            if let runId {
                if processes[runId] != nil {
                    return false
                }
                if let displayRun {
                    return displayRun == runId
                }
                if closedRuns.contains(runId) {
                    return false
                }
            }
            return (midTurn || closingProcessRunId != nil) && index >= activeTurnStart
        }

        for (index, message) in messages.enumerated() {
            switch message.role {
            case .user:
                let run = message.metadata?["run_id"].flatMap { $0.isEmpty ? nil : $0 } as String?
                if message.opensTurn, let run, run != lastRunId {
                    // The persisted opener owns the run even if cancellation
                    // left no assistant message to attach its changes to.
                    emitSummary()
                    lastRunId = run
                } else if message.opensTurn, run == nil, nextAssistantRuns[index] != lastRunId {
                    emitSummary()
                }
                if message.isInternalContinuation, let run, processes[run] != nil {
                    renderableProcessRuns.insert(run)
                }
                let liveInput = !message.opensTurn && belongsToLiveTurn(at: index, runId: run)
                rows.append(.message(MessageRowModel(
                    message: message, items: [], showActions: false, isLiveProcess: liveInput,
                )))
            case .assistant:
                // The agent loop stamps run_id metadata when persisting
                // the message; a run's summaries key off its LAST one.
                if let runId = message.metadata?["run_id"], !runId.isEmpty {
                    if runId != lastRunId {
                        emitSummary()
                        lastRunId = runId
                    }
                }
                let run = message.metadata?["run_id"]
                let live = belongsToLiveTurn(at: index, runId: run)
                let images = run.flatMap { answerImagesByRun[$0] }
                let items = assistantItems(
                    of: message,
                    toolResults: pairedResults[run] ?? [:],
                    fallbackToolResults: globalResults,
                    approvalsByTool: approvalsByTool,
                    groupTools: processes[run ?? ""] == nil && !live && index < activeTurnStart
                        && message.status == .final && !actionIds.contains(message.id),
                    answerBlocks: images?.blocksByMessage[message.id] ?? [:],
                    selectedImageIDs: images?.selectedIDs ?? [],
                )
                // Pure tool_result carriers fold into their call's block
                // and leave no row of their own (WebUI parity).
                if items.isEmpty {
                    continue
                }
                for case let .tool(tool) in items {
                    for request in tool.approvals.pending {
                        pendingApprovalRows[request.approvalId] = message.id
                    }
                    if let entry = tool.processSummaryEntry {
                        if let run, processes[run] != nil {
                            processTools[run, default: []].append(entry)
                        } else if live {
                            currentProcessTools.append(entry)
                        }
                    }
                }
                if let run, let finals = processes[run],
                   items.contains(where: { isProcessItem($0, isFinal: finals.contains(message.id)) })
                {
                    renderableProcessRuns.insert(run)
                }
                rows.append(.message(MessageRowModel(
                    message: message,
                    items: items,
                    showActions: actionIds.contains(message.id), isLiveProcess: live,
                )))
            default:
                rows.append(.message(MessageRowModel(message: message, items: [], showActions: false)))
            }
        }
        emitSummary()
        // Require actual renderable process content, not whitespace/model-only parts.
        processes = processes.filter { renderableProcessRuns.contains($0.key) }
        var processSummaries: [String: ProcessSummary] = [:]
        for run in processes.keys {
            processSummaries[run] = ProcessSummary(tools: processTools[run] ?? [], durationMs: processDurations[run])
        }
        return TranscriptModel(
            rows: rows, turnIndex: turnIndex, processes: processes, processSummaries: processSummaries,
            currentProcessTools: currentProcessTools, pendingApprovalRows: pendingApprovalRows,
            approvalToolOwners: approvalToolOwners, runsWithAnswerImages: Set(answerImagesByRun.keys),
        )
    }

    private static func turnExcerpt(_ text: String, limit: Int) -> String? {
        let slice = text.drop(while: \.isWhitespace).prefix(limit + 1)
        guard !slice.isEmpty else { return nil }
        let excerpt = slice.prefix(limit).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return slice.count > limit ? excerpt + "…" : excerpt
    }

    private struct AnswerImageProjection {
        var blocksByMessage: [String: [Int: [MarkdownText.Block]]] = [:]
        var selectedIDs: Set<String> = []
    }

    private static func projectAnswerImages(
        messages: [Message], finals: Set<String>, results: [String: ContentPart.ToolResult],
    ) -> AnswerImageProjection? {
        let presentations = messages.flatMap { message in
            message.parts.compactMap { part -> ContentPart.ToolResult? in
                guard case let .toolCall(call) = part, call.name == presentImageTool else { return nil }
                return results[call.id]
            }
        }
        guard !presentations.isEmpty else { return nil }
        let successful = presentations.filter { $0.status == "success" && $0.error == nil }
        guard !successful.isEmpty else { return nil }
        let firstFinal = messages.first { finals.contains($0.id) }
        let legacy = legacyAnswerImage(
            presentations: presentations, successful: successful, messages: messages, finals: finals,
        )
        let legacyPlacement = legacy.flatMap { image in
            firstFinal.flatMap { legacyImagePlacement(in: $0, image: image) }
        }

        // Do not use the display pairing's global fallback. Both the call and its
        // successful result must precede the reference in this verified run.
        var calls: Set<String> = []
        var available: [String: ContentPart.Artifact] = [:]
        var projection = AnswerImageProjection()
        for message in messages {
            for (index, part) in message.parts.enumerated() {
                switch part {
                case let .toolCall(call) where call.name == presentImageTool:
                    calls.insert(call.id)
                case let .toolResult(result) where calls.contains(result.callId):
                    for image in presentationImages(result) {
                        available[image.id] = image
                    }
                case let .text(text) where finals.contains(message.id):
                    let blocks: [MarkdownText.Block]? = if let legacy, let legacyPlacement, firstFinal?.id == message.id,
                                                           legacyPlacement.part == index, available[legacy.id] != nil
                    {
                        legacyPlacement.blocks
                    } else if !available.isEmpty {
                        MarkdownText.projectAnswerImages(in: text) { available[$0] }
                    } else {
                        nil
                    }
                    if let blocks {
                        projection.blocksByMessage[message.id, default: [:]][index] = blocks
                        for case let .answerImage(artifact, _) in blocks {
                            projection.selectedIDs.insert(artifact.id)
                        }
                    }
                default: break
                }
            }
        }
        return projection.selectedIDs.isEmpty ? nil : projection
    }

    private static func presentationImages(_ result: ContentPart.ToolResult) -> [ContentPart.Artifact] {
        guard result.status == "success", result.error == nil else { return [] }
        let reference = result.metadata?["image_reference"]
        return (result.content ?? []).compactMap { part in
            guard case let .artifact(artifact) = part, !artifact.modelOnly,
                  MarkdownText.isAnswerImageID(artifact.id), artifact.mediaType?.hasPrefix("image/") == true,
                  reference == nil || (artifact.presentOnly && reference == artifact.id)
            else { return nil }
            return artifact
        }
    }

    private static func legacyAnswerImage(
        presentations: [ContentPart.ToolResult], successful: [ContentPart.ToolResult],
        messages: [Message], finals: Set<String>,
    ) -> ContentPart.Artifact? {
        guard successful.count == 1, let result = successful.first,
              !presentations.contains(where: { $0.metadata?["image_reference"] != nil }),
              !(result.content ?? []).contains(where: { part in
                  if case .image = part {
                      return true
                  }
                  return false
              })
        else { return nil }
        let images = presentationImages(result)
        guard images.count == 1, let image = images.first else { return nil }
        for message in messages where finals.contains(message.id) {
            for part in message.parts {
                switch part {
                // Even an unresolved or malformed reference is not a cue to guess.
                case let .text(text) where MarkdownText.containsAnswerImageReference(text): return nil
                case .image: return nil
                case let .artifact(artifact) where !artifact.modelOnly: return nil
                default: break
                }
            }
        }
        return image
    }

    private static func legacyImagePlacement(
        in message: Message, image: ContentPart.Artifact,
    ) -> (part: Int, blocks: [MarkdownText.Block])? {
        let figure = MarkdownText.Block.answerImage(artifact: image, caption: "展示的图片")
        var firstText: (part: Int, blocks: [MarkdownText.Block])?
        for (index, part) in message.parts.enumerated() {
            guard case let .text(text) = part else { continue }
            var blocks = MarkdownText.blocks(MarkdownText.normalizeAnswerLineEndings(text))
            if let paragraph = blocks.firstIndex(where: \.isProse) {
                blocks.insert(figure, at: paragraph + 1)
                return (index, blocks)
            }
            if firstText == nil, !blocks.isEmpty {
                firstText = (index, [figure] + blocks)
            }
        }
        return firstText
    }

    private static func isAnswerPart(_ part: ContentPart) -> Bool {
        switch part {
        case let .text(text): !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .image: true
        case let .artifact(artifact): !artifact.modelOnly
        default: false
        }
    }

    /// The model can deliver its answer while closing a task, then send a short
    /// tool-free recap. Keep both bodies without exposing earlier progress or
    /// changing which terminal answers the server explicitly recorded.
    private static func preserveClosingTaskAnswers(
        messages: [Message], processes: inout [String: Set<String>],
    ) {
        guard !processes.isEmpty else { return }
        for (index, message) in messages.enumerated() {
            guard message.role == .assistant, let run = message.metadata?["run_id"],
                  let finals = processes[run], finals.contains(message.id)
            else { continue }
            var answerIds: [String] = []
            var succeeded: Set<String> = []
            closing: for previous in messages[..<index].reversed() {
                guard previous.role == .assistant, previous.metadata?["run_id"] == run,
                      !finals.contains(previous.id)
                else { break }
                var calls: [ContentPart.ToolCall] = []
                var resultOnly = true
                for part in previous.parts {
                    if case let .toolResult(result) = part {
                        guard result.status == "success", result.error == nil else { break closing }
                        succeeded.insert(result.callId)
                    } else {
                        resultOnly = false
                        if case let .toolCall(call) = part {
                            calls.append(call)
                        }
                    }
                }
                if resultOnly {
                    continue
                }
                // Only consecutive bookkeeping batches with successful results
                // before the recap qualify. Other work ends the answer suffix.
                guard !calls.isEmpty, Set(calls.map(\.id)) == succeeded,
                      calls.allSatisfy(isClosingTaskCall)
                else { break }
                succeeded.removeAll(keepingCapacity: true)
                if previous.parts.contains(where: isAnswerPart) {
                    answerIds.append(previous.id)
                }
            }
            if !answerIds.isEmpty {
                processes[run]?.formUnion(answerIds)
            }
        }
    }

    private static func isClosingTaskCall(_ call: ContentPart.ToolCall) -> Bool {
        guard call.name == "update_task", let arguments = call.arguments else { return false }
        switch arguments["action"]?.stringValue {
        case "plan":
            guard case let .array(items)? = arguments["plan"], !items.isEmpty else { return false }
            return items.allSatisfy { $0["status"]?.stringValue == "completed" }
        case "goal":
            return arguments["status"]?.stringValue == "complete"
        default:
            return false
        }
    }

    /// Folding needs exactly one known, terminal, same-run result per call.
    /// Failures/cancellations remain navigable in the process summary.
    private static func toolsAreComplete(
        messages: [Message], results: [String: [ContentPart.ToolResult]],
    ) -> Bool {
        var callIds: Set<String> = []
        for message in messages {
            for part in message.parts {
                if case let .toolCall(call) = part {
                    guard !call.id.isEmpty, callIds.insert(call.id).inserted,
                          let matches = results[call.id], matches.count == 1,
                          ["success", "error", "timeout", "cancelled", "canceled"].contains(matches[0].status)
                    else { return false }
                }
            }
        }
        return results.count == callIds.count // Reject orphaned results, too.
    }

    /// A bounded, lossless projection within one source message. Row identity,
    /// run boundaries, action bars and interrupted markers remain untouched.
    static func groupReadOnlyTools(_ items: [Item]) -> [Item] {
        var projected: [Item] = []
        var pending: [ToolRenderModel] = []
        func flush() {
            if pending.count >= 2 {
                projected.append(.toolGroup(ToolGroupModel(tools: pending)))
            } else if let tool = pending.first {
                projected.append(.tool(tool))
            }
            pending.removeAll(keepingCapacity: true)
        }
        for item in items {
            if case let .tool(tool) = item, tool.canGroupReadOnlySuccess {
                pending.append(tool)
                if pending.count == 8 {
                    flush()
                }
            } else {
                flush()
                projected.append(item)
            }
        }
        flush()
        return projected
    }

    /// Flattens an assistant message's parts into render items, folding
    /// each tool_call together with the tool_result that shares its
    /// call_id (WebUI buildFromSnapshot: results only PATCH the block
    /// created for the call — they never create a block of their own).
    private static func assistantItems(
        of message: Message,
        toolResults: [String: ContentPart.ToolResult],
        fallbackToolResults: [String: ContentPart.ToolResult],
        approvalsByTool: [ToolApprovalKey: ToolApprovals],
        groupTools: Bool,
        answerBlocks: [Int: [MarkdownText.Block]],
        selectedImageIDs: Set<String>,
    ) -> [Item] {
        /// The verified Markdown block owns this image for the whole run. An
        /// untyped copy could also render as an image after fetching its MIME type.
        func isSelectedImage(_ artifact: ContentPart.Artifact) -> Bool {
            selectedImageIDs.contains(artifact.id)
                && (artifact.mediaType == nil || artifact.mediaType?.hasPrefix("image/") == true)
        }
        var items: [Item] = []
        var pendingTools: [Item] = []
        func flushTools() {
            items.append(contentsOf: groupTools
                ? groupReadOnlyTools(pendingTools) : pendingTools)
            pendingTools.removeAll(keepingCapacity: true)
        }
        for (index, part) in message.parts.enumerated() {
            // Even invisible text and model-only media are source boundaries.
            switch part {
            case .toolCall, .toolResult: break
            default: flushTools()
            }
            switch part {
            case let .text(text):
                if let blocks = answerBlocks[index] {
                    items.append(.answerMarkdown(blocks))
                } else if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    items.append(.markdown(text))
                }
            case let .reasoning(reasoning):
                items.append(.reasoning(reasoning))
            case let .toolCall(call):
                var tool = ToolRenderModel(
                    item: ToolBlockItem(call: call, result: toolResults[call.id] ?? fallbackToolResults[call.id]),
                )
                let key = ToolApprovalKey(callId: call.id, runId: message.metadata?["run_id"])
                if let approvals = approvalsByTool[key] {
                    tool.approvals = approvals
                }
                if !selectedImageIDs.isEmpty {
                    tool.artifacts.removeAll(where: isSelectedImage)
                }
                pendingTools.append(.tool(tool))
            case .toolResult:
                // Consumed by the pairing map; an orphaned result (no
                // call anywhere) is dropped, exactly like the WebUI.
                break
            case let .image(image):
                items.append(.image(image))
            case let .artifact(artifact):
                // WebUI transcript.ts: model_only artifacts (view_image)
                // skip the display channel entirely.
                if !artifact.modelOnly, !isSelectedImage(artifact) {
                    items.append(.artifact(artifact))
                }
            case .unknown:
                break
            }
        }
        flushTools()
        return items
    }
}

/// Immutable group payload; summaries are derived once, not per streaming frame.
struct ToolGroupModel: Equatable, Identifiable {
    let tools: [ToolRenderModel]
    let verbs: [String]
    let combinedDurationMs: Int64?
    /// Compact basename/target summary shown on the collapsed exploration row.
    let targetPreview: String?

    var id: String {
        "tool-group-\(tools[0].callId!)"
    }

    func containsTool(callId: String?) -> Bool {
        guard let callId else { return false }
        return tools.contains { $0.callId == callId }
    }

    init(tools: [ToolRenderModel]) {
        precondition((2 ... 8).contains(tools.count) && tools.allSatisfy(\.canGroupReadOnlySuccess))
        self.tools = tools
        var seen: Set<String> = []
        verbs = tools.map { ToolMeta.verb(for: $0.name) }.filter { seen.insert($0).inserted }
        var seenTargets: Set<String> = []
        var compactTargets: [String] = []
        for tool in tools {
            guard let raw = tool.target?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { continue }
            let short: String = if raw.contains("/") {
                (raw as NSString).lastPathComponent
            } else {
                raw
            }
            if !short.isEmpty, seenTargets.insert(short).inserted {
                compactTargets.append(short)
            }
        }
        if compactTargets.isEmpty {
            targetPreview = nil
        } else if compactTargets.count <= 3 {
            targetPreview = compactTargets.joined(separator: "、")
        } else {
            targetPreview = compactTargets.prefix(2).joined(separator: "、") + " 等 \(compactTargets.count) 处"
        }
        var total: Int64 = 0
        var complete = true
        for tool in tools {
            guard let duration = tool.durationMs else { complete = false; break }
            let sum = total.addingReportingOverflow(duration)
            guard !sum.overflow else { complete = false; break }
            total = sum.partialValue
        }
        combinedDurationMs = complete ? total : nil
    }
}

// MARK: - Message helpers

/// A tool call merged with its result (same call_id) — the WebUI's
/// single .block-tool per invocation.
struct ToolBlockItem {
    let call: ContentPart.ToolCall?
    let result: ContentPart.ToolResult?

    var name: String {
        call?.name ?? "tool"
    }
}

extension Message {
    /// Text copied by the message action row (prose parts only).
    var copyText: String {
        parts.compactMap { part in
            if case let .text(text) = part {
                return text
            }
            return nil
        }.joined(separator: "\n\n")
    }
}

// MARK: - Tool render model (shared by history blocks and live draft)

/// Normalized tool-card render data — the former ToolBlock.Model, moved
/// out of the view so the expensive derivation (excerpting, image/
/// artifact extraction, the LCS diff) happens in TranscriptModel.build
/// instead of on every view-body evaluation. Diff results are memoized
/// by content, so repeated snapshot rebuilds (every turn end) do not
/// re-run the DP.
struct ToolRenderModel: Equatable, Sendable {
    var name = "tool"
    var callId: String?
    var target: String?
    /// Untruncated workspace-relative file path for Explorer jump buttons (nil for
    /// absolute/outside-workspace paths, truncated targets, or non-file tools).
    var workspaceRelativePath: String?
    var status = Status.pending
    var durationMs: Int64?
    private(set) var errorCode: String?
    var errorMessage: String?
    /// Display excerpt: 600 chars + "\n…" for history; the live
    /// preview arrives pre-bounded from tool.completed.
    var output: String?
    /// Copy source (WebUI getFullText); the live path only has the
    /// bounded preview.
    var fullOutput: String?
    var diff: String?
    var images: [ContentPart.ImageContent] = []
    var artifacts: [ContentPart.Artifact] = []
    /// Text attachments already represented by this command's output disclosure.
    var outputAttachments: [OutputAttachment] = []
    var commandOutputTruncated = false
    var commandOutputFormatted = false
    var commandExitCode: Int?
    var commandFailed = false
    var approvals = ToolApprovals()
    /// Do not inherit the renderer's lenient status aliases or filtered media.
    /// Only an explicit historical success with no raw rich result is eligible.
    private var explicitPlainSuccess = false
    private static let readOnlyNames: Set<String> = [
        "read_file", "list_dir", "glob", "grep", "search", "search_text",
        "web_fetch", "web_search", "kb_search", "kb_read", "read_skill",
    ]

    /// Read-only exploration tools with no pending approval, failure, media, or diff
    /// render as lightweight single-line timeline rows instead of heavy boxed cards.
    var isCompactReadOnly: Bool {
        Self.readOnlyNames.contains(name)
            && approvals.pending.isEmpty
            && !needsAttention
            && displayStatus != .running
            && images.isEmpty
            && artifacts.isEmpty
            && (diff?.isEmpty ?? true)
    }

    var isCommandTool: Bool {
        name == "run_cmd" || name == "exec_session"
    }

    var isFileEditTool: Bool {
        ["edit", "write", "apply_patch", "multi_edit", "MultiEdit", "write_file"].contains(name)
    }

    var isFileReadTool: Bool {
        name == "read_file"
    }

    var diffLineCounts: (added: Int, removed: Int)? {
        guard let diff, !diff.isEmpty else { return nil }
        let parsed = DiffParseCache.parse(diff)
        var added = 0
        var removed = 0
        for line in parsed.lines {
            switch line.kind {
            case .add: added += 1
            case .del: removed += 1
            default: break
            }
        }
        return (added, removed)
    }

    /// Unsupported/oversized/absent diffs still offer source review on success.
    var needsReview: Bool {
        displayStatus == .success
            && (diff != nil || ["write", "edit", "apply_patch", "multi_edit", "MultiEdit", "write_file"].contains(name))
    }

    /// Automatic command logs stay in process. A clipped live JSON preview
    /// cannot identify its stream refs, so defer ambiguous text-only artifacts
    /// until the authoritative snapshot arrives without altering the source.
    var deliveryArtifacts: [ContentPart.Artifact] {
        if name == "run_cmd", !commandOutputFormatted {
            return artifacts.filter { $0.mediaType != nil && $0.mediaType != "text/plain" }
        }
        return artifacts
    }

    func hasDelivery(showsReview: Bool) -> Bool {
        !images.isEmpty || !deliveryArtifacts.isEmpty || (showsReview && needsReview)
    }

    var displayStatus: Status {
        let denied = approvals.pending.isEmpty && approvals.results.last?.decision == "deny"
        if status == .failed {
            switch errorCode {
            case "permission_denied": return denied ? .approvalDenied : .permissionBlocked
            case "prepare_failed": return .preparationFailed
            // Older servers may have a receipt but no completion error code.
            // A command result still takes precedence over that fallback.
            case nil where denied && !commandOutputFormatted: return .approvalDenied
            default: break
            }
        } else if status == .pending, denied {
            // The verdict can arrive before tool.completed.
            return .approvalDenied
        }
        if status == .success, commandFailed || errorMessage?.isEmpty == false {
            return .failed
        }
        return status
    }

    var needsAttention: Bool {
        displayStatus.issueTitle != nil
    }

    var processSummaryEntry: ProcessSummary.Tool? {
        guard let callId, !callId.isEmpty else { return nil }
        // A prior receipt can coexist with a new waiter during reconciliation.
        let status = requiresFullToolBlock ? Status.pending : displayStatus
        return .init(id: callId, name: name, target: target, status: status)
    }

    var executionDurationMs: Int64? {
        switch displayStatus {
        case .preparationFailed, .approvalDenied, .permissionBlocked: nil
        default: durationMs
        }
    }

    var distinctOutput: String? {
        // Older brokers can send the same diagnostic both as an error and as
        // the preview. Keep it copyable under details, without an extra row.
        if let errorMessage, let fullOutput, outputAttachments.isEmpty,
           errorMessage.trimmingCharacters(in: .whitespacesAndNewlines)
           == fullOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        {
            return nil
        }
        return output
    }

    var requiresFullToolBlock: Bool {
        !approvals.pending.isEmpty
    }

    var isVisibleDuringWork: Bool {
        requiresFullToolBlock || hasDelivery(showsReview: false)
    }

    var canGroupReadOnlySuccess: Bool {
        approvals.isEmpty && explicitPlainSuccess && Self.readOnlyNames.contains(name)
            && callId?.isEmpty == false && status == .success && errorMessage == nil
            && images.isEmpty && artifacts.isEmpty && outputAttachments.isEmpty && diff == nil
    }

    struct OutputAttachment: Equatable, Sendable {
        let name: String
        let artifact: ContentPart.Artifact
    }

    enum Status: Hashable, Sendable {
        case pending, running, awaitingResult, success, failed, preparationFailed, approvalDenied, permissionBlocked, cancelled, unknown

        var issueTitle: String? {
            switch self {
            case .failed: "执行失败"
            case .preparationFailed: "准备失败"
            case .approvalDenied: "审批拒绝"
            case .permissionBlocked: "权限阻止"
            case .cancelled: "取消"
            case .unknown: "结果未知"
            default: nil
            }
        }

        var isTerminal: Bool {
            self == .success || issueTitle != nil
        }
    }

    /// Finalized history block (snapshot rebuild).
    init(item: ToolBlockItem) {
        name = item.name
        callId = item.call?.id ?? item.result?.callId
        if let result = item.result {
            switch result.status {
            case "success", "ok", "done": status = result.error == nil ? .success : .failed
            case "cancelled", "canceled": status = .cancelled
            case "error", "timeout", "failed": status = .failed
            default: status = .unknown
            }
            errorCode = result.error?.code
            errorMessage = result.error?.message
            // WebUI histCompletion: duration = finished_at − started_at.
            durationMs = result.durationMs
        }
        target = Self.displayTarget(of: item)
        workspaceRelativePath = Self.sanitizedWorkspacePath(
            item.call?.arguments?["path"]?.stringValue ?? item.call?.arguments?["file_path"]?.stringValue,
        )
        if let full = Self.fullOutputText(of: item) {
            fullOutput = full
            // Display excerpt (WebUI histCompletion: 600 chars + "\n…").
            output = full.count > 600 ? String(full.prefix(600)) + "\n…" : full
        }
        images = Self.resultImages(of: item)
        artifacts = Self.resultArtifacts(of: item)
        // Command stream refs must be extracted before inline media suppresses
        // the remaining visual artifacts. Both paths reuse the original refs.
        mergeCommandOutput()
        if !images.isEmpty {
            artifacts.removeAll()
        }
        diff = Self.diffText(of: item)
        explicitPlainSuccess = item.result?.status == "success" && item.result?.error == nil
            && !(item.result?.content ?? []).contains { part in
                switch part {
                case .image, .artifact: true
                default: false
                }
            }
    }

    /// Live draft-turn block: the event stream's ToolCallState —
    /// server-provided target/diff, tool.completed's bounded preview in
    /// the same output disclosure history uses, and the completion's
    /// display-bound artifact refs.
    init(live state: ToolCallState) {
        name = state.name
        callId = state.id
        target = state.target
        workspaceRelativePath = Self.sanitizedWorkspacePath(state.target)
        switch state.status {
        case .prepared, .scheduled: status = .pending
        case .running: status = .running
        case .awaitingResult: status = .awaitingResult
        case .success: status = .success
        case .error, .timeout: status = .failed
        case .cancelled: status = .cancelled
        case .unknown: status = .unknown
        }
        durationMs = state.durationMs
        errorCode = state.errorCode
        errorMessage = state.errorMessage
        if let preview = state.preview, !preview.isEmpty {
            output = preview
            fullOutput = preview
        }
        diff = state.diff
        artifacts = state.artifacts
        mergeCommandOutput()
    }

    /// Parse only complete run_cmd JSON. A live preview may contain a truncated
    /// JSON prefix; leave both it and its attachments untouched in that case.
    private mutating func mergeCommandOutput() {
        guard name == "run_cmd", let fullOutput,
              let data = fullOutput.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stdout = json["stdout"] as? String,
              let stderr = json["stderr"] as? String
        else { return }

        // Localize the preview without changing the clipboard representation.
        var lines: [(display: String, clipboard: String)] = []
        for (name, body) in [("stdout", stdout), ("stderr", stderr)] {
            let clipped = json["\(name)_preview_truncated"] as? Bool == true
            if !body.isEmpty {
                if clipped {
                    lines.append(("\(name)（预览已截断）:\n\(body)", "\(name) (preview truncated):\n\(body)"))
                } else {
                    let stream = "\(name):\n\(body)"
                    lines.append((stream, stream))
                }
            }
            if let ref = json["\(name)_artifact"] as? [String: Any],
               let id = ref["id"] as? String,
               ref["media_type"] == nil || ref["media_type"] as? String == "text/plain",
               let index = artifacts.firstIndex(where: { $0.id == id && ($0.mediaType == nil || $0.mediaType == "text/plain") })
            {
                outputAttachments.append(OutputAttachment(name: name, artifact: artifacts.remove(at: index)))
            }
        }
        var status: [(display: String, clipboard: String)] = []
        if let exitCode = json["exit_code"] as? Int {
            commandExitCode = exitCode
            commandFailed = exitCode != 0
            status.append(("退出码：\(exitCode)", "exit code: \(exitCode)"))
        }
        if let signal = json["signal"] as? String, !signal.isEmpty {
            commandFailed = true
            status.append(("信号：\(signal)", "signal: \(signal)"))
        }
        if json["timed_out"] as? Bool == true {
            commandFailed = true
            status.append(("已超时", "timed out"))
        }
        if json["cancelled"] as? Bool == true {
            commandFailed = true
            status.append(("已取消", "cancelled"))
        }
        if !status.isEmpty {
            lines.append((status.map(\.display).joined(separator: " · "), status.map(\.clipboard).joined(separator: " · ")))
        }
        if let note = json["note"] as? String, !note.isEmpty {
            lines.append(("备注：\(note)", "note: \(note)"))
        }
        commandOutputFormatted = true
        let rendered = lines.isEmpty ? "（无 stdout/stderr 输出）" : lines.map(\.display).joined(separator: "\n\n")
        let excerptTruncated = rendered.count > 600
        commandOutputTruncated = excerptTruncated || json["truncated"] as? Bool == true ||
            json["stdout_preview_truncated"] as? Bool == true ||
            json["stderr_preview_truncated"] as? Bool == true
        output = excerptTruncated ? String(rendered.prefix(600)) + "\n…" : rendered
        self.fullOutput = lines.isEmpty ? "(no stdout/stderr)" : lines.map(\.clipboard).joined(separator: "\n\n")
    }

    // MARK: Derivation (snapshot history)

    /// Base64 image parts inside the tool result's content.
    private static func resultImages(of item: ToolBlockItem) -> [ContentPart.ImageContent] {
        guard let content = item.result?.content else { return [] }
        return content.compactMap { part in
            if case let .image(image) = part {
                return image
            }
            return nil
        }
    }

    /// Collect display-bound refs before command stream extraction; inline
    /// image precedence applies only to the remaining visual artifacts.
    /// model_only artifacts never enter either display channel.
    private static func resultArtifacts(of item: ToolBlockItem) -> [ContentPart.Artifact] {
        guard let content = item.result?.content else { return [] }
        return content.compactMap { part in
            if case let .artifact(artifact) = part, !artifact.modelOnly {
                return artifact
            }
            return nil
        }
    }

    /// Full output text: the result's text parts joined, falling back
    /// to the call's arguments while the call is still running.
    private static func fullOutputText(of item: ToolBlockItem) -> String? {
        if let content = item.result?.content {
            let text = content.compactMap { part -> String? in
                if case let .text(text) = part {
                    return text
                }
                return nil
            }.joined(separator: "\n")
            if !text.isEmpty {
                return text
            }
        }
        if item.result == nil, let args = item.call?.arguments?.prettyPrinted, !args.isEmpty {
            return args
        }
        return nil
    }

    private static func sanitizedWorkspacePath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while path.hasPrefix("./") {
            path = String(path.dropFirst(2))
        }
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.hasPrefix("~"),
              !path.hasSuffix("…"),
              !path.contains("\n"),
              !path.split(separator: "/").contains("..")
        else { return nil }
        return path
    }

    /// Header target: the canonical file path / command from the args.
    private static func displayTarget(of item: ToolBlockItem) -> String? {
        guard let args = item.call?.arguments else { return nil }
        for key in ["path", "file_path", "cmd", "command", "pattern", "query", "goal", "task"] {
            if let value = args[key]?.stringValue, !value.isEmpty {
                return value.count > 120 ? String(value.prefix(120)) + "…" : value
            }
        }
        return nil
    }

    /// Snapshot rebuilds carry no diff; recompute one from edit/write
    /// args — one-to-one with the WebUI's diffForToolCall (diff.ts):
    /// write = pure addition; edit = two-sided LCS (400-line cap per
    /// side), and the `+++ b/{path}` header feeds the DiffView's file
    /// label and highlight language. Memoized by content: a session
    /// re-renders its whole history on every turn end, but an edit's
    /// diff never changes once the call is finalized.
    private static func diffText(of item: ToolBlockItem) -> String? {
        guard let name = item.call?.name, let args = item.call?.arguments else { return nil }
        let oldText: String
        let newText: String
        switch name {
        case "edit":
            guard let newString = args["new_string"]?.stringValue else { return nil }
            oldText = args["old_string"]?.stringValue ?? ""
            newText = newString
        case "write":
            guard let content = args["content"]?.stringValue else { return nil }
            oldText = ""
            newText = content
        default:
            return nil
        }
        let path = args["path"]?.stringValue ?? args["file_path"]?.stringValue
        return ToolDiffCache.diff(oldText: oldText, newText: newText, path: path)
    }
}

// MARK: - Diff computation (diff.ts parity) + memoization

/// Memoizes rendered unified diffs by (old, new, path) content. The
/// LCS DP is the transcript's single most expensive pure computation
/// (up to 400x400 cells per edit call) and its inputs are immutable
/// once the call is finalized — a perfect cache.
enum ToolDiffCache {
    private static let cache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 200
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    /// Returns the display diff (WebUI diffForToolCall), or nil when
    /// old == new. `path` supplies the `+++ b/{path}` header.
    static func diff(oldText: String, newText: String, path: String?) -> String? {
        guard oldText != newText else { return nil }
        let key = "\(oldText)\u{1}\(newText)\u{1}\(path ?? "")" as NSString
        if let cached = cache.object(forKey: key) {
            return cached as String
        }
        var text = diffTexts(oldText, newText)
        if !text.isEmpty, let path, !path.isEmpty {
            text = "+++ b/\(path)\n" + text
        }
        // The key retains both inputs; charge it as well as the result.
        let cost = key.length * 2 + (text as NSString).length * 2
        if cost <= 32 * 1024 * 1024 {
            cache.setObject(text as NSString, forKey: key, cost: cost)
        }
        return text.isEmpty ? nil : text
    }

    /// diff.ts DIFF_MAX_INPUT_LINES.
    private static let diffMaxInputLines = 400

    private static func splitDiffLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var text = text
        if text.hasSuffix("\n") {
            text.removeLast()
        }
        return text.components(separatedBy: "\n")
    }

    private struct DiffOp {
        enum Kind { case ctx, del, add }
        let kind: Kind
        let line: String
    }

    /// Line-level LCS diff — the same DP and backtrack direction as
    /// diff.ts (del wins ties), so both clients render identical hunks.
    private static func lcsDiff(_ oldLines: [String], _ newLines: [String]) -> [DiffOp] {
        let n = oldLines.count
        let m = newLines.count
        var dp = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        if n > 0, m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    dp[i][j] = oldLines[i] == newLines[j]
                        ? dp[i + 1][j + 1] + 1
                        : max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }
        var ops: [DiffOp] = []
        var i = 0
        var j = 0
        while i < n, j < m {
            if oldLines[i] == newLines[j] {
                ops.append(DiffOp(kind: .ctx, line: oldLines[i]))
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                ops.append(DiffOp(kind: .del, line: oldLines[i]))
                i += 1
            } else {
                ops.append(DiffOp(kind: .add, line: newLines[j]))
                j += 1
            }
        }
        while i < n {
            ops.append(DiffOp(kind: .del, line: oldLines[i]))
            i += 1
        }
        while j < m {
            ops.append(DiffOp(kind: .add, line: newLines[j]))
            j += 1
        }
        return ops
    }

    /// diff.ts diffTexts: changed lines keep 1 line of context above
    /// and below; unchanged runs collapse into "...".
    private static func diffTexts(_ oldText: String, _ newText: String) -> String {
        if oldText == newText {
            return ""
        }
        let ops: [DiffOp] = if oldText.isEmpty || newText.isEmpty {
            splitDiffLines(oldText).map { DiffOp(kind: .del, line: $0) }
                + splitDiffLines(newText).map { DiffOp(kind: .add, line: $0) }
        } else {
            lcsDiff(
                Array(splitDiffLines(oldText).prefix(diffMaxInputLines)),
                Array(splitDiffLines(newText).prefix(diffMaxInputLines)),
            )
        }
        var show = [Bool](repeating: false, count: ops.count)
        for (index, op) in ops.enumerated() where op.kind != .ctx {
            show[index] = true
            if index > 0 {
                show[index - 1] = true
            }
            if index + 1 < ops.count {
                show[index + 1] = true
            }
        }
        var out: [String] = []
        var skipped = false
        for (index, op) in ops.enumerated() {
            guard show[index] else {
                skipped = true
                continue
            }
            if skipped, !out.isEmpty {
                out.append("...")
            }
            skipped = false
            let prefix = switch op.kind {
            case .ctx: "  "
            case .del: "- "
            case .add: "+ "
            }
            out.append(prefix + op.line)
        }
        return out.joined(separator: "\n")
    }
}

// MARK: - Parsed unified diff (DiffView input)

/// diff.ts parseDiff: the `+++ b/…` header supplies the file label;
/// unmatched lines degrade to context (lenient, same as the WebUI).
struct ParsedDiff {
    enum Kind { case hunk, add, del, ctx, omitted }

    struct Line {
        let kind: Kind
        let sign: String
        let text: String
    }

    var file = ""
    var lines: [Line] = []
    var adds = 0
    var dels = 0
}

func parseDiff(_ diffText: String) -> ParsedDiff {
    var out = ParsedDiff()
    var sawContent = false
    for raw in diffText.components(separatedBy: "\n") {
        if raw.hasPrefix("+++ ") {
            var file = String(raw.dropFirst(4))
            if file.hasPrefix("b/") {
                file.removeFirst(2)
            }
            out.file = file
            continue
        }
        if raw.hasPrefix("--- ") || raw.hasPrefix("diff ") || raw.hasPrefix("index ") {
            continue
        }
        if raw.hasPrefix("@@") {
            out.lines.append(ParsedDiff.Line(kind: .hunk, sign: "", text: raw))
            sawContent = true
            continue
        }
        var kind: ParsedDiff.Kind = .ctx
        var sign = " "
        var text = raw
        if raw == "..." {
            // The compact edit preview emits a bare omission marker. A real
            // context line containing dots has the diff's leading space.
            kind = .omitted
        } else if raw.hasPrefix("+") {
            kind = .add
            sign = "+"
            text = String(raw.dropFirst())
            out.adds += 1
        } else if raw.hasPrefix("-") {
            kind = .del
            sign = "−"
            text = String(raw.dropFirst())
            out.dels += 1
        } else if raw.hasPrefix(" ") {
            text = String(raw.dropFirst())
        } else if raw.isEmpty, !sawContent {
            continue
        }
        out.lines.append(ParsedDiff.Line(kind: kind, sign: sign, text: text))
        sawContent = true
    }
    return out
}

// MARK: - Diff parse cache

/// Memoizes ParsedDiff by source text: DiffView re-evaluates `parsed`
/// on every transcript frame while the diff string itself is stable.
enum DiffParseCache {
    private final class Box: NSObject {
        let value: ParsedDiff

        init(_ value: ParsedDiff) {
            self.value = value
        }
    }

    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 200
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    static func parse(_ text: String) -> ParsedDiff {
        let key = text as NSString
        if let cached = cache.object(forKey: key) {
            return cached.value
        }
        let parsed = parseDiff(text)
        // Parsed lines copy text out of the source; include both the
        // original diff key and all retained line strings in the cost.
        let cost = key.length * 2 + parsed.lines.reduce(0) { $0 + $1.text.utf16.count * 2 + 64 }
        if cost <= 32 * 1024 * 1024 {
            cache.setObject(Box(parsed), forKey: key, cost: cost)
        }
        return parsed
    }
}

// MARK: - Inline image decode cache

/// base64 → NSImage memoization for InlineImageView. Without it every
/// transcript re-evaluation (each streaming frame) re-decodes every
/// visible image — base64 decode + bitmap creation for what is often
/// a multi-MB PNG.
enum InlineImageCache {
    private static let byteLimit = 64 * 1024 * 1024
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 100
        cache.totalCostLimit = byteLimit
        return cache
    }()

    static func image(base64: String) -> NSImage? {
        // A cryptographic digest avoids retaining a second multi-MB copy
        // of the base64 payload as the cache key. Hashing is linear, but
        // hits still avoid base64 decoding and image construction.
        let key = SHA256.hash(data: Data(base64.utf8)).map { String(format: "%02x", $0) }
            .joined() as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard let data = Data(base64Encoded: base64), let image = NSImage(data: data) else {
            return nil
        }
        // AppKit may lazily decode image representations. Budget the
        // backing bitmap when known, not just the compressed PNG bytes.
        let bitmapBytes = image.representations.compactMap { $0 as? NSBitmapImageRep }
            .map { $0.bytesPerRow * $0.pixelsHigh }.max() ?? 0
        let cost = max(data.count, bitmapBytes)
        if cost <= byteLimit {
            cache.setObject(image, forKey: key, cost: cost)
        }
        return image
    }
}
