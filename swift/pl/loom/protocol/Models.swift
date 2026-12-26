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

// MARK: - Shared JSON plumbing

/// Go's time.Time marshals as RFC3339, sometimes with nanoseconds — the
/// system ISO8601 formatter rejects fractional digits, so parse by hand.
enum LoomJSON {
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = LoomJSON.parseRFC3339(raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "invalid RFC3339 date: \(raw)",
            )
        }
        return d
    }()

    static let encoder = JSONEncoder()

    private static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parseRFC3339(_ raw: String) -> Date? {
        withFraction.date(from: raw) ?? plain.date(from: raw)
    }
}

// MARK: - Error model (internal/server/errors.go)

struct APIErrorBody: Decodable, Sendable {
    struct Detail: Decodable, Sendable {
        let code: String
        let message: String
        let state: String?
    }

    let error: Detail
}

enum LoomAPIError: Error, LocalizedError, Sendable {
    case http(status: Int, code: String?, message: String?)
    case transport(String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case let .http(status, code, message):
            if let code, let message {
                return "\(code) (\(status)): \(message)"
            }
            return "HTTP \(status)"
        case let .transport(m): return m
        case let .decoding(m): return m
        }
    }
}

// MARK: - Session approval mode

enum SessionApprovalMode: String, Codable, CaseIterable, Sendable {
    case requestApproval = "request-approval"
    case autoReview = "auto-review"
    case fullAccess = "full-access"
}

struct SessionApprovalModeResponse: Decodable, Equatable, Sendable {
    let mode: SessionApprovalMode
    let fullAccessAllowed: Bool

    enum CodingKeys: String, CodingKey {
        case mode
        case fullAccessAllowed = "full_access_allowed"
    }
}

// MARK: - Meta

struct MetaVersion: Decodable, Sendable {
    let protocolField: Int
    let version: String
    let instance: String?

    enum CodingKeys: String, CodingKey {
        case protocolField = "protocol"
        case version, instance
    }
}

struct MetaModels: Decodable, Sendable {
    let models: [ModelInfo]
    let `default`: String?

    struct ModelInfo: Decodable, Sendable, Hashable, Identifiable {
        let provider: String
        let name: String
        let contextWindow: Int?
        let reasoning: ReasoningOptions?
        var modalities: [String]? = nil

        var id: String {
            "\(provider)/\(name)"
        }

        var supportsImageInput: Bool {
            modalities?.contains("image") == true
        }

        enum CodingKeys: String, CodingKey {
            case provider, name, reasoning, modalities
            case contextWindow = "context_window"
        }
    }

    struct ReasoningOptions: Decodable, Sendable, Hashable {
        let levels: [String]
        let defaultEffort: String?
        let disablesThinking: Bool?

        enum CodingKeys: String, CodingKey {
            case levels
            case defaultEffort = "default_effort"
            case disablesThinking = "disables_thinking"
        }
    }
}

// MARK: - Sessions

struct SessionSummary: Decodable, Sendable, Identifiable, Hashable {
    let id: String
    /// Persisted event-log version; unlike turn_count, it survives a server restart.
    let version: Int64?
    let createdAt: Date?
    let updatedAt: Date?
    let workspaceId: String?
    let state: String?
    let modelName: String?
    let turnCount: Int?
    let title: String?
    let parentSessionId: String?
    let hasShare: Bool?

    var isUnusedAndPrivate: Bool {
        // turn_count may be omitted or reset on resume. And without a confirmed
        // private session, a reused chat could publish its next prompt to an old link.
        version == 0 && (turnCount ?? 0) == 0 && (title ?? "").isEmpty
            && (parentSessionId ?? "").isEmpty && hasShare == false
    }

    enum CodingKeys: String, CodingKey {
        case id, version
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case workspaceId = "workspace_id"
        case state
        case modelName = "model_name"
        case turnCount = "turn_count"
        case title
        case parentSessionId = "parent_session_id"
        case hasShare = "has_share"
    }
}

