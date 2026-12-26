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

// MARK: - RuntimeEvent envelope (internal/runtimeevent/event.go)

/// The SSE `data:` payload — one RuntimeEvent per frame. `payload` stays
/// schema-less at the envelope level and is materialized per kind by the
/// store layer, keeping the client forward-compatible with new kinds and
/// new optional payload fields (SERVE_DESIGN §5.5).
struct RuntimeEvent: Decodable, Sendable {
    let version: Int
    let sequence: UInt64
    let sessionId: String
    let runId: String?
    let turn: Int?
    let time: Date?
    let kind: Kind
    let durable: Bool
    let payload: JSONValue?

    enum CodingKeys: String, CodingKey {
        case version, sequence
        case sessionId = "session_id"
        case runId = "run_id"
        case turn, time, kind, durable, payload
    }

    enum Kind: String, Decodable, Sendable {
        case sessionOpened = "session.opened"
        case sessionClosed = "session.closed"
        case sessionTitled = "session.titled"
        case turnStarted = "turn.started"
        case turnFinished = "turn.finished"
        case runPhaseChanged = "run.phase_changed"
        case runCancelRequested = "run.cancel_requested"
        case runCancelled = "run.cancelled"
        case runCompleted = "run.completed"
        case modelRequestStarted = "model.request_started"
        case modelTextDelta = "model.text_delta"
        case modelReasoningDelta = "model.reasoning_delta"
        case modelToolCallDelta = "model.tool_call_delta"
        case modelResponseCompleted = "model.response_completed"
        case modelRequestFailed = "model.request_failed"
        case modelRequestRetrying = "model.request_retrying"
        case approvalRequested = "approval.requested"
        case approvalResolved = "approval.resolved"
        case questionAsked = "question.asked"
        case questionAnswered = "question.answered"
        case toolPrepared = "tool.prepared"
        case toolStarted = "tool.started"
        case toolCompleted = "tool.completed"
        case toolProgress = "tool.progress"
        case toolActivity = "tool.activity"
        case budgetUpdated = "budget.updated"
        case budgetNotice = "budget.notice"
        case contextCompacted = "context.compacted"
        case usageUpdated = "usage.updated"
        case contextUsage = "context.usage"
        case planUpdated = "plan.updated"
        case reasoningChanged = "reasoning.changed"
        case steerQueued = "steer.queued"
        case steerDequeued = "steer.dequeued"
        case steerInjected = "steer.injected"
        case subagentStarted = "subagent.started"
        case subagentProgress = "subagent.progress"
        case subagentFinished = "subagent.finished"
        case runtimeWarning = "runtime.warning"
        case runtimeFatal = "runtime.fatal"
        case unknown

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Kind(rawValue: raw) ?? .unknown
        }
    }
}

// MARK: - Per-kind payloads (json tags from event.go)

struct ReasoningChangedPayload: Decodable, Sendable {
    let effective: Effective?
    let overridden: Bool?
    let fallbackFrom: String?
    let model: ModelSelection?

    enum CodingKeys: String, CodingKey {
        case effective, overridden, model
        case fallbackFrom = "fallback_from"
    }

    struct Effective: Decodable, Sendable {
        let effort: String?
        let budgetTokens: Int64?

        /// Runtime events use the domain's JSON tags. The model switch
        /// response instead includes config metadata with Go field names.
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            effort = try fields.decodeIfPresent(String.self, forKey: .effort)
                ?? fields.decodeIfPresent(String.self, forKey: .configEffort)
            budgetTokens = try fields.decodeIfPresent(Int64.self, forKey: .budgetTokens)
                ?? fields.decodeIfPresent(Int64.self, forKey: .configBudgetTokens)
        }

        var label: String? {
            if let effort, !effort.isEmpty {
                return effort
            }
            if let budgetTokens, budgetTokens > 0 {
                return "budget:\(budgetTokens)"
            }
            return nil
        }

        private enum CodingKeys: String, CodingKey {
            case effort
            case budgetTokens = "budget_tokens"
            case configEffort = "Effort"
            case configBudgetTokens = "BudgetTokens"
        }
    }
}

struct TurnStartedPayload: Decodable, Sendable {
    let turnIndex: Int?
    let turnId: String?
    let prompt: String?
    let images: [ContentPart.Artifact]?

    enum CodingKeys: String, CodingKey {
        case turnIndex = "turn_index"
        case turnId = "turn_id"
        case prompt, images
    }
}

struct TurnFinishedPayload: Decodable, Sendable {
    let turnId: String?
    let closure: TurnClosure?
    let error: String?
    let cancelled: Bool?
    let changes: [TurnFileChange]?

    enum CodingKeys: String, CodingKey {
        case turnId = "turn_id"
        case closure, error, cancelled, changes
    }
}

