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

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Composer image attachments

struct ComposerImageAttachment: Identifiable, Sendable {
    let id = UUID()
    let name: String
    let image: PromptImage
    let thumbnail: CGImage
}

enum ComposerImageSource: Sendable {
    case file(URL)
    case clipboard(Data)

    static let maxAttachments = 5
    private static let maxSourceBytes = 20 * 1024 * 1024
    // Five base64-encoded attachments of this size leave room for the prompt within the 32 MiB body limit.
    private static let maxUploadBytes = 4 * 1024 * 1024
    private static let maxSourcePixels = 100_000_000

    var name: String {
        switch self {
        case let .file(url): url.lastPathComponent
        case .clipboard: "剪贴板图片"
        }
    }

    func load() throws -> ComposerImageAttachment {
        let data = try read()
        guard data.count <= Self.maxSourceBytes else { throw LoadError.sourceTooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let rawType = CGImageSourceGetType(source),
              let type = UTType(rawType as String), type.conforms(to: .image),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0
        else { throw LoadError.unreadable }
        guard width <= Self.maxSourcePixels / height else { throw LoadError.sourceTooLarge }

        // ImageIO applies EXIF orientation, strips source metadata on re-encode, and
        // avoids decoding full-sized bitmaps onto the main actor. Use a small separate preview.
        guard let preview = Self.thumbnail(source, longestEdge: 144) else { throw LoadError.unreadable }
        for edge in [1568, 1024, 768] {
            guard let bitmap = Self.thumbnail(source, longestEdge: edge) else { throw LoadError.unreadable }
            let hasAlpha = switch bitmap.alphaInfo {
            case .first, .last, .premultipliedFirst, .premultipliedLast: true
            default: false
            }
            let format: UTType = hasAlpha || type == .png ? .png : .jpeg
            let encoded = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(encoded, format.identifier as CFString, 1, nil) else {
                throw LoadError.unreadable
            }
            let options = [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary
            CGImageDestinationAddImage(destination, bitmap, format == .jpeg ? options : nil)
            guard CGImageDestinationFinalize(destination) else { throw LoadError.unreadable }
            if encoded.length <= Self.maxUploadBytes {
                let image = PromptImage(mediaType: format == .png ? "image/png" : "image/jpeg", data: encoded as Data)
                return ComposerImageAttachment(name: name, image: image, thumbnail: preview)
            }
        }
        throw LoadError.uploadTooLarge
    }

    private func read() throws -> Data {
        switch self {
        case let .file(url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else { throw LoadError.unreadable }
            if let size = values.fileSize, size > Self.maxSourceBytes {
                throw LoadError.sourceTooLarge
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            return try file.read(upToCount: Self.maxSourceBytes + 1) ?? Data()
        case let .clipboard(data):
            return data
        }
    }

    private static func thumbnail(_ source: CGImageSource, longestEdge: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longestEdge,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    private enum LoadError: LocalizedError {
        case unreadable, sourceTooLarge, uploadTooLarge

        var errorDescription: String? {
            switch self {
            case .unreadable: "无法读取或识别这张图片。"
            case .sourceTooLarge: "图片不能超过 20 MB 或 1 亿像素。"
            case .uploadTooLarge: "缩小后仍超出上传大小限制。"
            }
        }
    }
}

// MARK: - Draft turn (live streaming projection)

/// Live view of the in-flight turn, assembled from model/tool events.
/// Authoritative history always comes from the snapshot — the draft is an
/// overlay that is discarded on every reconcile (turn end, resync).
///
/// The draft keeps the full arrival order. The compact view projects only
/// user-facing text, tool deliverables, and actionable approval requests.
struct DraftTurn: Sendable {
    var turnIndex: Int?
    var requestId: String?
    var runId: String?

    init(turnIndex: Int? = nil, requestId: String? = nil, runId: String? = nil) {
        self.turnIndex = turnIndex
        self.requestId = requestId
        self.runId = runId
    }

    private(set) var segments: [DraftSegment] = []
    private(set) var toolModels: [String: ToolRenderModel] = [:]

    func visibleSegments(showingProcess: Bool) -> [DraftSegment] {
        segments.filter { segment in
            switch segment {
            case let .text(text): !text.text.isEmpty
            case let .reasoning(reasoning): showingProcess && !reasoning.text.isEmpty
            case let .tool(tool):
                showingProcess || toolModels[tool.id]?.isVisibleDuringWork == true
            }
        }
    }

    var processTools: [ProcessSummary.Tool] {
        segments.compactMap { segment in
            guard case let .tool(tool) = segment else { return nil }
            return toolModels[tool.id]?.processSummaryEntry
        }
    }

    /// Raw argument deltas not yet matched to a tool.prepared (keyed by
    /// the model's tool_index, which is only request-local).
    var pendingArgs: [Int: PendingToolArgs] = [:]

    struct PendingToolArgs: Sendable {
        var name: String?
        var toolId: String?
        var arguments = ""
        var materialized = false
    }

    /// The open (unsealed) reasoning/text segments — at most one each,
    /// sealed by response_completed, the next request, the tool phase,
    /// or a terminal event (WebUI finalizeReasoning/finalizeStream).
    private var liveReasoningId: UUID?
    private var liveTextId: UUID?

    var isEmpty: Bool {
        segments.allSatisfy { segment in
            switch segment {
            case let .reasoning(reasoning): reasoning.text.isEmpty
            case let .text(text): text.text.isEmpty
            case .tool: false
            }
        }
    }

    // MARK: Model stream

    /// model.request_started: a new request means the previous one
    /// completed without us seeing response_completed — seal whatever is
    /// still open (the cursor/pulse must not bleed across requests).
    mutating func beginRequest(_ requestId: String?) {
        sealText()
        sealReasoning()
        self.requestId = requestId
    }

    /// model.reasoning_delta (WebUI reasoningAppend): append to the open
    /// segment, opening a new one once the previous was sealed. Under
    /// interleaved protocols reasoning can arrive after body text has
    /// started — the new segment goes BEFORE the live text draft, never
    /// below it.
    mutating func appendReasoning(_ delta: String) {
        if liveReasoningId == nil {
            let reasoning = DraftReasoning()
            if let textId = liveTextId, let index = segmentIndex(of: textId) {
                segments.insert(.reasoning(reasoning), at: index)
            } else {
                segments.append(.reasoning(reasoning))
            }
            liveReasoningId = reasoning.id
        }
        guard let id = liveReasoningId, let index = segmentIndex(of: id),
              case var .reasoning(reasoning) = segments[index]
        else { return }
        reasoning.text += delta
        segments[index] = .reasoning(reasoning)
    }

    /// model.text_delta: body text starting seals thinking (tool-call
    /// responses may never carry response_completed — the WebUI seals on
    /// text_delta for the same reason).
    mutating func appendText(_ delta: String) {
        sealReasoning()
        if liveTextId == nil {
            let text = DraftText()
            segments.append(.text(text))
            liveTextId = text.id
        }
        guard let id = liveTextId, let index = segmentIndex(of: id),
              case var .text(text) = segments[index]
        else { return }
        text.text += delta
        segments[index] = .text(text)
    }

    /// model.response_completed (§5.4): the canonical text replaces the
    /// lossy delta draft wholesale; without one, the delta draft stands.
    /// Either way the request's open segments are sealed.
    mutating func completeResponse(canonicalText: String?) {
        if let canonical = canonicalText, !canonical.isEmpty {
            if let id = liveTextId, let index = segmentIndex(of: id),
               case var .text(existing) = segments[index]
            {
                // Mutate the existing DraftText in place so its UUID (and SwiftUI
                // MarkdownText subtree identity / selection / scroll state) survives.
                existing.text = canonical
                existing.live = false
                segments[index] = .text(existing)
            } else {
                var text = DraftText()
                text.text = canonical
                text.live = false
                segments.append(.text(text))
            }
            liveTextId = nil
        } else {
            sealText()
        }
        sealReasoning()
    }

    /// Terminal failure/cancel paths: seal both — no live flicker may
    /// survive (WebUI sweepLiveReasoning).
    mutating func sealAll() {
        sealText()
        sealReasoning()
    }

    /// Seals the open reasoning segment: clears the live flag and stamps
    /// the thinking span (first delta → now; the event envelope's `time`
    /// is not decoded, and local receipt time is close enough).
    mutating func sealReasoning() {
        guard let id = liveReasoningId else { return }
        liveReasoningId = nil
        guard let index = segmentIndex(of: id),
              case var .reasoning(reasoning) = segments[index]
        else { return }
        reasoning.live = false
        reasoning.durationMs = Int64(Date().timeIntervalSince(reasoning.startedAt) * 1000)
        segments[index] = .reasoning(reasoning)
    }

    /// Seals the open text segment (WebUI finalizeStream): an empty
    /// draft is dropped entirely.
    mutating func sealText() {
        guard let id = liveTextId else { return }
        liveTextId = nil
        guard let index = segmentIndex(of: id),
              case var .text(text) = segments[index]
        else { return }
        text.live = false
        if text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            segments.remove(at: index)
        } else {
            segments[index] = .text(text)
        }
    }

    // MARK: Tools

    /// tool.prepared: materialize (or update) the call's card in arrival
    /// order.
    mutating func upsertTool(_ tool: ToolCallState) {
        if let index = toolIndex(of: tool.id) {
            if case let .tool(previous) = segments[index], previous == tool {
                return
            }
            segments[index] = .tool(tool)
        } else {
            segments.append(.tool(tool))
        }
        var model = ToolRenderModel(live: tool)
        if let approvals = toolModels[tool.id]?.approvals {
            model.approvals = approvals
        }
        toolModels[tool.id] = model
    }

    mutating func setApprovals(_ approvals: [String: ToolApprovals]) {
        for id in toolModels.keys {
            let next = approvals[id] ?? .init()
            if toolModels[id]?.approvals != next {
                toolModels[id]?.approvals = next
            }
        }
    }

    func tool(callId: String) -> ToolCallState? {
        guard let index = toolIndex(of: callId),
              case let .tool(tool) = segments[index]
        else { return nil }
        return tool
    }

    mutating func updateTool(callId: String, name: String, mutate: (inout ToolCallState) -> Void) {
        var tool = tool(callId: callId) ?? ToolCallState(id: callId, name: name)
        mutate(&tool)
        upsertTool(tool)
    }

    private func segmentIndex(of id: UUID) -> Int? {
        segments.firstIndex { segment in
            switch segment {
            case let .reasoning(reasoning): reasoning.id == id
            case let .text(text): text.id == id
            case .tool: false
            }
        }
    }

    private func toolIndex(of callId: String) -> Int? {
        segments.firstIndex { segment in
            if case let .tool(tool) = segment {
                return tool.id == callId
            }
            return false
        }
    }
}

/// One render unit of the live draft (WebUI BlockModel).
enum DraftSegment: Identifiable, Sendable {
    case reasoning(DraftReasoning)
    case text(DraftText)
    case tool(ToolCallState)

    var id: String {
        switch self {
        case let .reasoning(reasoning): "reasoning-\(reasoning.id.uuidString)"
        case let .text(text): "text-\(text.id.uuidString)"
        case let .tool(tool): "tool-\(tool.id)"
        }
    }
}

/// The optional reasoning disclosure uses the live flag and the duration
/// stamped at seal time. No reasoning excerpts are shown by default.
struct DraftReasoning: Identifiable, Sendable {
    let id = UUID()
    var text = ""
    var live = true
    var startedAt = Date()
    var durationMs: Int64?
}

/// Live text draft: `live` adds the streaming cursor.
struct DraftText: Identifiable, Sendable {
    let id = UUID()
    var text = ""
    var live = true
}

struct ToolCallState: Identifiable, Sendable, Equatable {
    /// call_id.
    let id: String
    var name: String
    var arguments = ""
    var risk: Int?
    var target: String?
    var diff: String?
    var status: Status = .prepared
    var durationMs: Int64?
    var preview: String?
    var errorCode: String?
    var errorMessage: String?
    var subagentTask: String?
    var subagentOutcome: String?
    /// Display-bound artifact refs carried by tool.completed (already
    /// filtered server-side: model_only / view_image never appears).
    var artifacts: [ContentPart.Artifact] = []

    enum Status: Sendable {
        case prepared, scheduled, running, awaitingResult, success, error, timeout, cancelled, unknown

        var isTerminal: Bool {
            switch self {
            case .prepared, .scheduled, .running, .awaitingResult: false
            case .success, .error, .timeout, .cancelled, .unknown: true
            }
        }
    }
}

// MARK: - Connection status

enum SessionConnection: Equatable, Sendable {
    case connecting
    case live
    /// Server is shutting down (server.draining) — do not reconnect.
    case drained
    case offline(attempt: Int)
}

/// The activity line describes observed runtime state, not model reasoning or
/// the durable tool-start audit records written ahead of a parallel batch.
enum LiveTurnActivity: Equatable {
    struct Execution: Equatable {
        let callId: String
        let name: String
        let target: String?
        let startedAt: Date
    }

    case synchronizing, disconnected, preparing, callingModel, compacting, coordinatingTools, working, stopping
    case reviewingPermissions
    case awaitingApproval(approvalId: String, target: String)
    case awaitingAnswer(questionId: String, text: String)
    case retrying(rateLimited: Bool, retryAt: Date?)
    case executing(Execution, additional: Int)
}

// MARK: - Question answers

struct QuestionAnswerDraft: Equatable {
    var selected: Set<String> = []
    var customText = ""
}

struct QuestionReceipt: Equatable, Identifiable, Sendable {
    let id: String
    let skipped: Bool
    /// Only this client knows the answer text; the broadcast reports whether it was skipped.
    let summary: String?
    let runId: String?
}

// MARK: - Session store

/// Per-session state machine: snapshot → SSE attach (after=event_seq) →
/// event projection, with the protocol's resync/reconnect semantics
/// (SERVE_DESIGN §5.4, mirroring webui/src/protocol/sse.ts).
@MainActor
@Observable
final class SessionStore {
    let sessionId: String
    /// Owning workspace (from the session summary), used by the workspace explorer.
    let workspaceId: String?
    private let api: APIClient
    private let eventFrames: @Sendable (String, UInt64) -> AsyncThrowingStream<SSEFrame, Error>

    private(set) var state: SessionState = .booting {
        didSet {
            if !applyingSnapshot, Self.isBusy(oldValue) != isBusy {
                rebuildTranscript()
            }
        }
    }

    var modelName: String {
        modelSettings.model.name
    }

    var providerName: String {
        modelSettings.model.provider
    }

    /// The override applied to the current model, not its effective default.
    var reasoningOverride: String? {
        modelSettings.override
    }

    var effectiveReasoningEffort: String? {
        modelSettings.effective
    }

    var reasoningOptions: MetaModels.ReasoningOptions? {
        modelSettings.model.reasoning
    }

    /// A saved override that will apply again on a compatible model.
    var reasoningFallbackFrom: String? {
        modelSettings.fallbackFrom
    }

    private(set) var changingModelSetting: ModelSettingChange?
    private var modelSettings = ModelSettings()
    /// REST can confirm a setting ahead of stream delivery without covering any intervening frames.
    private var modelSettingsSequence: UInt64 = 0
    private var modelSettingsRevision = 0
    /// Unlike loopEpoch, this stays valid across pause and reattach of the same broker.
    private var modelSettingsGeneration = 0
    /// Last confirmed mode for display; it can outlive its write eligibility.
    private(set) var approvalModeStatus: SessionApprovalModeResponse?
    private(set) var approvalModeNeedsRefresh = true
    private(set) var approvalModeLoadError: String?
    private(set) var changingApprovalMode = false
    /// Invalidates delayed responses and confirmation actions on reattach or resync.
    private(set) var approvalModeGeneration = 0
    private var approvalModeLoadTask: Task<Void, Never>?
    /// Shared catalog refreshed by SessionListStore after config changes.
    var modelCatalog: MetaModels?

    var modelRef: String {
        currentModelReference(provider: providerName, model: modelName, defaultRef: modelCatalog?.default)
    }

    var catalogModel: MetaModels.ModelInfo? {
        guard let models = modelCatalog?.models else { return nil }
        if !modelName.isEmpty, providerName.isEmpty {
            let matches = models.filter { $0.name == modelName }
            return matches.count == 1 ? matches.first : nil
        }
        let ref = modelRef
        return models.first { $0.id == ref }
    }

    var supportsImageInput: Bool {
        // A known catalog entry with no image modality is text-only. If a loaded
        // session's model is missing from the catalog, let the server validate it.
        catalogModel?.supportsImageInput ?? hasLoaded
    }

    private(set) var messages: [Message] = [] {
        didSet {
            if !applyingSnapshot {
                rebuildTranscript()
            }
        }
    }

    /// Per-turn file-change projection (snapshot.turn_summaries): each
    /// becomes the turn's closing review card (WebUI
    /// .block-turn-summary) mounted at its turn boundary.
    private(set) var turnSummaries: [TurnSummary] = [] {
        didSet {
            if !applyingSnapshot {
                rebuildTranscript()
            }
        }
    }

    /// Precomputed transcript render data (rows, merged tool blocks,
    /// diffs, action-row flags). Rebuilt for history, approvals, or
    /// a busy-state transition — never for streamed text deltas — so
    /// view-body evaluation is a pure lookup instead of three O(history) walks plus an LCS diff
    /// per edit call. (Previously these were ChatView computed
    /// properties re-derived on every streaming frame.)
    private(set) var transcript: TranscriptModel = .empty
    private(set) var turnClosures: [TurnClosure] = []
    private(set) var processState = TurnProcessState()
    private(set) var projectedRows: [TranscriptModel.Row] = []
    /// turn.started precedes the new run ID. Keep the inline row's identity
    /// through that handoff and while fetching the completed transcript.
    private(set) var currentProcessID: String?
    private var currentProcessPromptID: String?
    private var closingProcess: ClosingProcess?
    private var provisionalProcessExpansion: Bool?

    private struct ClosingProcess {
        let runId: String?
        let durationMs: Int64?
    }

    private(set) var activeRunId: String?
    /// turn.started names the preceding run, never the newly created one.
    private var previousStartRunId: String?
    private var finishedRuns: [String] = []
    /// Retain conflicting terminal evidence across snapshot refreshes.
    private var conflictingClosures: [TurnClosure] = []

    func setTranscriptFollowingBottom(_ following: Bool) {
        guard processState.followingBottom != following else { return }
        if processState.setFollowingBottom(following) {
            updateProjectedRows()
        }
    }

    func setTranscriptSelectingText(_ selecting: Bool) {
        guard processState.selectingText != selecting else { return }
        if processState.setSelectingText(selecting) {
            updateProjectedRows()
        }
    }

    func setProcessExpanded(runId: String, expanded: Bool) {
        processState.setExpanded(runId: runId, expanded: expanded)
        updateProjectedRows()
    }

    @discardableResult
    func revealTool(callId: String, runId: String? = nil) -> TranscriptModel.ToolLocation? {
        guard let location = transcript.toolLocation(callId: callId, runId: runId) else { return nil }
        if let run = location.processRunId {
            setProcessExpanded(runId: run, expanded: true)
        } else if location.isLiveProcess {
            setCurrentProcessExpanded(true)
        }
        return location
    }

    /// Batch canonical snapshots and turn-start render inputs into one build.
    private var applyingSnapshot = false
    /// Composer input, kept in the store so it survives session
    /// switches (SessionListStore keeps stores warm; the chat view
    /// itself is destroyed on every switch via .id(sessionId)).
    var composerDraft = ""
    private(set) var composerImages: [ComposerImageAttachment] = []
    private(set) var importingComposerImages = false
    private(set) var composerFocusRequest = UUID()
    /// The prompt POST can complete before the first turn reaches the stream or list.
    private var hasAcknowledgedPrompt = false
    /// Invalidates list results sampled before or during a share request.
    private(set) var publicLinkRevision = 0
    private var pendingShareRequests = 0
    private(set) var sendingPrompt = false
    /// One local send intent, independent of HTTP acknowledgement or stream replay.
    private(set) var promptSubmissionRevision = 0
    private(set) var requestingStop = false
    /// Retain the key only when the outcome is unknown and the exact request is retried.
    private var uncertainPrompt: (text: String, images: [PromptImage], key: String)?
    private(set) var draft: DraftTurn?
    /// The terminal event can arrive before the canonical history. Show its
    /// review after the retained draft until a snapshot replaces both.
    private(set) var closingReview: TurnSummary?
    private(set) var pendingApprovals: [ApprovalRequestedPayload] = []
    private(set) var pendingQuestions: [PendingRequest.Question] = []
    private var approvalResults: [ApprovalResolvedPayload] = []

    /// Retain an actionable tool shell if a snapshot/event omitted the call
    /// or the approval arrived before tool.prepared. Never render it twice.
    var unmatchedApprovalTools: [ToolRenderModel] {
        pendingApprovals.compactMap { request in
            guard transcript.pendingApprovalRows[request.approvalId] == nil,
                  draft?.toolModels[request.callId]?.approvals.pending.contains(request) != true
            else { return nil }
            var tool = ToolRenderModel(live: ToolCallState(
                id: request.callId, name: request.toolName, risk: request.risk, target: request.target,
            ))
            tool.approvals.pending = [request]
            return tool
        }
    }

    var pendingRequestCount: Int {
        pendingApprovals.count + pendingQuestions.count
    }

    private var livePhase: RunPhaseChangedPayload.RunPhase?
    private var liveRetry: LiveTurnActivity?
    private var executingTools: [LiveTurnActivity.Execution] = []

    var liveActivity: LiveTurnActivity? {
        guard isBusy else { return nil }
        if connection == .drained {
            return .disconnected
        }
        if connection != .live {
            return .synchronizing
        }
        if state == .cancelling {
            return .stopping
        }
        if let approval = pendingApprovals.first {
            return .awaitingApproval(approvalId: approval.approvalId, target: approval.target ?? approval.toolName)
        }
        if let question = pendingQuestions.first {
            return .awaitingAnswer(questionId: question.id, text: question.text)
        }
        if state == .awaitingApproval {
            // The phase covers both automatic review and the gap before a
            // human request arrives. Only an actual card needs user action.
            return .reviewingPermissions
        }
        if let liveRetry {
            return liveRetry
        }
        if let first = executingTools.first {
            return .executing(first, additional: executingTools.count - 1)
        }
        switch livePhase {
        case .preparing: return .preparing
        case .callingModel: return .callingModel
        case .compacting: return .compacting
        case .executingTools: return .coordinatingTools
        case .awaitingApproval, .unknown: return .working
        case nil: return .synchronizing // snapshots do not contain transient phase or worker state
        }
    }

    private var currentProcessRunId: String? {
        closingProcess?.runId ?? activeRunId
    }

    var showsLiveProcess: Bool {
        currentProcessRunId.map { processState.expandedRuns.contains($0) }
            ?? provisionalProcessExpansion ?? false
    }

    private var currentProcess: TranscriptModel.ProcessRowModel? {
        guard let currentProcessID, isBusy || closingProcess != nil else { return nil }
        return .init(id: currentProcessID, runId: currentProcessRunId, expanded: showsLiveProcess, isLive: true)
    }

    var closingProcessDurationMs: Int64? {
        closingProcess?.durationMs
    }

    var currentProcessSummary: ProcessSummary {
        ProcessSummary.merge(saved: transcript.currentProcessTools, draft: draft?.processTools ?? [],
                             durationMs: closingProcessDurationMs)
    }

    private static func provisionalProcessID() -> String {
        // A local key also survives a broker sequence reset without colliding
        // with the rows that this warm store already projected.
        "process-local-\(UUID().uuidString)"
    }

    func setCurrentProcessExpanded(_ expanded: Bool) {
        guard currentProcess != nil else { return }
        if let run = currentProcessRunId {
            setProcessExpanded(runId: run, expanded: expanded)
        } else {
            provisionalProcessExpansion = expanded
            updateProjectedRows()
        }
    }

    private func bindProcessRun(_ run: String) {
        if currentProcessID == nil {
            currentProcessID = processState.rowIDOverrides[run] ?? TranscriptModel.ProcessRowModel.id(for: run)
        }
        processState.observeRun(run, rowID: currentProcessID)
        if let expanded = provisionalProcessExpansion {
            processState.setExpanded(runId: run, expanded: expanded)
            provisionalProcessExpansion = nil
        }
    }

    private func resetCurrentProcess() {
        currentProcessID = nil
        currentProcessPromptID = nil
        closingProcess = nil
        provisionalProcessExpansion = nil
    }

    private func resetLiveActivity() {
        livePhase = nil
        liveRetry = nil
        executingTools.removeAll()
    }

    /// Question receipts are live-only; approvals live on their tool models.
    private(set) var questionReceipts: [QuestionReceipt] = []

    var visibleQuestionReceipts: [QuestionReceipt] {
        questionReceipts.filter { receipt in
            guard let runId = receipt.runId, transcript.processes[runId] != nil,
                  !processState.expandedRuns.contains(runId)
            else { return true }
            return receipt.skipped
        }
    }

    /// Keep the waiter visible but non-interactive until its canonical result.
    private var approvalSubmissions: [String: UUID] = [:]

    var resolvingApprovalIds: Set<String> {
        Set(approvalSubmissions.keys)
    }

    private(set) var questionDrafts: [String: QuestionAnswerDraft] = [:]
    private(set) var questionAnswerErrors: [String: String] = [:]
    private var questionSubmissions: [String: UUID] = [:]
    private var localAnswerSummaries: [String: String] = [:]
    private(set) var plan: PlanPayload?
    /// Distinguishes a newly created plan from a previous one with identical goals.
    private(set) var planIdentity = UUID()
    private(set) var usage: Usage?
    private(set) var occupancy: Int64?
    /// Effective context capacity, falling back to the declared context_window field.
    var contextWindow: Int? {
        window?.effective ?? modelSettings.model.contextWindow.flatMap { $0 > 0 ? $0 : nil }
    }

    var window: ContextWindow? {
        modelSettings.model.window
    }

    private(set) var turnCount = 0
    private(set) var turnId: String?
    private(set) var pendingPrompts: [QueuedPrompt] = []
    /// Independent of the stream cursor: a snapshot can already include
    /// a queue mutation that is still ahead of its transcript watermark.
    private var queueRevision: UInt64?
    /// A REST acknowledgement can precede the corresponding SSE mutation.
    private var acknowledgedQueueRevision: UInt64 = 0
    private(set) var withdrawingPrompts: Set<String> = []
    private(set) var notices: [String] = []
    private static let maxNotices = 10
    private(set) var lastError: String?
    enum TurnFeedback: Equatable {
        case cancelled
        case failed(String)
    }

    private(set) var turnFeedback: TurnFeedback?
    private var dismissedTurnFailure: String?
    private(set) var connection: SessionConnection = .connecting
    private(set) var hasLoaded = false

    /// Turn-activity hook (WebUI controller: submitPrompt, turn.finished
    /// and approval events all refresh the session list — the sidebar's
    /// derived title and status dots are fed by it). SessionListStore
    /// wires this when vending the store.
    var onTurnActivity: (@MainActor () -> Void)?
    /// File-activity hook (WebUI RightPanel gitStamp): tool.completed
    /// and turn.finished may have touched workspace files, so the
    /// workspace explorer revalidates git status + its expanded tree.
    /// Fired in bursts; the receiver is expected to coalesce.
    var onFileActivity: (@MainActor () -> Void)?
    /// Sub-agent sessions are read-only (WebUI hdr-readonly badge,
    /// sourced from snapshot.delegated); the title shows the parent id.
    private(set) var readOnly = false
    private(set) var readOnlyTitle = ""

    /// Global sequence cursor — the snapshot's event_seq stitched with
    /// every observed frame id (query `after=` wins over Last-Event-ID).
    private var cursor: UInt64 = 0
    /// A snapshot may commit only if no later request or SSE projection has overtaken it.
    private var snapshotRequest = 0
    private var snapshotCommit = 0
    private var projectionRevision = 0
    /// An invalid replay cursor (including a prior server instance) must be
    /// replaced by the next snapshot watermark, never merged with it.
    private var resetCursorOnSnapshot = false
    private var instance: String?
    private let watchdogTimeout: Duration
    private let watchdogPollInterval: Duration
    private var loopTask: Task<Void, Never>?
    private var stopped = false
    private var reconnectAttempt = 0
    private var loopEpoch = 0
    private var reconcileNeeded = true

    init(
        sessionId: String, workspaceId: String? = nil, api: APIClient,
        eventFrames: (@Sendable (String, UInt64) -> AsyncThrowingStream<SSEFrame, Error>)? = nil,
        watchdogTimeout: Duration = .seconds(45), watchdogPollInterval: Duration = .seconds(5),
    ) {
        precondition(watchdogTimeout > .zero && watchdogPollInterval > .zero)
        self.watchdogTimeout = watchdogTimeout
        self.watchdogPollInterval = watchdogPollInterval
        self.sessionId = sessionId
        self.workspaceId = workspaceId
        self.api = api
        let client = EventStreamClient(baseURL: api.baseURL, token: api.token)
        self.eventFrames = eventFrames ?? { sessionId, after in
            client.frames(sessionId: sessionId, after: after)
        }
    }

    private static func isBusy(_ state: SessionState) -> Bool {
        state == .running || state == .awaitingApproval || state == .cancelling
    }

    var isBusy: Bool {
        Self.isBusy(state)
    }

    /// SSE-driven activity signal: bumps on substantive execution events
    /// (turn start/end, model requests/responses, tool lifecycle, gate
    /// changes, budget updates). The maze/trace views schedule their
    /// debounced /maze refetch off this — fresher than usage signals and
    /// cheaper than polling, since the event stream already knows exactly
    /// when the execution shape changed.
    private(set) var activityGeneration = 0

    /// Bumps every time buffered stream deltas are applied to the draft
    /// (~25fps while streaming): the trace view's continuous-follow
    /// trigger — the viewport tracks every flush, not 256-char buckets.
    private(set) var streamRevision = 0

    func maze() async throws -> MazeData {
        try await api.maze(sessionId)
    }

    /// Raw event log (NDJSON) for the trace tab's "Session log" export.
    func exportSessionLog() async throws -> Data {
        try await api.exportSessionLog(sessionId)
    }

    private func rebuildTranscript() {
        // A progress event can establish the busy state after a snapshot
        // even when this client did not see turn.started.
        if isBusy, currentProcessID == nil {
            if let activeRunId {
                bindProcessRun(activeRunId)
            } else {
                currentProcessID = Self.provisionalProcessID()
            }
        }
        let summaries = closingReview?.runId.map { run in
            turnSummaries.filter { $0.runId != run }
        } ?? turnSummaries
        transcript = TranscriptModel.build(
            messages: messages, midTurn: isBusy, turnSummaries: summaries,
            turnClosures: turnClosures, activeRunId: activeRunId,
            closingProcessRunId: closingProcess?.runId,
            pendingApprovals: pendingApprovals, approvalResults: approvalResults,
        )
        syncDraftApprovals()
        processState.reconcile(eligibleRuns: Set(transcript.processes.keys))
        updateProjectedRows()
    }

    private func syncDraftApprovals() {
        guard let draft else { return }
        func ownsCall(_ callId: String, runId: String?) -> Bool {
            guard draft.toolModels[callId] != nil,
                  !transcript.containsApprovalOwner(callId: callId, runId: runId)
            else { return false }
            return runId == nil || runId == draft.runId
        }
        var byCall: [String: ToolApprovals] = [:]
        for request in pendingApprovals where ownsCall(request.callId, runId: request.runId) {
            byCall[request.callId, default: .init()].pending.append(request)
        }
        for result in approvalResults {
            if let callId = result.callId, ownsCall(callId, runId: result.runId) {
                byCall[callId, default: .init()].results.append(result)
            }
        }
        self.draft?.setApprovals(byCall)
    }

    private func updateProjectedRows() {
        projectedRows = transcript.projectedRows(
            expandedRuns: processState.expandedRuns, currentProcess: currentProcess,
            currentPromptID: currentProcessPromptID, processRowIDs: processState.rowIDOverrides,
        )
    }

    /// Keep the raw ratio for diagnostics even if occupancy exceeds the window.
    var occupancyFraction: Double? {
        guard let occupancy, occupancy >= 0, let contextWindow, contextWindow > 0 else { return nil }
        return Double(occupancy) / Double(contextWindow)
    }

    /// Compaction threshold relative to the effective window.
    /// Older servers that omit this threshold use 80%.
    var compactTriggerRatio: Double {
        guard let trigger = window?.compactTrigger, let contextWindow,
              trigger > 0, contextWindow > 0
        else { return 0.8 }
        return Double(trigger) / Double(contextWindow)
    }

    // MARK: Artifacts (WebUI fetchArtifactURL + LRU cache)

    /// Loaded artifact bytes keyed by "id:size" — the transcript
    /// re-renders on every stream frame, so without this cache a
    /// scrolled-past image would re-download on every rebuild.
    /// Eviction is true LRU: artifactLRU tracks access order.
    private var artifactCache: [String: (data: Data, mediaType: String?)] = [:]
    private var artifactLRU: [String] = []

    func artifactData(_ artifact: ContentPart.Artifact) async -> (data: Data, mediaType: String?)? {
        let key = "\(artifact.id):\(artifact.size ?? -1)"
        if let cached = artifactCache[key] {
            artifactLRU.removeAll { $0 == key }
            artifactLRU.append(key)
            return cached
        }
        guard let entry = try? await api.fetchArtifact(artifact.id, size: artifact.size)
        else { return nil }
        // Deduplicate LRU across reentrant concurrent fetches of the same key.
        artifactLRU.removeAll { $0 == key }
        // LRU evict at 32 entries (WebUI ARTIFACT_CACHE_MAX).
        if artifactCache[key] == nil, artifactLRU.count >= 32 {
            artifactCache.removeValue(forKey: artifactLRU.removeFirst())
        }
        artifactCache[key] = entry
        artifactLRU.append(key)
        return entry
    }

    private func addNotice(_ text: String) {
        notices.append(text)
        if notices.count > Self.maxNotices {
            notices.removeFirst(notices.count - Self.maxNotices)
        }
    }

    // MARK: Lifecycle

    func start() {
        guard loopTask == nil, !stopped else { return }
        loopEpoch += 1
        let epoch = loopEpoch
        reconcileNeeded = true
        resyncRequested = false
        drainRequested = false
        turnRefreshRequested = false
        connection = .connecting
        loopTask = Task { [weak self] in await self?.eventLoop(epoch: epoch) }
    }

    /// Whether the event loop (snapshot refresh + event stream) is running.
    var isStreaming: Bool {
        loopTask != nil
    }

    /// Suspends the event loop and event stream without touching
    /// accumulated state (rows, composer drafts, pending approvals).
    /// Unlike stop() this is reversible: the next start() re-runs the
    /// snapshot+stream handshake, which is gapless by design (snapshot
    /// watermark → stream cursor). Applied to sessions that lose focus so
    /// background stores stop pinning a stream connection and a
    /// server-side subscriber each — N visited sessions would otherwise
    /// hold N streams for the rest of the app's lifetime.
    func pause() {
        guard !stopped else { return }
        setTranscriptSelectingText(false)
        loopEpoch += 1
        loopTask?.cancel()
        loopTask = nil
        invalidateApprovalMode(keepingStatus: true)
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        // Buffered deltas are safe to drop: the restart's snapshot refresh
        // replaces the projection wholesale from the canonical log.
        deltaBuffer.removeAll()
    }

    func stop() {
        stopped = true
        invalidateModelSettingWrite()
        loopEpoch += 1
        loopTask?.cancel()
        loopTask = nil
        invalidateApprovalMode()
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        deltaBuffer.removeAll()
        onTurnActivity = nil
        onFileActivity = nil
        clearPendingQuestions()
    }

    // MARK: Commands

    /// Local state can rule out an empty summary before the next list refresh.
    /// An unsent composer draft is not a turn and stays with this store on reuse.
    var canReuseAsEmptySession: Bool {
        !stopped && !readOnly && (state == .booting || state == .idle || state == .closed)
            && turnCount == 0 && messages.isEmpty && draft == nil
            && !sendingPrompt && !hasAcknowledgedPrompt && !mayHaveQueuedPrompts && pendingShareRequests == 0
    }

    /// An acknowledgement can beat the first stream event; don't bring the welcome screen back in that gap.
    var isEmptyConversation: Bool {
        hasLoaded && turnCount == 0 && transcript.rows.isEmpty && !isBusy
            && draft == nil && closingReview == nil && pendingRequestCount == 0 && turnFeedback == nil
            && !sendingPrompt && !hasAcknowledgedPrompt && !mayHaveQueuedPrompts
    }

    var hasComposerDraft: Bool {
        !composerDraft.isEmpty || !composerImages.isEmpty || importingComposerImages
    }

    var canApplyStarterPrompt: Bool {
        acceptsPrompt && isEmptyConversation && !hasComposerDraft
    }

    func applyStarterPrompt(_ prompt: String) {
        guard canApplyStarterPrompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        composerDraft = prompt
        focusComposer()
    }

    func focusComposer() {
        composerFocusRequest = UUID()
    }

    var acceptsPrompt: Bool {
        !stopped && !readOnly && connection != .drained
            && (state == .idle || state == .running || state == .awaitingApproval)
    }

    var composerImageSendBlockReason: String? {
        guard !composerImages.isEmpty else { return nil }
        if !supportsImageInput {
            return "当前模型不支持图片输入。请切换模型，或移除图片后发送。"
        }
        if isBusy {
            return "队列只支持文字。图片会留在草稿中，本轮结束后可发送。"
        }
        return nil
    }

    var composerImageImportBlockReason: String? {
        if stopped || readOnly || connection == .drained {
            return "当前会话无法添加图片。"
        }
        if changingModelSetting != nil {
            return "请等模型设置更新后再添加图片。"
        }
        if !supportsImageInput {
            return "请切换到支持图片输入的模型，或在设置中为支持图片的模型启用图像输入。"
        }
        if sendingPrompt || importingComposerImages {
            return sendingPrompt ? "正在发送消息，请稍候。" : "正在处理图片，请稍候。"
        }
        if composerImages.count >= ComposerImageSource.maxAttachments {
            return "每条消息最多添加 \(ComposerImageSource.maxAttachments) 张图片。"
        }
        return nil
    }

    @discardableResult
    func importComposerImages(_ sources: [ComposerImageSource]) -> Task<Void, Never>? {
        guard !sources.isEmpty, composerImageImportBlockReason == nil else { return nil }
        let available = ComposerImageSource.maxAttachments - composerImages.count
        let batch = sources.prefix(available)
        let exceedsLimit = sources.count > available
        importingComposerImages = true
        return Task { [self] in
            defer { importingComposerImages = false }
            let result = await Task.detached(priority: .userInitiated) {
                var attachments: [ComposerImageAttachment] = []
                var errors: [String] = []
                for source in batch {
                    do {
                        try attachments.append(source.load())
                    } catch {
                        errors.append("\(source.name)：\(error.localizedDescription)")
                    }
                }
                return (attachments, errors)
            }.value
            guard !stopped else { return }
            // A batch belongs to this session even if the user switches views or models.
            composerImages.append(contentsOf: result.0)
            var errors = result.1
            if exceedsLimit {
                errors.append("每条消息最多添加 \(ComposerImageSource.maxAttachments) 张图片。")
            }
            if !errors.isEmpty {
                let summary = result.0.isEmpty ? "未能添加图片。" : "部分图片未能添加。"
                lastError = ([summary] + errors).joined(separator: "\n")
            }
        }
    }

    func removeComposerImage(_ id: UUID) {
        composerImages.removeAll { $0.id == id }
    }

    var canSendDraft: Bool {
        acceptsPrompt && !resetCursorOnSnapshot && !sendingPrompt && !requestingStop
            && !changingApprovalMode && changingModelSetting == nil && !importingComposerImages
            && composerImageSendBlockReason == nil
            && (!composerImages.isEmpty || !composerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var canStopTurn: Bool {
        !stopped && !readOnly && !requestingStop && connection != .drained
            && (state == .running || state == .awaitingApproval)
            && (turnId != nil || (hasLoaded && queueRevision == nil && !reconcileNeeded))
    }

    var canStopAndClearQueue: Bool {
        !stopped && !readOnly && !requestingStop && !sendingPrompt && connection != .drained
            && queueRevision != nil && turnId != nil && mayHaveQueuedPrompts
            && (isBusy || state == .idle)
    }

    var needsStopChoice: Bool {
        sendingPrompt || mayHaveQueuedPrompts
    }

    private var mayHaveQueuedPrompts: Bool {
        !pendingPrompts.isEmpty || acknowledgedQueueRevision > (queueRevision ?? 0)
            || uncertainPrompt != nil || (isBusy && queueRevision != nil && connection != .live)
    }

    func canWithdraw(_ prompt: QueuedPrompt) -> Bool {
        !stopped && !readOnly && !requestingStop && connection != .drained && queueRevision != nil
            && !withdrawingPrompts.contains(prompt.id) && pendingPrompts.contains { $0.id == prompt.id }
    }

    /// Claim the draft synchronously before starting a request. The store owns
    /// both the in-flight gate and draft restoration, even across view switches.
    @discardableResult
    func sendComposerDraft() -> Task<Void, Never>? {
        guard canSendDraft else { return nil }
        let text = composerDraft
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = composerImages
        let images = attachments.map(\.image)
        sendingPrompt = true
        promptSubmissionRevision &+= 1
        lastError = nil
        composerDraft = ""
        composerImages = []
        let key: String = if let uncertainPrompt, uncertainPrompt.text == trimmed, uncertainPrompt.images == images {
            uncertainPrompt.key
        } else {
            UUID().uuidString
        }
        // A different message is a new intent, not a retry of the previous one.
        uncertainPrompt = nil
        return Task { [self] in
            do {
                let response = try await api.sendPrompt(sessionId, prompt: trimmed, images: images, idempotencyKey: key)
                if response.steered == true, !attachments.isEmpty {
                    // Legacy servers can queue the text without accepting the attachments.
                    composerImages = attachments
                    lastError = "服务器只将文字加入队列，图片已保留在草稿中。"
                }
                hasAcknowledgedPrompt = true
                if let revision = response.queueRevision {
                    acknowledgedQueueRevision = max(acknowledgedQueueRevision, revision)
                }
                // Only the event stream or a snapshot determines which messages
                // are still pending; the acknowledgement is not a queue update.
                onTurnActivity?()
            } catch {
                // A transport error, malformed success response or server error
                // may follow a committed submission. Only explicit rejections
                // allow the next attempt to use a fresh key.
                let rejected = Self.isDefinitePromptRejection(error)
                if !rejected {
                    uncertainPrompt = (trimmed, images, key)
                }
                let summary = rejected ? "消息未发送，已恢复草稿。"
                    : "未能确认消息是否发送成功，已恢复草稿。"
                lastError = "\(summary)\n\(error.localizedDescription)"
                let draft = composerDraft
                composerDraft = text.isEmpty ? draft : (draft.isEmpty ? text : text + "\n" + draft)
                composerImages = attachments
            }
            sendingPrompt = false
        }
    }

    private static func isDefinitePromptRejection(_ error: Error) -> Bool {
        guard case let LoomAPIError.http(_, code, _) = error else { return false }
        // These are rejected before a prompt can be accepted by the service.
        return ["invalid_input", "unauthenticated", "session_archived", "session_closed",
                "prompt_queue_full", "rate_limited", "too_large", "not_found"].contains(code)
    }

    /// The caller captures the displayed turn before opening a menu or
    /// starting a task. Never retarget a delayed action to a newer turn.
    func stopTurn(expectedTurnId: String?, clearQueue: Bool) async {
        guard !stopped, !readOnly, !requestingStop, connection != .drained else { return }
        guard expectedTurnId == turnId else {
            addNotice("当前轮次已变化，未发送停止或清空队列的请求。")
            return
        }
        if clearQueue {
            guard canStopAndClearQueue else { return }
        } else if expectedTurnId == nil {
            guard canStopTurn, queueRevision == nil else { return }
        }
        requestingStop = true
        defer { requestingStop = false }
        do {
            let result: StopTurnResponse = if let expectedTurnId {
                try await api.stopTurn(sessionId, turnId: expectedTurnId, clearQueue: clearQueue)
            } else {
                // Older servers can stop, but never pretend they can clear.
                try await api.cancel(sessionId)
            }
            if let expectedTurnId, expectedTurnId == turnId, isBusy, result.status == .cancelling {
                state = .cancelling
            }
            let cleared = result.clearedIds ?? []
            acknowledgeRemoval(cleared)
            if clearQueue {
                addNotice(cleared.isEmpty ? "没有待发送消息可清除。" : "已清除 \(cleared.count) 条待发送消息。")
            } else if !pendingPrompts.isEmpty {
                addNotice("已保留待发送消息，消息可能会开启新一轮会话。")
            }
            if connection != .live {
                await refresh()
            }
        } catch LoomAPIError.http(_, "turn_changed", _) {
            addNotice("请求到达时轮次已变化，未停止执行或清空队列。")
            await refresh()
        } catch {
            lastError = "未能确认是否已停止执行。\n\(error.localizedDescription)"
            await refresh()
        }
    }

    func withdrawQueuedPrompt(_ prompt: QueuedPrompt) async {
        guard canWithdraw(prompt) else { return }
        withdrawingPrompts.insert(prompt.id)
        defer { withdrawingPrompts.remove(prompt.id) }
        do {
            try await api.withdrawQueuedPrompt(sessionId, promptId: prompt.id)
            acknowledgeRemoval([prompt.id])
        } catch LoomAPIError.http(_, "prompt_not_pending", _) {
            // It was claimed or removed elsewhere. Do not imply that this
            // client withdrew it or put a copy back into the composer.
            acknowledgeRemoval([prompt.id])
            addNotice("这条消息已不在待发送队列中，可能已经发送。")
            await refresh()
        } catch {
            lastError = "未能确认是否已撤回消息。\n\(error.localizedDescription)"
            await refresh()
        }
    }

    private func acknowledgeRemoval(_ ids: [String]) {
        let ids = Set(ids)
        guard pendingPrompts.contains(where: { ids.contains($0.id) }) else { return }
        pendingPrompts.removeAll { ids.contains($0.id) }
        // Invalidate only in-flight snapshots, not the queue revision. Queue
        // events still arrive in sequence, including changes from other clients.
        projectionRevision += 1
    }

    func requestCompaction() async {
        do {
            try await api.requestCompaction(sessionId)
            addNotice("将于下一轮开始时压缩上下文。")
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Turn change review / revert (turn-summary card)

    /// Stats compare each run's ledger against the CURRENT workspace, so
    /// reverting any run invalidates every card, not just the reverted one.
    private enum CachedRunStats {
        case available([RunFileStat])
        case unavailable

        var value: [RunFileStat]? {
            if case let .available(stats) = self {
                return stats
            }
            return nil
        }
    }

    private var runStatsCache: [String: CachedRunStats] = [:]
    private var runStatsEpoch = 0
    private var runStatsRequests: [String: Int] = [:]

    func runStats(runId: String, forceRefresh: Bool = false) async -> [RunFileStat]? {
        if !forceRefresh, let cached = runStatsCache[runId] {
            return cached.value
        }
        let epoch = runStatsEpoch
        let request = (runStatsRequests[runId] ?? 0) + 1
        runStatsRequests[runId] = request
        let result: CachedRunStats
        do {
            let response = try await api.runChanges(sessionId, runId: runId)
            if let entries = response.entries, !entries.isEmpty {
                result = .available(entries)
            } else {
                result = .unavailable
            }
        } catch {
            // Cache unavailable responses, but not requests cancelled by a
            // card closing or moving from the live tail into history.
            result = .unavailable
        }
        // MainActor is reentrant across the await: an older request must
        // neither overwrite a forced refresh nor resurrect pre-revert stats.
        guard !Task.isCancelled, epoch == runStatsEpoch, runStatsRequests[runId] == request else { return nil }
        runStatsCache[runId] = result
        return result.value
    }

    /// Revert one turn's file mutations (WebUI revertRun): restores
    /// the recorded before-content, conflicts are overwritten and
    /// reported. Invalidates all run stats so cards refetch against
    /// the current workspace.
    func revertRun(runId: String) async throws -> RevertOutcome {
        let outcome = try await api.revertRun(sessionId, runId: runId)
        runStatsEpoch += 1
        runStatsCache.removeAll()
        runStatsRequests.removeAll()
        return outcome
    }

    // MARK: Share link (WebUI shareSession)

    /// Mints the public read-only link and returns the absolute URL —
    /// the LAN listener's URL when sharing is up, else this client's
    /// base URL + path (WebUI: absoluteUrl || location.origin + path).
    func shareLink() async throws -> String {
        publicLinkRevision += 1
        pendingShareRequests += 1
        defer {
            // A list read during the POST may have seen the row before the
            // share committed, even if the POST ultimately reported an error.
            publicLinkRevision += 1
            pendingShareRequests -= 1
        }
        let link = try await api.shareSession(sessionId)
        if let url = link.url, !url.isEmpty {
            return url
        }
        return api.baseURL.absoluteString + link.path
    }

    func revokeShare() async throws {
        try await api.revokeShare(sessionId)
    }

    // MARK: Composer pickers

    enum ModelSettingChange {
        case model, reasoning
    }

    private struct ModelSettings: Equatable {
        var model = ModelSelection(provider: "", name: "", contextWindow: nil, window: nil)
        var effective: String?
        var override: String?
        var fallbackFrom: String?

        mutating func setReasoning(_ effort: String?, overridden: Bool, fallbackFrom: String?) {
            effective = Self.normalized(effort)
            override = overridden ? effective : nil
            self.fallbackFrom = overridden ? nil : Self.normalized(fallbackFrom)
        }

        private static func normalized(_ effort: String?) -> String? {
            effort.flatMap { $0.isEmpty || $0 == "default" ? nil : $0 }
        }
    }

    var canChangeModelSettings: Bool {
        hasLoaded && !reconcileNeeded && !resetCursorOnSnapshot && acceptsPrompt
            && !sendingPrompt && changingModelSetting == nil
    }

    @discardableResult
    func pickModel(_ model: MetaModels.ModelInfo) -> Task<Bool, Never>? {
        guard model.provider != providerName || model.name != modelName else { return nil }
        return changeModelSetting(.model, sequence: \.reasoning?.eventSeq) { [self] in
            try await api.setModel(sessionId, provider: model.provider, model: model.name)
        } apply: { response, settings in
            settings.model = response.reasoning?.model ?? ModelSelection(
                provider: model.provider, name: model.name,
                contextWindow: response.meta?.contextWindow, window: response.window,
            )
            if let reasoning = response.reasoning {
                settings.setReasoning(
                    reasoning.effective?.label, overridden: reasoning.overridden == true, fallbackFrom: reasoning.fallbackFrom,
                )
            } else if settings.override == nil, settings.fallbackFrom == nil {
                // Older servers return only the model's configured default, not the session override.
                settings.setReasoning(response.meta?.reasoning?.label, overridden: false, fallbackFrom: nil)
            }
        }
    }

    @discardableResult
    func pickReasoning(_ effort: String) -> Task<Bool, Never>? {
        if effort == "default" {
            guard reasoningOverride != nil || reasoningFallbackFrom != nil else { return nil }
        } else {
            guard effort != reasoningOverride else { return nil }
        }
        return changeModelSetting(.reasoning, sequence: \.eventSeq) { [self] in
            try await api.setReasoning(sessionId, effort: effort)
        } apply: { response, settings in
            if let model = response.model {
                settings.model = model
            }
            let overridden = response.overridden ?? (effort != "default")
            let effective = if let spec = response.effective {
                spec.label
            } else {
                overridden ? effort : nil
            }
            settings.setReasoning(effective, overridden: overridden, fallbackFrom: response.fallbackFrom)
        }
    }

    /// Claims the change synchronously so a click followed by Return cannot
    /// submit with the previously acknowledged model or effort.
    private func changeModelSetting<Response: Sendable>(
        _ change: ModelSettingChange, sequence: KeyPath<Response, UInt64?>,
        request: @escaping @MainActor () async throws -> Response,
        apply: @escaping @MainActor (Response, inout ModelSettings) -> Void,
    ) -> Task<Bool, Never>? {
        guard canChangeModelSettings else { return nil }
        let generation = modelSettingsGeneration
        let initialRevision = modelSettingsRevision
        changingModelSetting = change
        lastError = nil
        return Task { [self] in
            guard generation == modelSettingsGeneration else { return false }
            defer {
                if generation == modelSettingsGeneration {
                    changingModelSetting = nil
                }
            }
            do {
                let response = try await request()
                guard generation == modelSettingsGeneration else { return false }
                let eventSeq = response[keyPath: sequence].flatMap { $0 > 0 ? $0 : nil }
                // A legacy receipt must not overwrite an observed settings
                // change. A transcript-only snapshot is not such a change.
                if eventSeq != nil || initialRevision == modelSettingsRevision {
                    mergeModelSettings(at: eventSeq) { settings in apply(response, &settings) }
                }
                return true
            } catch {
                guard generation == modelSettingsGeneration else { return false }
                let summary = change == .model ? "未能切换模型。" : "未能调整推理强度。"
                lastError = "\(summary)\n\(error.localizedDescription)"
                return false
            }
        }
    }

    private func invalidateModelSettingWrite() {
        modelSettingsGeneration += 1
        changingModelSetting = nil
    }

    private func mergeModelSettings(
        at sequence: UInt64?, fromSnapshot: Bool = false, _ update: (inout ModelSettings) -> Void,
    ) {
        if let sequence {
            guard sequence > modelSettingsSequence || (fromSnapshot && sequence == modelSettingsSequence) else { return }
            modelSettingsSequence = sequence
        }
        var next = modelSettings
        update(&next)
        if !fromSnapshot || next != modelSettings {
            modelSettingsRevision += 1
        }
        if next != modelSettings {
            modelSettings = next
        }
    }

    var canChangeApprovalMode: Bool {
        isStreaming && !reconcileNeeded && !readOnly && state == .idle && connection != .drained
            && !sendingPrompt && !requestingStop && !changingApprovalMode
            && !approvalModeNeedsRefresh && approvalModeStatus != nil
    }

    func canPickApprovalMode(_ mode: SessionApprovalMode) -> Bool {
        guard canChangeApprovalMode, let status = approvalModeStatus, status.mode != mode else { return false }
        return mode != .fullAccess || status.fullAccessAllowed
    }

    func pickApprovalMode(
        _ mode: SessionApprovalMode, expectedGeneration: Int, confirmFullAccess: Bool = false,
    ) async {
        guard !Task.isCancelled, expectedGeneration == approvalModeGeneration, canPickApprovalMode(mode),
              mode != .fullAccess || confirmFullAccess else { return }
        approvalModeGeneration += 1
        let generation = approvalModeGeneration
        changingApprovalMode = true
        lastError = nil
        defer {
            // A switch away and back waits for this write to settle before making a fresh GET.
            changingApprovalMode = false
            loadApprovalModeIfNeeded()
        }
        do {
            let status = try await api.setSessionApprovalMode(sessionId, mode: mode, confirmFullAccess: confirmFullAccess)
            guard generation == approvalModeGeneration else { return }
            approvalModeStatus = status
            if status.mode != mode {
                lastError = "服务器未切换到所选审批模式。"
            }
        } catch {
            guard generation == approvalModeGeneration else { return }
            lastError = "无法切换审批模式：\(error.localizedDescription)"
            // Capabilities may have changed, or a failed response may have followed a committed write.
            invalidateApprovalMode(keepingStatus: true)
        }
    }

    /// Focus changes can share a pending read; config saves need a request sent after the change.
    func reloadApprovalMode(force: Bool = false) {
        guard isStreaming, !readOnly, connection != .drained else { return }
        if changingApprovalMode {
            // Recheck after the write settles instead of discarding its result on focus.
            approvalModeNeedsRefresh = true
            return
        }
        guard force || approvalModeLoadTask == nil else { return }
        invalidateApprovalMode(keepingStatus: true)
        loadApprovalModeIfNeeded()
    }

    private func invalidateApprovalMode(keepingStatus: Bool = false) {
        approvalModeNeedsRefresh = true
        approvalModeGeneration += 1
        approvalModeLoadTask?.cancel()
        approvalModeLoadTask = nil
        if !keepingStatus {
            approvalModeStatus = nil
        }
        approvalModeLoadError = nil
    }

    private func loadApprovalModeIfNeeded() {
        // Wait for the snapshot: it resumes cold sessions before their policy can be read.
        guard isStreaming, !reconcileNeeded, !readOnly, connection != .drained, !changingApprovalMode,
              approvalModeNeedsRefresh, approvalModeLoadError == nil, approvalModeLoadTask == nil else { return }
        let generation = approvalModeGeneration
        approvalModeLoadTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer {
                if generation == approvalModeGeneration {
                    approvalModeLoadTask = nil
                }
            }
            do {
                let status = try await api.sessionApprovalMode(sessionId)
                guard generation == approvalModeGeneration, !Task.isCancelled else { return }
                if approvalModeStatus != status {
                    approvalModeStatus = status
                }
                approvalModeNeedsRefresh = false
            } catch {
                guard generation == approvalModeGeneration, !Task.isCancelled else { return }
                approvalModeLoadError = error.localizedDescription
            }
        }
    }

    func resolveApproval(_ approval: ApprovalRequestedPayload, decision: ApprovalDecision) async {
        guard !stopped, !readOnly, approvalSubmissions[approval.approvalId] == nil,
              pendingApprovals.contains(where: { $0.hasSameBinding(as: approval) })
        else { return }
        let epoch = loopEpoch
        let submission = UUID()
        approvalSubmissions[approval.approvalId] = submission
        do {
            try await api.resolveApproval(
                sessionId, approvalId: approval.approvalId,
                callId: approval.callId, argsHash: approval.argsHash, decision: decision,
            )
        } catch {
            // Always release the submission lock if still owned, even after pause()
            // bumps loopEpoch, so switching back never leaves the card permanently stuck.
            let ownedSubmission = approvalSubmissions[approval.approvalId] == submission
            if ownedSubmission {
                approvalSubmissions.removeValue(forKey: approval.approvalId)
            }
            guard !stopped, epoch == loopEpoch, ownedSubmission else { return }
            lastError = error.localizedDescription
            await refresh()
        }
    }

    func isAnsweringQuestion(_ question: PendingRequest.Question) -> Bool {
        questionSubmissions[question.id] != nil
    }

    func setQuestionDraft(_ answer: QuestionAnswerDraft, for question: PendingRequest.Question) {
        guard !stopped, !isAnsweringQuestion(question), pendingQuestions.contains(question) else { return }
        questionDrafts[question.id] = answer
    }

    func answerQuestion(
        _ question: PendingRequest.Question,
        selected: [String], customText: String?, skipped: Bool,
    ) async {
        guard !stopped, !readOnly, !isAnsweringQuestion(question), pendingQuestions.contains(question) else { return }
        let id = question.id
        let submission = UUID()
        questionSubmissions[id] = submission
        questionAnswerErrors.removeValue(forKey: id)
        // Keep the visible card and its draft until the server resolves it.
        // The echo only carries the skip flag, so retain the local summary.
        localAnswerSummaries[id] = Self.answerSummary(selected: selected, customText: customText, skipped: skipped)
        do {
            try await api.answerQuestion(
                sessionId, questionId: id,
                selected: selected, customText: customText, skipped: skipped,
            )
        } catch {
            guard questionSubmissions[id] == submission else { return }
            if case LoomAPIError.http(409, "binding_mismatch", _) = error {
                // Another client may have resolved it. Reconcile before enabling Retry.
                await refresh()
            }
            guard questionSubmissions[id] == submission else { return }
            questionSubmissions.removeValue(forKey: id)
            localAnswerSummaries.removeValue(forKey: id)
            questionAnswerErrors[id] = error.localizedDescription
        }
    }

    private func clearPendingQuestions() {
        pendingQuestions = []
        questionDrafts = [:]
        questionAnswerErrors = [:]
        questionSubmissions = [:]
        localAnswerSummaries = [:]
    }

    /// A local receipt can show the answer because this client submitted it.
    private static func answerSummary(selected: [String], customText: String?, skipped: Bool) -> String? {
        guard !skipped else { return nil }
        var parts = selected
        if let custom = customText?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            parts.append(custom)
        }
        guard !parts.isEmpty else { return nil }
        var text = "已回答：" + parts.joined(separator: "、")
        if text.count > 120 {
            text = String(text.prefix(120)) + "…"
        }
        return text
    }

    private func recordApprovalResult(_ result: ApprovalResolvedPayload) {
        guard !approvalResults.contains(where: { $0.id == result.id }) else { return }
        approvalResults.append(result)
        // Match the server's bounded snapshot projection.
        if approvalResults.count > 1024 {
            approvalResults.removeFirst()
        }
    }

    func dismissNotices() {
        notices.removeAll()
    }

    func dismissError() {
        lastError = nil
    }

    func dismissTurnFailure() {
        if case let .failed(message) = turnFeedback {
            dismissedTurnFailure = message
        }
    }

    var visibleTurnFailure: String? {
        guard !isBusy, case let .failed(message) = turnFeedback,
              dismissedTurnFailure != message else { return nil }
        return message
    }

    var canContinueTurn: Bool {
        visibleTurnFailure != nil && state == .idle && acceptsPrompt
            && !sendingPrompt && !hasComposerDraft
    }

    /// Prepares a new instruction against the existing conversation, without
    /// resubmitting the last prompt or automatically running any tools.
    @discardableResult
    func prepareContinuation() -> Bool {
        guard canContinueTurn else { return false }
        composerDraft = "Continue the unfinished task from where you left off. Review what has already been done and do not repeat completed actions."
        focusComposer()
        return true
    }

    /// Non-empty user prompts in chronological order (adjacent duplicates collapsed),
    /// backing Up-arrow history recall in the composer.
    var userPromptHistory: [String] {
        var out: [String] = []
        for message in messages where message.role == .user && !message.isInternalContinuation {
            let text = message.copyText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if out.last != text {
                out.append(text)
            }
        }
        return out
    }

    /// Queries the session's workspace files for composer `@` mention completion.
    func searchWorkspaceFiles(query: String) async -> [WorkspaceFileMatch] {
        guard let workspaceId, !workspaceId.isEmpty else { return [] }
        return await (try? api.searchWorkspaceFiles(workspaceId, query: query))?.matches ?? []
    }

    /// Lists top-level entries in the session's workspace for an empty `@` trigger.
    func rootWorkspaceFiles() async -> [WorkspaceFileEntry] {
        guard let workspaceId, !workspaceId.isEmpty else { return [] }
        if case let .modified(response, _) = try? await api.workspaceFiles(workspaceId, path: "", ifNoneMatch: nil) {
            return response.entries
        }
        return []
    }

    /// Lists skills scoped to this session's workspace (plus shared user skills) for `/` completion.
    func availableSkills() async -> [SkillsOverview.SkillInfo] {
        guard let overview = try? await api.listSkills() else { return [] }
        return (overview.groups ?? []).flatMap { group -> [SkillsOverview.SkillInfo] in
            if group.shared == true || group.workspaceId == workspaceId {
                return group.skills ?? []
            }
            return []
        }
    }

    private var lastUserPrompt: String? {
        guard let prompt = messages.last(where: { $0.role == .user && !$0.isInternalContinuation })?.copyText,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return prompt
    }

    var canRestoreLastPrompt: Bool {
        canContinueTurn && lastUserPrompt != nil
    }

    /// Restore text for review, not a replay of the previous turn. Sending it
    /// can run tools again and must be a separate, explicit action.
    @discardableResult
    func restoreLastPrompt() -> Bool {
        guard canContinueTurn, let prompt = lastUserPrompt else { return false }
        composerDraft = prompt
        focusComposer()
        return true
    }

    private func setTurnFailure(_ message: String) {
        guard turnFeedback != .cancelled else { return }
        turnFeedback = .failed(message)
        dismissedTurnFailure = nil
    }

    // MARK: Snapshot (authoritative reconcile)

    /// Full resync: re-read the snapshot and re-stitch the cursor. Called
    /// on start, on server.resync, on instance change, and after every
    /// turn end to swap the lossy draft for canonical messages.
    enum RefreshResult: Equatable {
        case committed, superseded, failed, stopped
    }

    @discardableResult
    func refresh() async -> RefreshResult {
        guard !stopped, !Task.isCancelled else { return .stopped }
        snapshotRequest += 1
        let request = snapshotRequest
        let revision = projectionRevision
        let epoch = loopEpoch
        func invalidation() -> RefreshResult? {
            if stopped || Task.isCancelled || epoch != loopEpoch {
                return .stopped
            }
            if request != snapshotRequest || revision != projectionRevision {
                return .superseded
            }
            return nil
        }
        do {
            let snap: Snapshot
            do {
                snap = try await api.snapshot(sessionId)
            } catch let LoomAPIError.http(status, _, _) where status == 404 {
                // Session not alive in this process — resume, then snapshot.
                if let result = invalidation() {
                    return result
                }
                resetReplayCursorOnNextSnapshot()
                try await api.createSession(resume: sessionId)
                if let result = invalidation() {
                    return result
                }
                snap = try await api.snapshot(sessionId)
            }
            if let result = invalidation() {
                return result
            }
            commitSnapshot(snap)
            return .committed
        } catch {
            if let result = invalidation() {
                return result
            }
            lastError = error.localizedDescription
            return .failed
        }
    }

    private func commitSnapshot(_ snap: Snapshot) {
        // Within one server instance the broker sequence is global and monotonic.
        // A snapshot may trail the terminal frame (the server projects idle before
        // publishing turn.finished), so preserve the larger observed cursor.
        let previousCursor = cursor
        if resetCursorOnSnapshot {
            modelSettingsSequence = 0
        }
        applySnapshot(snap)
        cursor = Self.reconciledCursor(
            previous: previousCursor, snapshot: snap.eventSeq, reset: resetCursorOnSnapshot,
        )
        if resetCursorOnSnapshot {
            invalidateApprovalMode()
        }
        resetCursorOnSnapshot = false
        snapshotCommit += 1
        reconcileNeeded = false
        loadApprovalModeIfNeeded()
    }

    /// A terminal event may arrive after the server captured its snapshot
    /// watermark. Only a rejected cursor or new broker instance may lower it.
    nonisolated static func reconciledCursor(previous: UInt64, snapshot: UInt64, reset: Bool) -> UInt64 {
        reset ? snapshot : max(previous, snapshot)
    }

    private func applySnapshot(_ snap: Snapshot) {
        // The snapshot replaces the draft wholesale — any buffered
        // deltas belong to the pre-snapshot projection.
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        deltaBuffer.removeAll()
        // Assigning these separately triggers three full transcript builds.
        // Commit the snapshot's render inputs together, then build once.
        applyingSnapshot = true
        resetLiveActivity()
        let snapshotRun = snap.runId.flatMap { $0.isEmpty ? nil : $0 }
        let snapshotTurn = snap.turnId.flatMap { $0.isEmpty ? nil : $0 }
        let previousRun = currentProcessRunId
        let matchesTurn = turnId != nil && turnId == snapshotTurn
        let matchesRun = previousRun != nil && previousRun == snapshotRun
        let changedTurn = turnId != nil && snapshotTurn != nil && !matchesTurn
        let changedRun = previousRun != nil && snapshotRun != nil && !matchesRun
        if changedTurn || changedRun || (!matchesTurn && !matchesRun && (resetCursorOnSnapshot || turnCount != snap.turnCount)) {
            resetCurrentProcess()
        }
        currentProcessPromptID = nil // The snapshot replaces the locally echoed prompt.
        state = snap.state
        mergeModelSettings(at: snap.modelSettingsSeq ?? snap.eventSeq, fromSnapshot: true) { settings in
            settings.model = ModelSelection(
                provider: snap.providerName ?? "", name: snap.modelName,
                contextWindow: snap.contextWindow, window: snap.window, reasoning: snap.reasoningOptions,
            )
            settings.setReasoning(
                snap.reasoningEffort, overridden: snap.reasoningOverridden == true, fallbackFrom: snap.reasoningFallbackFrom,
            )
        }
        closingReview = nil
        turnSummaries = snap.turnSummaries ?? []
        // Some older terminal frames/snapshots omit timing. Keep the already
        // observed duration only when the canonical terminal facts still match.
        let timedClosures = Dictionary(grouping: turnClosures.filter { ($0.durationMs ?? 0) > 0 }, by: \.runId)
        turnClosures = (snap.turnClosures ?? []).map { closure in
            guard (closure.durationMs ?? 0) <= 0,
                  let previous = timedClosures[closure.runId], previous.count == 1,
                  let timed = previous.first, closure.hasSameTerminal(as: timed)
            else { return closure }
            return timed
        }
        let snapshotRuns = Set(turnClosures.compactMap(\.runId))
        conflictingClosures = conflictingClosures.filter { $0.runId.map(snapshotRuns.contains) ?? false }
        for conflict in conflictingClosures where !turnClosures.contains(conflict) {
            turnClosures.append(conflict)
        }
        messages = snap.messages ?? []
        if isBusy {
            closingProcess = nil
            // The current run may have no assistant history yet (missed turn.started).
            // Legacy snapshots may only borrow an identity not already closed.
            if snapshotRun == nil, let previousRun, snapshotRuns.contains(previousRun) {
                // A legacy busy snapshot closed the previously active run but
                // does not yet know its successor. Never give both rows one ID.
                resetCurrentProcess()
            }
            let legacyRun = [currentProcessID == nil ? nil : previousRun,
                             messages.last(where: { $0.role == .assistant })?.metadata?["run_id"]]
                .compactMap(\.self).first { !$0.isEmpty && !snapshotRuns.contains($0) && $0 != previousStartRunId }
            activeRunId = snapshotRun ?? legacyRun
            if let activeRunId {
                bindProcessRun(activeRunId)
            } else if currentProcessID == nil {
                currentProcessID = Self.provisionalProcessID()
            }
        } else {
            // Legacy snapshots may omit the top-level run. An explicit turn
            // match plus its durable opener can still identify the closure.
            let openerRun = matchesTurn ? messages.last(where: \.opensTurn)?.metadata?["run_id"] : nil
            if currentProcessID != nil, let run = snapshotRun ?? previousRun ?? openerRun, snapshotRuns.contains(run) {
                bindProcessRun(run)
            }
            resetCurrentProcess()
            previousStartRunId = nil
            activeRunId = nil
        }
        let previousTurnCount = turnCount
        let previousTurnId = turnId
        // A newer turn began while paused/disconnected (note: turn_count increments
        // when the current turn finishes, so questionReceipts only clears on a new turnId).
        let startedNewTurn = hasLoaded && snapshotTurn != nil && previousTurnId != nil && snapshotTurn != previousTurnId
        let turnCountAdvanced = hasLoaded && snap.turnCount > previousTurnCount
        draft = nil
        setPlan(snap.plan)
        usage = snap.usage
        occupancy = snap.occupancy
        turnCount = snap.turnCount
        turnId = snapshotTurn
        if startedNewTurn {
            questionReceipts.removeAll()
        }
        if startedNewTurn || turnCountAdvanced {
            uncertainPrompt = nil
            if turnFeedback == .cancelled {
                turnFeedback = nil
            }
        }
        if resetCursorOnSnapshot || snap.queueRevision == nil {
            acknowledgedQueueRevision = 0
        }
        if let revision = snap.queueRevision {
            if resetCursorOnSnapshot || queueRevision.map({ revision >= $0 }) != false {
                pendingPrompts = snap.pendingPrompts ?? []
                queueRevision = revision
            }
        } else {
            queueRevision = nil
            pendingPrompts = Self.legacyQueue(snap.pendingSteers, followup: false)
                + Self.legacyQueue(snap.pendingFollowups, followup: true)
        }
        if let failure = snap.lastError?.message, !failure.isEmpty {
            // The server may retain a request's cancellation text in last_error.
            // A run.cancelled event is authoritative: never turn that user action into a failure.
            if turnFeedback != .cancelled {
                turnFeedback = .failed(failure)
            }
        } else if turnFeedback != .cancelled {
            turnFeedback = nil
        }
        readOnly = snap.delegated ?? false
        readOnlyTitle = snap.parentSessionId.map { "父会话：\($0)" } ?? ""

        approvalResults = snap.approvalResults ?? []
        let settledApprovals = Set(approvalResults.filter { $0.reviewer != .autoReview }.map(\.approvalId))
        var approvals: [ApprovalRequestedPayload] = []
        var questions: [PendingRequest.Question] = []
        for request in snap.pendingRequests ?? [] {
            switch request.kind {
            case .approval:
                if var approval = request.approval, !settledApprovals.contains(approval.approvalId) {
                    approval.runId = snap.runId.flatMap { $0.isEmpty ? nil : $0 }
                    approvals.append(approval)
                }
            case .question:
                if let question = request.question {
                    questions.append(question)
                }
            case .unknown:
                break
            }
        }
        // A reconnect can sample the same waiter before the POST commits.
        // Preserve its disabled state only for the same approval binding.
        approvalSubmissions = approvalSubmissions.filter { id, _ in
            guard isBusy, !resetCursorOnSnapshot, let next = approvals.first(where: { $0.approvalId == id })
            else { return false }
            return pendingApprovals.contains { $0.hasSameBinding(as: next) }
        }
        pendingApprovals = approvals
        let matchingQuestions = Set(questions.filter { pendingQuestions.contains($0) }.map(\.id))
        let survivingSubmissions = resetCursorOnSnapshot ? Set<String>() : matchingQuestions
        // Unsent user drafts survive server.resync whenever the same question is still pending.
        questionDrafts = questionDrafts.filter { matchingQuestions.contains($0.key) }
        questionAnswerErrors = questionAnswerErrors.filter { survivingSubmissions.contains($0.key) }
        questionSubmissions = questionSubmissions.filter { survivingSubmissions.contains($0.key) }
        localAnswerSummaries = localAnswerSummaries.filter { survivingSubmissions.contains($0.key) }
        pendingQuestions = questions
        applyingSnapshot = false
        rebuildTranscript()

        hasLoaded = true
    }

    // MARK: SSE loop

    private enum ConsumeOutcome {
        /// Stream ended or errored — reconnect with backoff.
        case interrupted
        /// server.resync / instance change — refresh then reconnect now.
        case resync
        /// server.draining — stop permanently.
        case drained
    }

    private func isCurrentLoop(_ epoch: Int) -> Bool {
        !stopped && !Task.isCancelled && epoch == loopEpoch
    }

    /// No frame projection may cross a missing canonical baseline. A newer
    /// manual refresh can satisfy this barrier even if our request loses the race.
    private func reconcile(epoch: Int) async -> Bool {
        var backoffNs: UInt64 = 1_000_000_000
        while isCurrentLoop(epoch), reconcileNeeded {
            let result = await refresh()
            guard isCurrentLoop(epoch), result != .stopped else { return false }
            if !reconcileNeeded {
                reconnectAttempt = 0
                return true
            }
            reconnectAttempt += 1
            connection = .offline(attempt: reconnectAttempt)
            let sleepNs = UInt64(Double(backoffNs) * Double.random(in: 0.75 ... 1.25))
            try? await Task.sleep(nanoseconds: sleepNs)
            backoffNs = min(backoffNs * 2, 15_000_000_000)
        }
        return isCurrentLoop(epoch)
    }

    private func eventLoop(epoch: Int) async {
        var backoffNs: UInt64 = 1_000_000_000
        while isCurrentLoop(epoch) {
            guard await reconcile(epoch: epoch) else { return }
            if connection != .live {
                connection = reconnectAttempt == 0 ? .connecting : .offline(attempt: reconnectAttempt)
            }
            let outcome = await consumeStream(epoch: epoch)
            guard isCurrentLoop(epoch) else { return }
            switch outcome {
            case .drained:
                connection = .drained
                invalidateApprovalMode()
                return
            case .resync:
                // The handler already marked the barrier. A newer manual
                // snapshot must not be invalidated again after consumption ends.
                backoffNs = 1_000_000_000
            case .interrupted:
                // A new subscription may not replay the original worker start.
                // Never continue advertising a command on stale evidence.
                for execution in executingTools {
                    draft?.updateTool(callId: execution.callId, name: execution.name) { $0.status = .scheduled }
                }
                resetLiveActivity()
                reconnectAttempt += 1
                connection = .offline(attempt: reconnectAttempt)
                let sleepNs = UInt64(Double(backoffNs) * Double.random(in: 0.75 ... 1.25))
                try? await Task.sleep(nanoseconds: sleepNs)
                backoffNs = min(backoffNs * 2, 15_000_000_000)
            }
        }
    }

    /// One connection attempt: consume frames until end/error/watchdog.
    /// The 45s watchdog mirrors the web client — server heartbeats every
    /// 15s, so 45s of silence means the connection is silently dead.
    private func consumeStream(epoch: Int) async -> ConsumeOutcome {
        let watchdog = StreamWatchdog()
        return await withTaskGroup(of: ConsumeOutcome.self, returning: ConsumeOutcome.self) { group in
            group.addTask { [eventFrames, sessionId, cursor] in
                guard await self.isCurrentLoop(epoch) else { return .interrupted }
                do {
                    for try await frame in eventFrames(sessionId, cursor) {
                        guard await self.isCurrentLoop(epoch) else { return .interrupted }
                        await self.handleFrame(frame, epoch: epoch, watchdog: watchdog)
                        if await self.takeTurnRefreshRequest(epoch: epoch) {
                            if let outcome = await self.reconcileStream(epoch: epoch, watchdog: watchdog) {
                                return outcome
                            }
                        }
                        // Control frames end this consumption immediately —
                        // server.resync/server.draining are followed by the
                        // server closing the stream, but we don't wait for it.
                        if await self.takeDrainRequest(epoch: epoch) {
                            return .drained
                        }
                        if await self.takeResyncRequest(epoch: epoch) {
                            return .resync
                        }
                    }
                    return .interrupted
                } catch is CancellationError {
                    return .interrupted
                } catch SSEClient.StreamError.sessionNotAlive {
                    await self.requestResync(epoch: epoch, resetsCursor: true)
                    _ = await self.takeResyncRequest(epoch: epoch)
                    return .resync // refresh() resumes dead sessions
                } catch SSEClient.StreamError.rateLimited {
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    return .interrupted
                } catch {
                    return .interrupted
                }
            }
            group.addTask { [watchdogPollInterval] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: watchdogPollInterval)
                    if Task.isCancelled {
                        break
                    }
                    guard await self.isCurrentLoop(epoch) else { return .interrupted }
                    if await self.watchdogExpired(watchdog, epoch: epoch) {
                        return .interrupted
                    }
                }
                return .interrupted
            }
            let outcome = await group.next() ?? .interrupted
            group.cancelAll()
            return outcome
        }
    }

    /// Owned by one consumption, never shared with a restarted loop or its
    /// old workers. Use monotonic time; wall-clock changes are not silence.
    @MainActor
    private final class StreamWatchdog {
        var lastFrameAt = ContinuousClock.now
        var reconciliationPaused = false
        var connected = false
    }

    private func watchdogExpired(_ watchdog: StreamWatchdog, epoch: Int) -> Bool {
        isCurrentLoop(epoch) && !watchdog.reconciliationPaused
            && watchdog.lastFrameAt.duration(to: .now) > watchdogTimeout
    }

    /// Keep the transport only for one successful snapshot request. A failed
    /// request releases the stream before offline retries, bounding accumulation
    /// to this request rather than the entire recovery backoff.
    private func reconcileStream(epoch: Int, watchdog: StreamWatchdog) async -> ConsumeOutcome? {
        guard isCurrentLoop(epoch) else { return .interrupted }
        watchdog.reconciliationPaused = true
        defer {
            // Reset the silence baseline before enabling the watchdog. This
            // only touches this consumption's state, including on cancellation.
            watchdog.lastFrameAt = .now
            watchdog.reconciliationPaused = false
        }
        let result = await refresh()
        guard isCurrentLoop(epoch), result != .stopped else { return .interrupted }
        if reconcileNeeded {
            // Do not reset the cursor: the terminal frame is valid, and the
            // new snapshot watermark plus broker replay close the gap.
            reconnectAttempt += 1
            connection = .offline(attempt: reconnectAttempt)
            return .resync
        }
        // A superseding manual snapshot can also satisfy the barrier.
        if watchdog.connected, !resyncRequested, !drainRequested {
            reconnectAttempt = 0
            connection = .live
        }
        return nil
    }

    // MARK: Frame handling

    private func handleFrame(_ frame: SSEFrame, epoch: Int, watchdog: StreamWatchdog) {
        guard isCurrentLoop(epoch) else { return }
        watchdog.lastFrameAt = .now

        switch frame.content {
        case let .comment(text):
            guard let newInstance = Self.parseConnectedInstance(text) else { return }
            if let existing = instance, existing != newInstance {
                // Server restarted: sequence space reset — full resync.
                instance = newInstance
                requestResync(epoch: epoch, resetsCursor: true)
            } else {
                instance = newInstance
                reconnectAttempt = 0
                watchdog.connected = true
                connection = .live
            }

        case let .event(_, event, data):
            guard let event else { return }
            switch event {
            case "server.resync":
                // The broker rejected `after=` (future cursor or replay gap).
                // Keeping the old cursor after the snapshot would immediately
                // request the same invalid replay again. Invalidate snapshots
                // already in flight from before the rejection, too.
                requestResync(epoch: epoch, resetsCursor: true)
            case "server.draining":
                drainRequested = true
            default:
                guard let raw = data.data(using: .utf8),
                      let runtime = try? LoomJSON.decoder.decode(RuntimeEvent.self, from: raw)
                else {
                    // The cursor cannot safely advance past an undecodable frame.
                    // Reconcile from a snapshot rather than silently dropping it.
                    requestResync(epoch: epoch)
                    return
                }
                // A snapshot can include events still queued on this SSE stream.
                // Replaying them would roll the canonical projection backwards.
                guard runtime.sequence > cursor else { return }
                cursor = max(cursor, runtime.sequence)
                projectionRevision += 1
                apply(runtime)
                // Pause atomically with the terminal frame, before another
                // worker can check silence between the consumer's actor hops.
                if turnRefreshRequested {
                    watchdog.reconciliationPaused = true
                }
            }
        }
    }

    /// Set by handleFrame, read by consumeStream via a side channel —
    /// control frames must terminate the current consumption, which the
    /// frame handler cannot do directly (it runs inside the iteration).
    private var resyncRequested = false
    private var drainRequested = false
    private var turnRefreshRequested = false

    private func takeTurnRefreshRequest(epoch: Int) -> Bool {
        guard isCurrentLoop(epoch) else { return false }
        defer { turnRefreshRequested = false }
        return turnRefreshRequested
    }

    private func takeResyncRequest(epoch: Int) -> Bool {
        guard isCurrentLoop(epoch) else { return false }
        defer { resyncRequested = false }
        return resyncRequested
    }

    private func takeDrainRequest(epoch: Int) -> Bool {
        guard isCurrentLoop(epoch) else { return false }
        defer { drainRequested = false }
        return drainRequested
    }

    private func resetReplayCursorOnNextSnapshot() {
        guard !resetCursorOnSnapshot else { return }
        resetCursorOnSnapshot = true
        reconcileNeeded = true
        invalidateModelSettingWrite()
    }

    private func requestResync(epoch: Int, resetsCursor: Bool = false) {
        guard isCurrentLoop(epoch) else { return }
        if resetsCursor {
            resetReplayCursorOnNextSnapshot()
        }
        projectionRevision += 1
        resyncRequested = true
        reconcileNeeded = true
        invalidateApprovalMode()
        connection = .connecting
    }

    /// Parses the `: connected, instance=<id>` handshake comment.
    private static func parseConnectedInstance(_ comment: String) -> String? {
        let prefix = "connected, instance="
        guard comment.hasPrefix(prefix) else { return nil }
        return String(comment.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
    }

    // MARK: Event projection

    // MARK: Delta coalescing

    /// One buffered model-stream delta. Text/reasoning/tool-arg deltas
    /// arrive per token (tens per second); applying each one straight
    /// to `draft` fired an @Observable change per token, re-rendering
    /// the transcript at token rate. They are now buffered and applied
    /// in a batch at display cadence (~25fps); any non-delta event
    /// flushes first so event ordering is preserved.
    private enum PendingDelta {
        case text(String)
        case reasoning(String)
        case toolArgs(index: Int, name: String?, toolId: String?, arguments: String?)
    }

    private var deltaBuffer: [PendingDelta] = []
    private var deltaFlushTask: Task<Void, Never>?
    private static let deltaFlushInterval: Duration = .milliseconds(40)

    private func scheduleDeltaFlush() {
        guard deltaFlushTask == nil else { return }
        deltaFlushTask = Task { [weak self] in
            try? await Task.sleep(for: Self.deltaFlushInterval)
            guard let self, !Task.isCancelled else { return }
            deltaFlushTask = nil
            flushPendingDeltas()
        }
    }

    /// Applies the buffered deltas to the draft in arrival order. Called
    /// by the flush timer and synchronously before any non-delta event
    /// (response_completed seals text, tool.prepared seals reasoning —
    /// their draft mutations must observe every preceding delta).
    private func flushPendingDeltas() {
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        guard !deltaBuffer.isEmpty else { return }
        let pending = deltaBuffer
        deltaBuffer.removeAll(keepingCapacity: true)
        if draft == nil {
            draft = DraftTurn()
        }
        for delta in pending {
            switch delta {
            case let .text(text):
                draft?.appendText(text)
            case let .reasoning(text):
                draft?.appendReasoning(text)
            case let .toolArgs(index, name, toolId, arguments):
                var entry = draft?.pendingArgs[index] ?? DraftTurn.PendingToolArgs()
                if let name {
                    entry.name = name
                }
                if let toolId {
                    entry.toolId = toolId
                }
                if let arguments {
                    entry.arguments += arguments
                }
                draft?.pendingArgs[index] = entry
            }
        }
        streamRevision += 1
    }

    /// Keep conflicting evidence through the next canonical snapshot, whether
    /// the closure arrived on a normal finish or a historical replay.
    @discardableResult
    private func retainTurnClosure(_ closure: TurnClosure) -> Bool {
        guard !turnClosures.contains(closure) else { return false }
        let matches = turnClosures.indices.filter { turnClosures[$0].runId == closure.runId }
        if matches.count == 1, let index = matches.first, turnClosures[index].hasSameTerminal(as: closure) {
            let previous = turnClosures[index]
            if (closure.durationMs ?? 0) <= 0 {
                return false
            }
            if (previous.durationMs ?? 0) <= 0 {
                turnClosures[index] = closure
                return true
            }
        }
        let previous = matches.map { turnClosures[$0] }
        if !previous.isEmpty {
            for evidence in previous + [closure] where !conflictingClosures.contains(evidence) {
                conflictingClosures.append(evidence)
            }
        }
        turnClosures.append(closure)
        return true
    }

    private func apply(_ event: RuntimeEvent) {
        let run = event.runId.flatMap { $0.isEmpty ? nil : $0 }
        let alreadyFinished = run.map { id in
            // Durable closure projection precedes lifecycle completion. A busy
            // snapshot's authoritative current run still needs progress and finish,
            // even if an earlier finish or snapshot already supplied its closure.
            !(isBusy && activeRunId == id)
                && (finishedRuns.contains(id) || turnClosures.contains { $0.runId == id })
        } ?? false
        let finish = event.kind == .turnFinished ? tryDecode(TurnFinishedPayload.self, from: event) : nil
        if event.kind == .turnFinished {
            // Snapshot/live overlap must not seal or reconcile another turn's draft.
            if alreadyFinished {
                if let run, let closure = finish?.closure,
                   closure.runId == run, retainTurnClosure(closure)
                {
                    rebuildTranscript()
                }
                return
            }
            if let expected = finish?.turnId, let turnId, expected != turnId {
                return
            }
            if let activeRunId, let run, activeRunId != run {
                return
            }
            if activeRunId == nil, isBusy, run == previousStartRunId, run != nil {
                return
            }
        }
        if event.kind == .toolActivity {
            guard isBusy, run != nil else { return }
            if let turn = event.turn, turn > 0, turnCount > 0, turn != turnCount {
                return
            }
        }
        switch event.kind {
        case .modelRequestStarted, .modelTextDelta, .modelReasoningDelta, .modelToolCallDelta,
             .modelResponseCompleted, .modelRequestFailed, .modelRequestRetrying,
             .toolPrepared, .toolStarted, .toolActivity, .toolCompleted, .toolProgress, .runPhaseChanged,
             .approvalRequested, .questionAsked:
            if let run {
                guard !alreadyFinished, run != previousStartRunId,
                      activeRunId == nil || activeRunId == run else { return }
                if isBusy, activeRunId == nil {
                    activeRunId = run
                    bindProcessRun(run)
                    updateProjectedRows()
                }
            }
        case .runCancelled, .runCancelRequested, .runtimeFatal:
            if alreadyFinished || (run != nil && activeRunId != nil && run != activeRunId)
                || (run != nil && run == previousStartRunId)
            {
                return
            }
        default:
            break
        }
        switch event.kind {
        case .modelTextDelta, .modelReasoningDelta, .modelToolCallDelta:
            break // buffered below; applied at display cadence
        default:
            flushPendingDeltas()
        }
        switch event.kind {
        case .turnStarted, .modelRequestStarted, .modelResponseCompleted,
             .toolPrepared, .toolStarted, .toolActivity, .toolCompleted,
             .approvalRequested, .approvalResolved, .questionAsked, .questionAnswered,
             .contextCompacted, .modelRequestFailed, .modelRequestRetrying, .runCancelRequested, .turnFinished,
             .subagentStarted, .subagentFinished, .budgetUpdated:
            activityGeneration += 1
        default:
            break
        }
        switch event.kind {
        case .turnStarted:
            let payload = tryDecode(TurnStartedPayload.self, from: event)
            previousStartRunId = run
            activeRunId = nil
            resetLiveActivity()
            resetCurrentProcess()
            let startedTurn = payload?.turnId.flatMap { $0.isEmpty ? nil : $0 }
            currentProcessID = Self.provisionalProcessID()
            livePhase = .preparing
            turnFeedback = nil
            dismissedTurnFailure = nil
            applyingSnapshot = true
            state = .running
            turnId = startedTurn
            turnCount = payload?.turnIndex ?? event.turn ?? turnCount
            if queueRevision == nil {
                let relayedSteers = pendingPrompts.contains { !$0.waitsForNextTurn }
                pendingPrompts.removeAll { !$0.waitsForNextTurn }
                if !relayedSteers, let prompt = payload?.prompt,
                   pendingPrompts.first?.text == prompt
                {
                    pendingPrompts.removeFirst()
                }
            }
            // Only questions still use a live-only receipt. Approval results
            // stay attached to the tools from earlier turns.
            questionReceipts = []
            pendingApprovals = []
            approvalSubmissions = [:]
            clearPendingQuestions()
            var parts: [ContentPart] = []
            if let prompt = payload?.prompt, !prompt.isEmpty {
                parts.append(.text(prompt))
            }
            parts.append(contentsOf: (payload?.images ?? []).map(ContentPart.artifact))
            if !parts.isEmpty {
                let promptID = "local-\(event.sequence)"
                currentProcessPromptID = promptID
                messages.append(Message(
                    id: promptID, role: .user,
                    status: .final, parts: parts, createdAt: nil,
                ))
            }
            draft = DraftTurn(turnIndex: payload?.turnIndex)
            closingReview = nil
            applyingSnapshot = false
            rebuildTranscript()

        case .runPhaseChanged:
            guard state != .cancelling, let phase = tryDecode(RunPhaseChangedPayload.self, from: event)?.phase,
                  phase != .unknown else { return }
            livePhase = phase
            if phase != .callingModel {
                liveRetry = nil
            }
            state = phase == .awaitingApproval ? .awaitingApproval : .running

        case .modelRequestStarted:
            livePhase = .callingModel
            liveRetry = nil
            let payload = tryDecode(ModelRequestStartedPayload.self, from: event)
            if draft == nil {
                draft = DraftTurn()
            }
            // A request uses the current turn's captured model, not necessarily the next-turn selection.
            draft?.beginRequest(payload?.requestId)

        case .modelTextDelta:
            if let payload = tryDecode(ModelDeltaPayload.self, from: event) {
                observeModelOutput()
                deltaBuffer.append(.text(payload.delta))
                scheduleDeltaFlush()
            }

        case .modelReasoningDelta:
            if let payload = tryDecode(ModelDeltaPayload.self, from: event) {
                observeModelOutput()
                deltaBuffer.append(.reasoning(payload.delta))
                scheduleDeltaFlush()
            }

        case .modelToolCallDelta:
            if let payload = tryDecode(ModelToolCallDeltaPayload.self, from: event) {
                observeModelOutput()
                deltaBuffer.append(.toolArgs(
                    index: payload.toolIndex,
                    name: payload.toolName,
                    toolId: payload.toolId,
                    arguments: payload.arguments,
                ))
                scheduleDeltaFlush()
            }

        case .modelResponseCompleted:
            livePhase = .unknown // response committed; the next phase is not known yet
            liveRetry = nil
            let payload = tryDecode(ModelResponseCompletedPayload.self, from: event)
            if draft == nil {
                draft = DraftTurn()
            }
            draft?.completeResponse(canonicalText: payload?.text)
            if let input = payload?.inputTokens, let output = payload?.outputTokens {
                usage = Usage(
                    turns: usage?.turns, toolCalls: usage?.toolCalls,
                    inputTokens: input, outputTokens: output,
                    cachedInputTokens: usage?.cachedInputTokens,
                    contextTokens: usage?.contextTokens,
                    reasoningTokens: usage?.reasoningTokens,
                    costUsd: usage?.costUsd,
                )
            }

        case .toolPrepared:
            if let payload = tryDecode(ToolPreparedPayload.self, from: event) {
                materializeTool(payload)
            }

        case .toolStarted:
            if let payload = tryDecode(ToolStartedPayload.self, from: event) {
                updateTool(payload.callId, name: payload.toolName) {
                    if $0.status == .prepared {
                        $0.status = .scheduled
                    }
                }
            }

        case .toolActivity:
            if let payload = tryDecode(ToolActivityPayload.self, from: event), !payload.callId.isEmpty {
                applyToolActivity(payload, at: event.time)
            }

        case .toolCompleted:
            if let payload = tryDecode(ToolCompletedPayload.self, from: event) {
                // A durable completion also closes activity if its transient end frame was lost.
                executingTools.removeAll { $0.callId == payload.callId }
                updateTool(payload.callId, name: payload.toolName) { tool in
                    tool.status = ToolCallState.Status(from: payload.status)
                    tool.durationMs = payload.durationMs
                    tool.preview = payload.preview
                    tool.errorCode = payload.errorCode
                    tool.errorMessage = payload.errorMessage
                    tool.artifacts = payload.artifacts ?? []
                }
            }
            onFileActivity?()

        case .approvalRequested:
            if var request = tryDecode(ApprovalRequestedPayload.self, from: event),
               !pendingApprovals.contains(where: { $0.approvalId == request.approvalId }),
               !approvalResults.contains(where: { $0.approvalId == request.approvalId && $0.reviewer != .autoReview })
            {
                request.runId = run ?? activeRunId
                pendingApprovals.append(request)
                if state != .cancelling {
                    state = .awaitingApproval
                }
                rebuildTranscript()
                onTurnActivity?()
            }

        case .approvalResolved:
            if var result = tryDecode(ApprovalResolvedPayload.self, from: event),
               !result.approvalId.isEmpty, result.decision == "allow" || result.decision == "deny"
            {
                result.runId = run ?? result.runId
                if result.reviewer != .autoReview {
                    if let request = pendingApprovals.first(where: { $0.approvalId == result.approvalId }) {
                        // A legacy echo may omit call_id; only its exact request
                        // can fill it in. Never clear a waiter on conflicting evidence.
                        guard result.callId == nil || result.callId == request.callId,
                              result.runId == nil || request.runId == nil || result.runId == request.runId
                        else { return }
                        result.callId = result.callId ?? request.callId
                        result.runId = result.runId ?? request.runId
                        pendingApprovals.removeAll { $0.approvalId == result.approvalId }
                        approvalSubmissions.removeValue(forKey: result.approvalId)
                    }
                }
                recordApprovalResult(result)
                if !alreadyFinished, result.runId == nil || activeRunId == nil || result.runId == activeRunId,
                   pendingApprovals.isEmpty, state == .awaitingApproval
                {
                    state = .running
                }
                rebuildTranscript()
                onTurnActivity?()
            }

        case .questionAsked:
            if let payload = tryDecode(QuestionAskedPayload.self, from: event),
               !pendingQuestions.contains(where: { $0.id == payload.questionId })
            {
                pendingQuestions.append(PendingRequest.Question(
                    id: payload.questionId, text: payload.text,
                    options: payload.options, allowMultiple: payload.allowMultiple,
                ))
            }

        case .questionAnswered:
            if let payload = tryDecode(QuestionAnsweredPayload.self, from: event) {
                pendingQuestions.removeAll { $0.id == payload.questionId }
                questionDrafts.removeValue(forKey: payload.questionId)
                questionAnswerErrors.removeValue(forKey: payload.questionId)
                questionSubmissions.removeValue(forKey: payload.questionId)
                // WebUI collapseQuestion: the card folds into a notice;
                // a locally supplied answer's summary rides along.
                let summary = localAnswerSummaries.removeValue(forKey: payload.questionId)
                if !questionReceipts.contains(where: { $0.id == payload.questionId }) {
                    questionReceipts.append(QuestionReceipt(
                        id: payload.questionId, skipped: payload.skipped ?? false, summary: summary, runId: event.runId,
                    ))
                }
            }

        case .budgetUpdated:
            if let payload = tryDecode(BudgetUpdatedPayload.self, from: event) {
                usage = Usage(
                    turns: payload.turns ?? usage?.turns,
                    toolCalls: payload.toolCalls ?? usage?.toolCalls,
                    inputTokens: payload.inputTokens ?? usage?.inputTokens,
                    outputTokens: payload.outputTokens ?? usage?.outputTokens,
                    cachedInputTokens: payload.cachedInputTokens ?? usage?.cachedInputTokens,
                    contextTokens: payload.contextTokens ?? usage?.contextTokens,
                    reasoningTokens: usage?.reasoningTokens,
                    costUsd: usage?.costUsd,
                )
                // NOTE: budget.updated's context_tokens is the CUMULATIVE
                // consumption counter (statusbar in/out), not the live
                // window occupancy — feeding it into the gauge pinned it
                // at 100% after every submitted turn. Only snapshot,
                // context.usage and context.compacted move occupancy.
            }

        case .usageUpdated:
            break // budget.updated is the richer source; both fire per turn

        case .contextUsage:
            if let payload = tryDecode(ContextUsagePayload.self, from: event) {
                occupancy = payload.occupancyTokens
            }

        case .contextCompacted:
            if let payload = tryDecode(ContextCompactedPayload.self, from: event) {
                if let after = payload.estTokensAfter {
                    occupancy = after
                }
                addNotice("上下文已压缩（\(formatTokens(payload.estTokensBefore)) → \(formatTokens(payload.estTokensAfter)) Token）")
            }

        case .budgetNotice:
            if let payload = tryDecode(BudgetNoticePayload.self, from: event) {
                addNotice(payload.text)
            }

        case .planUpdated:
            setPlan(tryDecode(PlanPayload.self, from: event))

        case .reasoningChanged:
            if let payload = tryDecode(ReasoningChangedPayload.self, from: event) {
                mergeModelSettings(at: event.sequence) { settings in
                    if let model = payload.model {
                        settings.model = model
                    }
                    settings.setReasoning(
                        payload.effective?.label, overridden: payload.overridden == true, fallbackFrom: payload.fallbackFrom,
                    )
                }
            }

        case .steerQueued:
            guard let payload = tryDecode(SteerQueuedPayload.self, from: event) else {
                requestResync(epoch: loopEpoch)
                return
            }
            if let id = payload.id, let revision = payload.revision {
                guard advanceQueueRevision(to: revision) else { return }
                guard !pendingPrompts.contains(where: { $0.id == id }) else { return }
                insertQueuedPrompt(QueuedPrompt(id: id, text: payload.text, followup: payload.queue == "followup"))
            } else if queueRevision == nil {
                insertQueuedPrompt(QueuedPrompt(id: "legacy-event-\(event.sequence)", text: payload.text, followup: payload.queue == "followup"))
            }

        case .steerDequeued:
            guard let payload = tryDecode(SteerDequeuedPayload.self, from: event) else {
                requestResync(epoch: loopEpoch)
                return
            }
            guard advanceQueueRevision(to: payload.revision) else { return }
            let ids = Set(payload.ids)
            pendingPrompts.removeAll { ids.contains($0.id) }

        case .steerInjected:
            if let payload = tryDecode(SteerInjectedPayload.self, from: event) {
                if queueRevision == nil,
                   let index = pendingPrompts.firstIndex(where: { !$0.waitsForNextTurn && $0.text == payload.text })
                {
                    pendingPrompts.remove(at: index)
                }
                let id = payload.messageId ?? "local-\(event.sequence)"
                guard !messages.contains(where: { $0.id == id }) else { return }
                var metadata = ["kind": "steer"]
                if let run {
                    metadata["run_id"] = run
                }
                messages.append(Message(
                    id: id, role: .user, status: .final, parts: [.text(payload.text)],
                    createdAt: event.time, metadata: metadata,
                ))
            }

        case .subagentStarted:
            if let payload = tryDecode(SubagentStartedPayload.self, from: event) {
                updateTool(payload.callId, name: "subagent") { $0.subagentTask = payload.task }
            }

        case .subagentFinished:
            if let payload = tryDecode(SubagentFinishedPayload.self, from: event) {
                updateTool(payload.callId, name: "subagent") { $0.subagentOutcome = payload.outcome }
            }

        case .subagentProgress, .toolProgress:
            break // progress ticks: not rendered (yet)

        case .modelRequestRetrying:
            if let retry = tryDecode(ModelRetryPayload.self, from: event) {
                let now = Date()
                let retryAt = retry.waitMs.map {
                    min(event.time ?? now, now).addingTimeInterval(Double(max(0, $0)) / 1000)
                }
                liveRetry = .retrying(rateLimited: retry.code == "rate_limited", retryAt: retryAt)
            }

        case .modelRequestFailed:
            livePhase = .unknown
            liveRetry = nil
            // A request can fail before forced compaction and a retry in the
            // same turn. Only turn.finished closes the turn's activity.
            draft?.sealAll()

        case .runCancelRequested:
            if let expected = tryDecode(RunCancelRequestedPayload.self, from: event)?.turnId,
               let turnId, expected != turnId
            {
                return
            }
            state = .cancelling

        case .turnFinished:
            // The server publishes run.completed/run.cancelled BEFORE turn.finished.
            // Only this final boundary warrants a snapshot; do not spawn a task
            // that can finish after a newer turn.started and erase its draft.
            draft?.sealAll()
            resetLiveActivity()
            if finish?.cancelled == true {
                turnFeedback = .cancelled
            } else if turnFeedback == nil, let error = finish?.error, !error.isEmpty {
                setTurnFailure(error)
            }
            if currentProcessID != nil {
                let finishedRun = run ?? activeRunId
                if let finishedRun {
                    bindProcessRun(finishedRun)
                }
                let duration = finish?.closure.flatMap { $0.runId == finishedRun ? $0.durationMs : nil }
                closingProcess = ClosingProcess(runId: finishedRun, durationMs: duration)
            }
            if let run {
                if let changes = finish?.changes, !changes.isEmpty {
                    closingReview = TurnSummary(
                        runId: run, turn: event.turn ?? turnCount, cancelled: turnFeedback == .cancelled,
                        failed: !(finish?.error ?? "").isEmpty, changes: changes,
                    )
                }
                if let closure = finish?.closure, closure.runId == run {
                    retainTurnClosure(closure)
                }
                finishedRuns.removeAll { $0 == run }
                finishedRuns.append(run)
                if finishedRuns.count > TurnProcessState.maximumRuns {
                    finishedRuns.removeFirst()
                }
            }
            previousStartRunId = nil
            activeRunId = nil
            pendingApprovals = []
            approvalSubmissions = [:]
            clearPendingQuestions()
            state = .idle
            turnRefreshRequested = true
            reconcileNeeded = true
            onTurnActivity?()
            onFileActivity?()

        case .runCancelled:
            turnFeedback = .cancelled
            dismissedTurnFailure = nil

        case .runCompleted:
            break // turn.finished follows with the final canonical projection

        case .sessionClosed:
            resetLiveActivity()
            resetCurrentProcess()
            pendingApprovals = []
            approvalSubmissions = [:]
            clearPendingQuestions()
            state = .closed

        case .sessionTitled:
            // The title sidecar persisted the generated title: the
            // sidebar/header read it off the session list, so this is
            // just a refresh nudge (WebUI: session.titled → refreshSessions).
            onTurnActivity?()

        case .runtimeWarning:
            if let payload = tryDecode(RuntimeMessagePayload.self, from: event) {
                addNotice(payload.message)
            }

        case .runtimeFatal:
            if let payload = tryDecode(RuntimeMessagePayload.self, from: event) {
                if payload.message.hasPrefix("run failed") {
                    let reason = payload.message.hasPrefix("run failed: ")
                        ? String(payload.message.dropFirst("run failed: ".count)) : payload.message
                    setTurnFailure(reason)
                } else {
                    addNotice(payload.message)
                }
            }

        case .sessionOpened, .unknown:
            break
        }
    }

    private func observeModelOutput() {
        // A retry of the same request does not emit another request_started.
        if liveRetry != nil {
            liveRetry = nil
        }
        if livePhase != .callingModel {
            livePhase = .callingModel
        }
    }

    private func applyToolActivity(_ activity: ToolActivityPayload, at time: Date?) {
        let current = draft?.tool(callId: activity.callId)
        if activity.running {
            guard current?.status.isTerminal != true, current?.status != .awaitingResult,
                  !executingTools.contains(where: { $0.callId == activity.callId }) else { return }
            let now = Date()
            executingTools.append(LiveTurnActivity.Execution(
                callId: activity.callId, name: activity.toolName, target: current?.target,
                startedAt: min(time ?? now, now),
            ))
            livePhase = .executingTools
            liveRetry = nil
            updateTool(activity.callId, name: activity.toolName) { $0.status = .running }
        } else {
            executingTools.removeAll { $0.callId == activity.callId }
            if livePhase == nil {
                livePhase = .executingTools
            }
            if let current, !current.status.isTerminal {
                draft?.updateTool(callId: activity.callId, name: activity.toolName) { $0.status = .awaitingResult }
            }
        }
    }

    // MARK: Queue projection

    private static func legacyQueue(_ texts: [String]?, followup: Bool) -> [QueuedPrompt] {
        (texts ?? []).enumerated().map { index, text in
            QueuedPrompt(id: "legacy-\(followup)-\(index)", text: text, followup: followup)
        }
    }

    private func insertQueuedPrompt(_ prompt: QueuedPrompt) {
        // Match the server's delivery order (next-step first, then FIFO
        // followups), including across a reconnect to a snapshot.
        let insertAt = prompt.waitsForNextTurn ? nil : pendingPrompts.firstIndex(where: \.waitsForNextTurn)
        pendingPrompts.insert(prompt, at: insertAt ?? pendingPrompts.endIndex)
    }

    private func advanceQueueRevision(to revision: UInt64) -> Bool {
        let previous = queueRevision ?? 0
        guard revision > previous else { return false }
        guard revision - previous == 1 else {
            requestResync(epoch: loopEpoch)
            return false
        }
        queueRevision = revision
        return true
    }

    // MARK: Draft helpers

    private func setPlan(_ next: PlanPayload?) {
        let active = next?.items.isEmpty == true ? nil : next
        if plan == nil, active != nil {
            planIdentity = UUID()
        }
        plan = active
    }

    private func materializeTool(_ payload: ToolPreparedPayload) {
        if draft == nil {
            draft = DraftTurn()
        }
        if let activeRunId {
            draft?.runId = activeRunId
        }
        // Entering the tool phase = thinking is over (tool-call
        // responses may not carry response_completed — WebUI parity).
        draft?.sealReasoning()
        // Match a pending argument stream: prefer exact tool_id, else an
        // unmaterialized entry with the same tool name.
        var arguments = ""
        if let match = draft?.pendingArgs.first(where: { $0.value.toolId == payload.callId }) {
            arguments = match.value.arguments
            draft?.pendingArgs[match.key]?.materialized = true
        } else if let match = draft?.pendingArgs.first(where: {
            !$0.value.materialized && $0.value.name == payload.toolName
        }) {
            arguments = match.value.arguments
            draft?.pendingArgs[match.key]?.materialized = true
        }

        if var existing = draft?.tool(callId: payload.callId) {
            existing.name = payload.toolName
            existing.target = payload.target ?? existing.target
            existing.diff = payload.diff ?? existing.diff
            draft?.upsertTool(existing)
        } else {
            draft?.upsertTool(ToolCallState(
                id: payload.callId, name: payload.toolName, arguments: arguments,
                risk: payload.risk, target: payload.target, diff: payload.diff,
            ))
        }
        syncDraftApprovals()
    }

    private func updateTool(
        _ callId: String, name: String, mutate: (inout ToolCallState) -> Void,
    ) {
        if draft == nil {
            draft = DraftTurn(runId: activeRunId)
        }
        let needsApprovalSync = draft?.toolModels[callId] == nil || draft?.runId != activeRunId
        if let activeRunId {
            draft?.runId = activeRunId
        }
        draft?.updateTool(callId: callId, name: name, mutate: mutate)
        if needsApprovalSync {
            syncDraftApprovals()
        }
    }

    private func tryDecode<T: Decodable>(_: T.Type, from event: RuntimeEvent) -> T? {
        guard let payload = event.payload else { return nil }
        return try? payload.decoded(as: T.self, using: LoomJSON.decoder)
    }

    private func formatTokens(_ value: Int64?) -> String {
        guard let value else { return "?" }
        if value >= 1000 {
            return String(format: "%.1fk", Double(value) / 1000)
        }
        return "\(value)"
    }
}

extension ToolCallState.Status {
    init(from wire: ToolCompletedPayload.Status) {
        switch wire {
        case .success: self = .success
        case .error: self = .error
        case .timeout: self = .timeout
        case .cancelled: self = .cancelled
        case .unknown: self = .unknown
        }
    }
}