struct SessionListResponse: Decodable, Sendable {
    let sessions: [SessionSummary]
    let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case sessions
        case nextCursor = "next_cursor"
    }
}

struct CreateSessionResponse: Decodable, Sendable {
    let sessionId: String
    let state: String
    let workspaceId: String?

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case state
        case workspaceId = "workspace_id"
    }
}

// MARK: - Message projection (internal/domain/message.go)

enum MessageRole: String, Decodable, Sendable {
    case system, user, assistant, unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MessageRole(rawValue: raw) ?? .unknown
    }
}

enum MessageStatus: String, Decodable, Sendable {
    case draft, final, interrupted, unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MessageStatus(rawValue: raw) ?? .unknown
    }
}

/// ContentPart tagged union (message.go:132-151): discriminator `kind`,
/// the remaining fields are per-kind optionals.
enum ContentPart: Decodable, Sendable, Equatable {
    case text(String)
    case reasoning(Reasoning)
    case toolCall(ToolCall)
    case toolResult(ToolResult)
    case artifact(Artifact)
    case image(ImageContent)
    case unknown

    struct Reasoning: Decodable, Sendable, Equatable {
        let text: String?
        let redacted: Bool?
        let durationMs: Int64?

        enum CodingKeys: String, CodingKey {
            case text, redacted
            case durationMs = "duration_ms"
        }
    }

    struct ToolCall: Decodable, Sendable, Equatable {
        let id: String
        let name: String
        let arguments: JSONValue?
    }

    struct ToolResult: Decodable, Sendable, Equatable {
        let callId: String
        let status: String
        let content: [ContentPart]?
        let error: ResultError?
        /// Wall-clock span (domain.ToolResult started_at/finished_at) —
        /// the WebUI's histCompletion derives duration_ms from these.
        let startedAt: Date?
        let finishedAt: Date?
        var metadata: [String: String]?

        struct ResultError: Decodable, Sendable, Equatable {
            let code: String
            let message: String
        }

        /// Execution wall time in milliseconds (WebUI histCompletion).
        var durationMs: Int64? {
            guard let startedAt, let finishedAt else { return nil }
            let ms = Int64(finishedAt.timeIntervalSince(startedAt) * 1000)
            return ms >= 0 ? ms : nil
        }

        enum CodingKeys: String, CodingKey {
            case callId = "call_id"
            case status, content, error, metadata
            case startedAt = "started_at"
            case finishedAt = "finished_at"
        }
    }

    struct Artifact: Decodable, Sendable, Equatable {
        let id: String
        let size: Int64?
        let mediaType: String?
        /// Part-level display flags (domain/message.go: ModelOnly /
        /// PresentOnly). They live on the part object — siblings of the
        /// nested `artifact` payload — so ContentPart's decoder injects
        /// them after decoding the ref. view_image marks its artifact
        /// model_only (display channels must NOT render it);
        /// present_image marks it present_only (display-only).
        var modelOnly = false
        var presentOnly = false

        enum CodingKeys: String, CodingKey {
            case id, size
            case mediaType = "media_type"
        }
    }

    struct ImageContent: Decodable, Sendable, Equatable {
        let mediaType: String
        let data: String