struct RunCancelRequestedPayload: Decodable, Sendable {
    let turnId: String?

    enum CodingKeys: String, CodingKey {
        case turnId = "turn_id"
    }
}

struct ModelRetryPayload: Decodable, Sendable {
    let code: String?
    let waitMs: Int?

    enum CodingKeys: String, CodingKey {
        case code
        case waitMs = "wait_ms"
    }
}

struct ToolActivityPayload: Decodable, Sendable {
    let callId: String
    let toolName: String
    let running: Bool

    enum CodingKeys: String, CodingKey {
        case callId = "call_id"
        case toolName = "tool_name"
        case running
    }
}

struct RunPhaseChangedPayload: Decodable, Sendable {
    let phase: RunPhase

    enum RunPhase: String, Decodable, Sendable {
        case preparing
        case callingModel = "calling_model"
        case awaitingApproval = "awaiting_approval"
        case executingTools = "executing_tools"
        case compacting
        case unknown

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = RunPhase(rawValue: raw) ?? .unknown
        }
    }
}

struct ModelRequestStartedPayload: Decodable, Sendable {
    let requestId: String
    let modelName: String?
    let turn: Int?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case modelName = "model_name"
        case turn
    }
}

struct ModelDeltaPayload: Decodable, Sendable {
    let requestId: String
    let delta: String

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case delta
    }
}

struct ModelToolCallDeltaPayload: Decodable, Sendable {
    let requestId: String
    let toolIndex: Int
    let toolName: String?
    let toolId: String?
    let arguments: String?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case toolIndex = "tool_index"
        case toolName = "tool_name"
        case toolId = "tool_id"
        case arguments
    }
}

struct ModelResponseCompletedPayload: Decodable, Sendable {
    let requestId: String
    let stopReason: String?
    let inputTokens: Int64?
    let outputTokens: Int64?
    let hasToolCalls: Bool
    let text: String?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case stopReason = "stop_reason"
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case hasToolCalls = "has_tool_calls"
        case text
    }
}

struct ApprovalRequestedPayload: Decodable, Equatable, Sendable {
    let approvalId: String
    let callId: String
    let toolName: String
    let source: String?
    let risk: Int
    let description: String
    let argsHash: String
    let readPaths: [String]?
    let writePaths: [String]?
    let arguments: JSONValue?
    /// The operation's derived target (command/path); always shown in
    /// the mono cmd block when present — if it repeats the description,
    /// the prose copy is suppressed instead (ApprovalCard).
    let target: String?
    /// Human-readable consequence of the operation ("will do" row).
    let consequence: String?
    /// The policy verdict's provenance — WHY this call needs a human
    /// decision (such as a boundary crossing). Shown as the card's "why" row.
    let askReason: String?
    /// Client-side binding to the run from the event envelope or snapshot.
    var runId: String? = nil

    var scrollId: String {
        "approval-\(approvalId)"
    }

    func hasSameBinding(as other: Self) -> Bool {
        approvalId == other.approvalId && callId == other.callId && argsHash == other.argsHash && runId == other.runId
    }

    enum CodingKeys: String, CodingKey {
        case approvalId = "approval_id"
        case callId = "call_id"
        case toolName = "tool_name"
        case source, risk, description
        case argsHash = "args_hash"
        case readPaths = "read_paths"
        case writePaths = "write_paths"
        case arguments
        case target, consequence
        case askReason = "ask_reason"
    }
}

struct ApprovalResolvedPayload: Decodable, Equatable, Identifiable, Sendable {
    enum Reviewer: String, Decodable, Sendable {
        case autoReview = "auto_review"
        case human
        case unknown

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Self(rawValue: raw) ?? .unknown
        }
    }

    let approvalId: String
    var callId: String?
    /// Snapshots include the run here; live events carry it in the envelope.
    var runId: String?
    let decision: String
    /// Who resolved the approval (a named serve client, or "system:…");
    /// empty/nil for the local interactive frontend
    /// (runtimeevent.ApprovalResolvedPayload).
    let actor: String?
    let reviewer: Reviewer?
    let reason: String?

    var id: String {
        reviewer == .autoReview ? "auto-review:\(approvalId)" : approvalId
    }

    enum CodingKeys: String, CodingKey {
        case approvalId = "approval_id"
        case callId = "call_id"
        case runId = "run_id"
        case decision, actor, reviewer, reason
    }
}

struct QuestionAskedPayload: Decodable, Sendable {
    let questionId: String
    let text: String
    let options: [Option]
    let allowMultiple: Bool?

    struct Option: Decodable, Sendable, Hashable {
        let label: String
        let description: String?
    }

    enum CodingKeys: String, CodingKey {
        case questionId = "question_id"
        case text, options
        case allowMultiple = "allow_multiple"
    }
}

struct QuestionAnsweredPayload: Decodable, Sendable {
    let questionId: String
    /// runtimeevent.QuestionAnsweredPayload: the only outcome detail the
    /// broadcast carries — the answer itself never leaves the resolver.
    let skipped: Bool?

    enum CodingKeys: String, CodingKey {
        case questionId = "question_id"
        case skipped
    }
}

struct ToolPreparedPayload: Decodable, Sendable {
    let callId: String
    let toolName: String
    let risk: Int?
    let target: String?
    let diff: String?

    enum CodingKeys: String, CodingKey {
        case callId = "call_id"
        case toolName = "tool_name"
        case risk, target, diff
    }
}

struct ToolStartedPayload: Decodable, Sendable {
    let callId: String
    let toolName: String

    enum CodingKeys: String, CodingKey {
        case callId = "call_id"
        case toolName = "tool_name"
    }
}

struct ToolCompletedPayload: Decodable, Sendable {
    let callId: String
    let toolName: String
    let status: Status
    let durationMs: Int64?
    let errorCode: String?
    let errorMessage: String?
    let preview: String?
    /// Artifact references found in the tool result (runtimeevent
    /// ToolCompletedPayload.Artifacts), for live rendering without
    /// waiting for a snapshot rebuild. The server already excludes
    /// model_only (view_image) artifacts (controller.toolResultPreview).
    let artifacts: [ContentPart.Artifact]?

    enum Status: String, Decodable, Sendable {
        case success, error, timeout, cancelled, unknown

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Status(rawValue: raw) ?? .unknown
        }
    }

    enum CodingKeys: String, CodingKey {
        case callId = "call_id"
        case toolName = "tool_name"
        case status
        case durationMs = "duration_ms"
        case errorCode = "error"
        case errorMessage = "error_message"
        case preview
        case artifacts
    }
}

struct BudgetUpdatedPayload: Decodable, Sendable {
    let turns: Int?
    let inputTokens: Int64?
    let outputTokens: Int64?
    let toolCalls: Int?
    let cachedInputTokens: Int64?
    let contextTokens: Int64?

    enum CodingKeys: String, CodingKey {
        case turns
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case toolCalls = "tool_calls"
        case cachedInputTokens = "cached_input_tokens"
        case contextTokens = "context_tokens"
    }
}

struct BudgetNoticePayload: Decodable, Sendable {
    let text: String
    let level: String?
}

struct ContextUsagePayload: Decodable, Sendable {
    let occupancyTokens: Int64?

    enum CodingKeys: String, CodingKey {
        case occupancyTokens = "occupancy_tokens"
    }
}

struct ContextCompactedPayload: Decodable, Sendable {
    let estTokensBefore: Int64?
    let estTokensAfter: Int64?

    enum CodingKeys: String, CodingKey {
        case estTokensBefore = "est_tokens_before"
        case estTokensAfter = "est_tokens_after"
    }
}

struct SteerQueuedPayload: Decodable, Sendable {
    let id: String?
    let revision: UInt64?
    let text: String
    let queueLen: Int?
    let queue: String?

    enum CodingKeys: String, CodingKey {
        case id, revision, text, queue
        case queueLen = "queue_len"
    }
}

struct SteerDequeuedPayload: Decodable, Sendable {
    let ids: [String]
    let revision: UInt64
}

struct SteerInjectedPayload: Decodable, Sendable {
    let messageId: String?
    let text: String

    enum CodingKeys: String, CodingKey {
        case messageId = "message_id"
        case text
    }
}

struct PlanPayload: Decodable, Sendable {
    let title: String?
    let items: [Item]

    struct Item: Decodable, Sendable, Identifiable {
        let index: Int
        let goal: String
        let status: String
        /// Completion evidence lines (domain plan item) — an ARRAY of
        /// strings; decoding it as a single String used to fail the
        /// whole snapshot with a typeMismatch.
        let evidence: [String]?
        /// User action needed before a blocked step can resume.
        let blocker: String?

        var id: Int {
            index
        }
    }
}

struct SubagentStartedPayload: Decodable, Sendable {
    let callId: String
    let childSessionId: String
    let task: String

    enum CodingKeys: String, CodingKey {
        case callId = "call_id"
        case childSessionId = "child_session_id"
        case task
    }
}

struct SubagentFinishedPayload: Decodable, Sendable {
    let callId: String
    let childSessionId: String
    let outcome: String

    enum CodingKeys: String, CodingKey {
        case callId = "call_id"
        case childSessionId = "child_session_id"
        case outcome
    }
}

struct RuntimeMessagePayload: Decodable, Sendable {
    let message: String
}