        enum CodingKeys: String, CodingKey {
            case mediaType = "media_type"
            case data
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind, text, reasoning
        case toolCall = "tool_call"
        case toolResult = "tool_result"
        case artifact, image
        case modelOnly = "model_only"
        case presentOnly = "present_only"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decodeIfPresent(String.self, forKey: .kind) {
        case "text":
            self = try .text(c.decodeIfPresent(String.self, forKey: .text) ?? "")
        case "reasoning":
            self = try .reasoning(c.decode(Reasoning.self, forKey: .reasoning))
        case "tool_call":
            self = try .toolCall(c.decode(ToolCall.self, forKey: .toolCall))
        case "tool_result":
            self = try .toolResult(c.decode(ToolResult.self, forKey: .toolResult))
        case "artifact_ref":
            var artifact = try c.decode(Artifact.self, forKey: .artifact)
            artifact.modelOnly = try c.decodeIfPresent(Bool.self, forKey: .modelOnly) ?? false
            artifact.presentOnly = try c.decodeIfPresent(Bool.self, forKey: .presentOnly) ?? false
            self = .artifact(artifact)
        case "image":
            self = try .image(c.decode(ImageContent.self, forKey: .image))
        default:
            self = .unknown
        }
    }
}

struct Message: Decodable, Sendable, Identifiable, Equatable {
    let id: String
    let role: MessageRole
    let status: MessageStatus?
    let parts: [ContentPart]
    let createdAt: Date?
    /// Agent-loop stamps (domain.Message.Metadata); `run_id` keys the
    /// message to its turn's file-change summary (WebUI transcript.ts).
    /// `var` (not `let`) so the memberwise init defaults it to nil —
    /// hand-built messages in tests stay source-compatible.
    var metadata: [String: String]?
    /// Durable message sequence used by Maze nodes, not the event-stream cursor.
    var sequence: Int64?

    /// Synthetic user messages are process instructions, not new user turns.
    /// Metadata is decoded intact, including both run_id and kind.
    var isInternalContinuation: Bool {
        role == .user && ["plan_reconcile", "goal_continue", "budget_wrapup"].contains(metadata?["kind"] ?? "")
    }

    var isSteering: Bool {
        role == .user && metadata?["kind"] == "steer"
    }

    var opensTurn: Bool {
        role == .user && !isInternalContinuation && !isSteering
    }

    enum CodingKeys: String, CodingKey {
        case id, role, status, parts, metadata, sequence
        case createdAt = "created_at"
    }
}

// MARK: - Execution maze (GET /v1/sessions/{id}/maze)

struct MazeData: Decodable, Sendable {
    let tmax: Double
    let lanes: [MazeLane]
}

struct MazeLane: Decodable, Sendable {
    let key: String
    let sessionId: String
    let title: String?
    let model: String?
    let main: [MazeNode]
    let detours: [MazeNode]
    let stats: MazeStats

    enum CodingKeys: String, CodingKey {
        case key, title, model, main, detours, stats
        case sessionId = "session_id"
    }
}

struct MazeStats: Decodable, Sendable {
    let steps: Int
    let tools: Int
    let rz: Int
    let rzMs: Int64?
    let inTok: Int64
    let rzTok: Int64
    let outTok: Int64
    let t: Double
    let main: Int
    let detours: Int

    enum CodingKeys: String, CodingKey {
        case steps, tools, rz, t, main, detours
        case rzMs = "rz_ms"
        case inTok = "in_tok"
        case rzTok = "rz_tok"
        case outTok = "out_tok"
    }
}

enum MazeVerdict: String, Decodable, Sendable {
    case ok, answer, error, deadend, retry, pending
}

struct MazeNode: Decodable, Sendable, Identifiable {
    let step: Int
    let turn: Int
    let s: Double
    let e: Double
    let tools: [MazeTool]
    let rz: Int
    let rzTxt: String?
    let rzMs: Int64?
    let inTok: Int64?
    let rzTok: Int64?
    let outTok: Int64?
    let v: MazeVerdict
    let why: String?
    let sub: Bool?
    let label: String?
    let attach: Int?
    /// Anchors the trace jump to the assistant message sequence
    /// (0 = no anchor; WebUI MazeView gates its locate button on it).
    let msgSeq: Int64?
    let retries: Int?
    let live: Bool?

    var id: Int {
        step
    }

    enum CodingKeys: String, CodingKey {
        case step, turn, s, e, tools, rz, v, why, sub, label, attach, retries, live
        case rzTxt = "rz_txt"
        case rzMs = "rz_ms"
        case inTok = "in_tok"
        case rzTok = "rz_tok"
        case outTok = "out_tok"
        case msgSeq = "msg_seq"
    }
}

enum MazeToolPhase: String, Sendable {
    case pending, queued, running
    case awaitingApproval = "awaiting_approval"
    case autoReviewing = "auto_reviewing"
    case awaitingResult = "awaiting_result"
}

struct MazeTool: Decodable, Sendable, Identifiable {
    let name: String
    let args: String
    let argsFull: String?
    let s: Double
    let e: Double?
    let dur: Double
    let res: String
    let resFull: String?
    let v: MazeVerdict
    let why: String?
    let callId: String
    let status: String?
    let childId: String?
    private let rawPhase: String?

    var id: String {
        callId
    }

    var phase: MazeToolPhase? {
        rawPhase.flatMap(MazeToolPhase.init(rawValue:))
    }

    /// An open execution bar requires proof that a worker actually started.
    /// A durable start alone may be the intent for a queued call.
    func executionSpan(asOf stepEnd: Double) -> ClosedRange<Double>? {
        guard let end = e ?? (phase == .running ? stepEnd : nil) else { return nil }
        return s ... max(s, end)
    }

    enum CodingKeys: String, CodingKey {
        case name, args, s, e, dur, res, v, why, status
        case rawPhase = "phase"
        case argsFull = "args_full"
        case resFull = "res_full"
        case callId = "call_id"
        case childId = "child_id"
    }
}

// MARK: - Turn summary (internal/app/turn_summary.go)

/// One write-tool file mutation within a finished turn
/// (runtimeevent.TurnFileChange): the first mutation of a path
/// establishes it (`created` = the file did not exist before the
/// turn), later ones only bump the edit count.
struct TurnFileChange: Decodable, Sendable, Equatable {
    let path: String
    let created: Bool?
    let edits: Int
    /// Post-mutation size of the LAST change (0 for old events).
    let size: Int64?
}

/// The review-oriented projection of one finished turn (snapshot
/// .turn_summaries; server-derived from the file.changed ledger, cap
/// 400): which files the turn's write tools touched. run_cmd writes
/// (sed/tee) bypass the ledger by design.
/// Explicit terminal contract; absent or unknown fields never imply success.
struct TurnClosure: Decodable, Sendable, Equatable {
    var runId: String? = nil
    var outcome: String? = nil
    var finalAnswerMessageIds: [String]? = nil
    var durationMs: Int64? = nil

    enum CodingKeys: String, CodingKey {
        case runId = "run_id"
        case outcome
        case finalAnswerMessageIds = "final_answer_message_ids"
        case durationMs = "duration_ms"
    }

    func hasSameTerminal(as other: Self) -> Bool {
        runId == other.runId && outcome == other.outcome
            && (finalAnswerMessageIds ?? []) == (other.finalAnswerMessageIds ?? [])
    }
}

struct TurnSummary: Decodable, Sendable, Equatable {
    let runId: String?
    let turn: Int?
    let cancelled: Bool?
    let failed: Bool?
    let changes: [TurnFileChange]?

    enum CodingKeys: String, CodingKey {
        case runId = "run_id"
        case turn, cancelled, failed, changes
    }
}

/// Per-path review data of one run (GET /v1/sessions/{id}/runs/{runID}
/// /changes — app.RunFileStat): the ledger's before-content compared
/// against the file's CURRENT workspace content, no git involved.
struct RunFileStat: Decodable, Sendable, Equatable {
    let path: String
    let created: Bool?
    let edits: Int?
    /// -1 when the ledger never captured the content.
    let beforeSize: Int
    /// -1 when the file no longer exists or is unreadable.
    let afterSize: Int64
    let added: Int
    let removed: Int
    /// Real unified hunks (@@ headers, +/-/space lines); empty when
    /// identical or when notComparable explains why.
    let diff: String?
    let diffTruncated: Bool?
    /// Why the diff is unavailable (never captured / oversized /
    /// binary / unreadable); empty means the diff is trustworthy.
    let notComparable: String?

    enum CodingKeys: String, CodingKey {
        case path, created, edits
        case beforeSize = "before_size"
        case afterSize = "after_size"
        case added, removed, diff
        case diffTruncated = "diff_truncated"
        case notComparable = "not_comparable"
    }
}

struct RunChangeStatsResponse: Decodable, Sendable {
    let runId: String?
    let entries: [RunFileStat]?

    enum CodingKeys: String, CodingKey {
        case runId = "run_id"
        case entries
    }
}

/// POST /v1/sessions/{id}/runs/{runID}/revert result: paths restored
/// to their pre-turn content, turn-created files removed, conflicts
/// (external modifications overwritten — reported, never silent),
/// and unrestorable paths (content never captured).
struct RevertOutcome: Decodable, Sendable {
    let restored: [String]?
    let deleted: [String]?
    let conflicts: [String]?
    let skipped: [String]?
}

struct TranscriptPage: Decodable, Sendable {
    let sessionId: String
    let nextAfter: UInt64?
    let hasMore: Bool
    let messages: [Message]

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case nextAfter = "next_after"
        case hasMore = "has_more"
        case messages
    }
}

// MARK: - Snapshot (internal/app/controller.go)

struct Usage: Decodable, Sendable {
    let turns: Int?
    let toolCalls: Int?
    let inputTokens: Int64?
    let outputTokens: Int64?
    let cachedInputTokens: Int64?
    let contextTokens: Int64?
    let reasoningTokens: Int64?
    let costUsd: Double?

    enum CodingKeys: String, CodingKey {
        case turns
        case toolCalls = "tool_calls"
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case cachedInputTokens = "cached_input_tokens"
        case contextTokens = "context_tokens"
        case reasoningTokens = "reasoning_tokens"
        case costUsd = "cost_usd"
    }
}

enum SessionState: String, Decodable, Sendable {
    case booting, idle, running
    case awaitingApproval = "awaiting_approval"
    case cancelling, closed, fatal, unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = SessionState(rawValue: raw) ?? .unknown
    }
}

struct PendingRequest: Decodable, Sendable, Identifiable {
    let kind: Kind
    let id: String
    let approval: ApprovalRequestedPayload?
    let question: Question?

    enum Kind: String, Decodable, Sendable {
        case approval, question, unknown

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Kind(rawValue: raw) ?? .unknown
        }
    }

    struct Question: Decodable, Sendable, Equatable {
        let id: String
        let text: String
        let options: [QuestionAskedPayload.Option]
        let allowMultiple: Bool?

        enum CodingKeys: String, CodingKey {
            case id, text, options
            case allowMultiple = "allow_multiple"
        }
    }
}

struct QueuedPrompt: Decodable, Sendable, Identifiable, Equatable {
    let id: String
    let text: String
    let followup: Bool?

    var waitsForNextTurn: Bool {
        followup == true
    }
}

struct Snapshot: Decodable, Sendable {
    let state: SessionState
    let sessionId: String
    var runId: String? = nil
    let modelName: String
    let providerName: String?
    /// The session's reasoning dial (WebUI reasoning_effort / _overridden):
    /// every new session starts from the persisted process-level preference,
    /// so the composer capsule must read it here — otherwise it always falls
    /// back to the "default" label while the session runs the seeded dial.
    let reasoningEffort: String?
    let reasoningOverridden: Bool?
    let reasoningFallbackFrom: String?
    var reasoningOptions: MetaModels.ReasoningOptions? = nil
    var modelSettingsSeq: UInt64? = nil
    let contextWindow: Int?
    let window: ContextWindow?
    let occupancy: Int64?
    let workspaceRoot: String?
    let turnCount: Int
    var turnId: String? = nil
    let usage: Usage?
    let messages: [Message]?
    /// Per-turn file-change projection: each becomes the turn's
    /// closing review card (WebUI .block-turn-summary), keyed to the
    /// turn via run_id (assistant messages carry it in metadata).
    let turnSummaries: [TurnSummary]?
    var turnClosures: [TurnClosure]? = nil
    let pendingRequests: [PendingRequest]?
    var approvalResults: [ApprovalResolvedPayload]? = nil
    let pendingSteers: [String]?
    var pendingFollowups: [String]? = nil
    var pendingPrompts: [QueuedPrompt]? = nil
    var queueRevision: UInt64? = nil
    let lastError: SnapshotError?
    let plan: PlanPayload?
    /// Sub-agent child sessions are read-only for frontends (WebUI
    /// readOnly badge); the parent id renders as the badge's tooltip.
    let delegated: Bool?
    let parentSessionId: String?
    let eventSeq: UInt64

    struct SnapshotError: Decodable, Sendable {
        let stage: String?
        let code: String?
        let message: String
    }

    enum CodingKeys: String, CodingKey {
        case state
        case sessionId = "session_id"
        case runId = "run_id"
        case modelName = "model_name"
        case providerName = "provider_name"
        case reasoningEffort = "reasoning_effort"
        case reasoningOverridden = "reasoning_overridden"
        case reasoningFallbackFrom = "reasoning_fallback_from"
        case reasoningOptions = "reasoning_options"
        case modelSettingsSeq = "model_settings_seq"
        case contextWindow = "context_window"
        case window, occupancy
        case workspaceRoot = "workspace_root"
        case turnCount = "turn_count"
        case turnId = "turn_id"
        case usage, messages
        case turnSummaries = "turn_summaries"
        case turnClosures = "turn_closures"
        case pendingRequests = "pending_requests"
        case approvalResults = "approval_results"
        case pendingSteers = "pending_steers"
        case pendingFollowups = "pending_followups"
        case pendingPrompts = "pending_prompts"
        case queueRevision = "queue_revision"
        case lastError = "last_error"
        case plan
        case delegated
        case parentSessionId = "parent_session_id"
        case eventSeq = "event_seq"
    }
}

/// The session's next-turn model, context thresholds, and available reasoning levels.
struct ModelSelection: Decodable, Sendable, Equatable {
    let provider: String
    let name: String
    let contextWindow: Int?
    let window: ContextWindow?
    var reasoning: MetaModels.ReasoningOptions? = nil

    enum CodingKeys: String, CodingKey {
        case provider, name, window, reasoning
        case contextWindow = "context_window"
    }
}

/// Context window projection — the same accounting as the backend compaction
/// trigger; `effective` is the gauge's denominator (occupancy / window.effective).
struct ContextWindow: Decodable, Sendable, Equatable {
    let nominal: Int?
    let effective: Int?
    let compactTrigger: Int?
    let compactTarget: Int?

    enum CodingKeys: String, CodingKey {
        case nominal, effective
        case compactTrigger = "compact_trigger"
        case compactTarget = "compact_target"
    }
}

// MARK: - Turn control

struct PromptImage: Encodable, Sendable, Equatable {
    let mediaType: String
    let data: Data

    enum CodingKeys: String, CodingKey {
        case mediaType = "media_type"
        case data
    }
}

struct PromptResponse: Decodable, Sendable {
    let turn: Int?
    let steered: Bool?
    let queueLen: Int?
    let queueRevision: UInt64?
    let deduplicated: Bool?

    enum CodingKeys: String, CodingKey {
        case turn, steered
        case queueLen = "queue_len"
        case queueRevision = "queue_revision"
        case deduplicated
    }
}

struct StopTurnResponse: Decodable, Sendable {
    let status: SessionState
    let clearedIds: [String]?

    enum CodingKeys: String, CodingKey {
        case status
        case clearedIds = "cleared_ids"
    }
}

// MARK: - Workspaces

struct Workspace: Decodable, Sendable, Identifiable, Hashable {
    let id: String
    let name: String
    let rootPath: String
    let sessionCount: Int?
    let isDefault: Bool?

    enum CodingKeys: String, CodingKey {
        case id, name
        case rootPath = "root_path"
        case sessionCount = "session_count"
        case isDefault = "is_default"
    }
}

struct WorkspaceListResponse: Decodable, Sendable {
    let workspaces: [Workspace]
}

// MARK: - Workspace explorer (right panel)

/// One node of the workspace file tree (GET /v1/workspaces/{id}/files).
/// Paths are workspace-relative on the wire; the server confines every
/// listing to the registered root, so clients trust them as-is.
struct WorkspaceFileEntry: Decodable, Sendable, Hashable, Identifiable {
    enum Kind: String, Decodable, Sendable {
        case dir, file
    }

    let name: String
    let path: String
    let kind: Kind
    let size: Int64?
    let modTime: Date?

    var id: String {
        path
    }

    enum CodingKeys: String, CodingKey {
        case name, path, kind, size
        case modTime = "mod_time"
    }
}

struct WorkspaceFileListResponse: Decodable, Sendable {
    let path: String
    let entries: [WorkspaceFileEntry]
    let truncated: Bool?
}

/// GET /v1/workspaces/{id}/file — text content is inlined (capped
/// server-side at 256 KB); binary files answer binary=true with no
/// content at all.
struct WorkspaceFileContent: Decodable, Sendable {
    let path: String
    let size: Int64
    let truncated: Bool?
    let binary: Bool?
    let content: String?
}

/// One fuzzy-search candidate (GET /v1/workspaces/{id}/files/search).
struct WorkspaceFileMatch: Decodable, Sendable, Hashable, Identifiable {
    let path: String
    let name: String
    let kind: WorkspaceFileEntry.Kind

    var id: String {
        path
    }
}

struct WorkspaceFileSearchResponse: Decodable, Sendable {
    let query: String
    let matches: [WorkspaceFileMatch]
    let truncated: Bool?
}

/// One changed file in the git working tree. Status is a single
/// letter: M/A/D/R/T (tracked) or U (untracked); adds/dels merge the
/// staged and unstaged numstats, no_stat marks binary/untracked rows.
struct WorkspaceGitFile: Decodable, Sendable, Hashable, Identifiable {
    let path: String
    let status: String
    let staged: Bool?
    let unstaged: Bool?
    let adds: Int?
    let dels: Int?
    let noStat: Bool?

    var id: String {
        path
    }

    enum CodingKeys: String, CodingKey {
        case path, status, staged, unstaged, adds, dels
        case noStat = "no_stat"
    }
}

/// GET /v1/workspaces/{id}/git/status — a non-git workspace answers
/// is_git=false with every other field absent (not an error), so the
/// panel can hide the changes list instead of showing a failure.
struct WorkspaceGitStatus: Decodable, Sendable {
    let isGit: Bool
    let branch: String?
    let files: [WorkspaceGitFile]?
    let adds: Int?
    let dels: Int?

    enum CodingKeys: String, CodingKey {
        case branch, files, adds, dels
        case isGit = "is_git"
    }
}

/// GET /v1/workspaces/{id}/git/diff — tracked files get `git diff
/// HEAD`, untracked ones a synthesized full-addition diff; untracked
/// directories answer is_dir=true with no diff text.
struct WorkspaceGitDiff: Decodable, Sendable {
    let path: String
    let diff: String?
    let isDir: Bool?
    let untracked: Bool?
    let truncated: Bool?

    enum CodingKeys: String, CodingKey {
        case path, diff, untracked, truncated
        case isDir = "is_dir"
    }
}
