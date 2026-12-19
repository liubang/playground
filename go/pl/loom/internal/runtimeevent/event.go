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

// Authors: liubang (it.liubang@gmail.com)
// Created: 2026/07/23

// Package runtimeevent defines the real-time event protocol between the
// agent runtime and frontends (TUI, Linear renderer, JSONL renderer).
//
// RuntimeEvent is distinct from domain.Event: domain events are durable
// facts persisted to the event store, while runtime events include
// ephemeral streaming deltas, progress, and UI state that should not
// pollute the persistent log.
package runtimeevent

import (
	"encoding/json"
	"fmt"
	"time"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
)

// RuntimeEventVersion is the protocol version for runtime events.
const RuntimeEventVersion = 1

// RuntimeEventKind identifies the type of a runtime event.
type RuntimeEventKind string

const (
	// Session lifecycle
	KindSessionOpened RuntimeEventKind = "session.opened"
	KindSessionClosed RuntimeEventKind = "session.closed"
	// KindSessionTitled is the title sidecar's completion notice (always
	// ephemeral): the title itself is persisted in the session store, the
	// event only tells frontends to refresh their session lists.
	KindSessionTitled RuntimeEventKind = "session.titled"
	// Turn lifecycle
	KindTurnStarted  RuntimeEventKind = "turn.started"
	KindTurnFinished RuntimeEventKind = "turn.finished"
	// Run phase
	KindRunPhaseChanged RuntimeEventKind = "run.phase_changed"
	// Model events
	KindModelRequestStarted    RuntimeEventKind = "model.request_started"
	KindModelTextDelta         RuntimeEventKind = "model.text_delta"
	KindModelReasoningDelta    RuntimeEventKind = "model.reasoning_delta"
	KindModelToolCallDelta     RuntimeEventKind = "model.tool_call_delta"
	KindModelResponseCompleted RuntimeEventKind = "model.response_completed"
	KindModelRequestFailed     RuntimeEventKind = "model.request_failed"
	// KindModelRequestRetrying announces a start-stage failure the loop is
	// about to retry after a bounded wait (rate limit, transient 5xx or
	// transport error). Frontends use it to keep the turn visibly alive
	// during the wait instead of looking stuck.
	KindModelRequestRetrying RuntimeEventKind = "model.request_retrying"
	// Approval events
	KindApprovalRequested RuntimeEventKind = "approval.requested"
	KindApprovalResolved  RuntimeEventKind = "approval.resolved"
	// Question events (model asks the user mid-execution)
	KindQuestionAsked    RuntimeEventKind = "question.asked"
	KindQuestionAnswered RuntimeEventKind = "question.answered"
	// Tool events
	KindToolPrepared  RuntimeEventKind = "tool.prepared"
	KindToolStarted   RuntimeEventKind = "tool.started"
	KindToolCompleted RuntimeEventKind = "tool.completed"
	KindToolProgress  RuntimeEventKind = "tool.progress"
	// Actual occupancy of an execution slot; distinct from the durable
	// tool.started audit intent emitted before side effects are allowed.
	KindToolActivity RuntimeEventKind = "tool.activity"
	// Budget events
	KindBudgetUpdated    RuntimeEventKind = "budget.updated"
	KindBudgetNotice     RuntimeEventKind = "budget.notice"
	KindContextCompacted RuntimeEventKind = "context.compacted"
	// Plan events
	KindPlanUpdated RuntimeEventKind = "plan.updated"
	// Reasoning dial and its model selection (session-level frontend picks).
	KindReasoningChanged RuntimeEventKind = "reasoning.changed"
	// Steer events (user input submitted while a turn is busy)
	KindSteerQueued   RuntimeEventKind = "steer.queued"
	KindSteerDequeued RuntimeEventKind = "steer.dequeued"
	KindSteerInjected RuntimeEventKind = "steer.injected"
	// Sub-agent lifecycle (delegate_task child runs). All ephemeral: the
	// durable facts live in the child's own session (docs/SUBAGENT_DESIGN.md).
	KindSubagentStarted  RuntimeEventKind = "subagent.started"
	KindSubagentProgress RuntimeEventKind = "subagent.progress"
	KindSubagentFinished RuntimeEventKind = "subagent.finished"
	// Cancel events
	KindRunCancelRequested RuntimeEventKind = "run.cancel_requested"
	KindRunCancelled       RuntimeEventKind = "run.cancelled"
	KindRunCompleted       RuntimeEventKind = "run.completed"
	// Runtime status
	KindRuntimeWarning RuntimeEventKind = "runtime.warning"
	KindRuntimeFatal   RuntimeEventKind = "runtime.fatal"
	// Usage snapshot
	KindUsageUpdated RuntimeEventKind = "usage.updated"
	// Context occupancy snapshot (estimated transcript size for the next call)
	KindContextUsage RuntimeEventKind = "context.usage"
)

// RuntimeEvent is the versioned envelope for real-time communication
// between the agent runtime and frontends.
type RuntimeEvent struct {
	Version   int              `json:"version"`
	Sequence  uint64           `json:"sequence"`
	SessionID domain.SessionID `json:"session_id"`
	RunID     domain.RunID     `json:"run_id,omitempty"`
	Turn      int              `json:"turn,omitempty"`
	Kind      RuntimeEventKind `json:"kind"`
	Time      time.Time        `json:"time"`
	Durable   bool             `json:"durable"`
	Payload   json.RawMessage  `json:"payload,omitempty"`
}

// Validate checks the runtime event is well-formed.
func (e RuntimeEvent) Validate() error {
	if e.Version != RuntimeEventVersion {
		return fmt.Errorf("unsupported runtime event version %d", e.Version)
	}
	if e.Sequence == 0 {
		return fmt.Errorf("runtime event sequence must be positive")
	}
	if e.SessionID.IsZero() {
		return fmt.Errorf("runtime event session ID required")
	}
	switch e.Kind {
	case KindSessionOpened, KindSessionClosed, KindSessionTitled,
		KindTurnStarted, KindTurnFinished,
		KindRunPhaseChanged,
		KindModelRequestStarted, KindModelTextDelta, KindModelReasoningDelta, KindModelToolCallDelta,
		KindModelResponseCompleted, KindModelRequestFailed, KindModelRequestRetrying,
		KindApprovalRequested, KindApprovalResolved,
		KindQuestionAsked, KindQuestionAnswered,
		KindToolPrepared, KindToolStarted, KindToolCompleted, KindToolProgress, KindToolActivity,
		KindBudgetUpdated, KindUsageUpdated, KindBudgetNotice, KindContextCompacted, KindContextUsage, KindPlanUpdated,
		KindReasoningChanged,
		KindSteerQueued, KindSteerDequeued, KindSteerInjected,
		KindSubagentStarted, KindSubagentProgress, KindSubagentFinished,
		KindRunCancelRequested, KindRunCancelled, KindRunCompleted,
		KindRuntimeWarning, KindRuntimeFatal:
	default:
		return fmt.Errorf("unknown runtime event kind %q", e.Kind)
	}
	if len(e.Payload) > 0 && !json.Valid(e.Payload) {
		return fmt.Errorf("invalid runtime event payload JSON")
	}
	return nil
}

// --- Payload DTOs (sanitized for UI display) ---

// SessionOpenedPayload describes a session that was opened or resumed.
type SessionOpenedPayload struct {
	Model        string `json:"model"`
	Workspace    string `json:"workspace"`
	Resumed      bool   `json:"resumed"`
	MessageCount int    `json:"message_count,omitempty"`
}

// SessionTitledPayload carries the title the sidecar just persisted.
type SessionTitledPayload struct {
	Title string `json:"title"`
}

// TurnStartedPayload describes the start of a new turn.
type TurnStartedPayload struct {
	TurnIndex int           `json:"turn_index"`
	TurnID    domain.TurnID `json:"turn_id,omitzero"`
	Prompt    string        `json:"prompt,omitempty"`
	// Images carries the artifact references of image attachments submitted
	// with the prompt (empty on the text-only steer-relay path), so display
	// channels can render the attachments with the user message in real time
	// instead of waiting for a snapshot replay.
	Images []domain.ArtifactRef `json:"images,omitempty"`
}

// ReasoningChangedPayload announces the reasoning dial for the next turn.
// Include the model selection so clients can replace both together even if
// an older setting event or HTTP acknowledgement arrives later.
type ReasoningChangedPayload struct {
	Effective    domain.ReasoningSpec   `json:"effective"`
	Overridden   bool                   `json:"overridden"`
	FallbackFrom domain.ReasoningEffort `json:"fallback_from,omitempty"`
	Model        *ModelSelection        `json:"model,omitempty"`
}

type ModelSelection struct {
	Provider      string                 `json:"provider"`
	Name          string                 `json:"name"`
	ContextWindow int64                  `json:"context_window,omitzero"`
	Window        *WindowInfo            `json:"window,omitempty"`
	Reasoning     *ModelReasoningOptions `json:"reasoning,omitempty"`
}

// ModelReasoningOptions describes the selectable dial, independent of any
// session override. Off only promises to disable thinking on the Messages adapter.
type ModelReasoningOptions struct {
	Levels           []domain.ReasoningEffort `json:"levels"`
	DefaultEffort    string                   `json:"default_effort"`
	DisablesThinking bool                     `json:"disables_thinking,omitzero"`
}

// WindowInfo projects the model's effective context-window thresholds.
type WindowInfo struct {
	Nominal        int64 `json:"nominal"`
	Effective      int64 `json:"effective"`
	CompactTrigger int64 `json:"compact_trigger"`
	CompactTarget  int64 `json:"compact_target"`
}

// RunPhasePayload describes a phase change.
type RunPhasePayload struct {
	Phase domain.Phase `json:"phase"`
}

// ModelRequestStartedPayload describes the start of a model request.
type ModelRequestStartedPayload struct {
	RequestID domain.EventID `json:"request_id"`
	ModelName string         `json:"model_name"`
	Turn      int            `json:"turn"`
}

// ModelTextDeltaPayload carries a text delta for streaming display.
type ModelTextDeltaPayload struct {
	RequestID domain.EventID `json:"request_id"`
	Delta     string         `json:"delta"`
}

// ModelReasoningDeltaPayload carries provider-supplied reasoning for display.
type ModelReasoningDeltaPayload struct {
	RequestID domain.EventID `json:"request_id"`
	Delta     string         `json:"delta"`
}

// ModelToolCallDeltaPayload carries tool call progress.
type ModelToolCallDeltaPayload struct {
	RequestID  domain.EventID `json:"request_id"`
	ToolIndex  int            `json:"tool_index"`
	ToolName   string         `json:"tool_name,omitempty"`
	ToolID     string         `json:"tool_id,omitempty"`
	Arguments  string         `json:"arguments,omitempty"`
	DeltaBytes int            `json:"delta_bytes"`
}

// ModelResponseCompletedPayload marks the completion of a model response.
type ModelResponseCompletedPayload struct {
	MessageID    domain.MessageID  `json:"message_id"`
	RequestID    domain.EventID    `json:"request_id"`
	StopReason   domain.StopReason `json:"stop_reason"`
	InputTokens  int64             `json:"input_tokens"`
	OutputTokens int64             `json:"output_tokens"`
	// ReasoningTokens is the provider-metered reasoning/thinking share of
	// OutputTokens (0 when the provider does not split it out).
	ReasoningTokens int64 `json:"reasoning_tokens,omitempty"`
	HasToolCalls    bool  `json:"has_tool_calls"`
	// Text is the canonical visible text of the persisted assistant message.
	// Frontends use it to correct drafts assembled from lossy deltas.
	Text string `json:"text,omitempty"`
}

// ModelRequestFailedPayload describes a model request failure.
type ModelRequestFailedPayload struct {
	RequestID domain.EventID `json:"request_id"`
	Stage     string         `json:"stage"`
	Code      string         `json:"code"`
	// Message carries the underlying error text (rate limit, network
	// failure, ...) so clients can show a diagnosable reason.
	Message string `json:"message,omitempty"`
}

// ModelRequestRetryingPayload describes one retried start-stage attempt:
// the failure that triggered the retry, which attempt this is, and the
// wait the loop is about to sleep before re-issuing the request.
type ModelRequestRetryingPayload struct {
	RequestID   domain.EventID `json:"request_id"`
	Stage       string         `json:"stage"`
	Code        string         `json:"code"`
	Message     string         `json:"message,omitempty"`
	Attempt     int            `json:"attempt"`
	MaxAttempts int            `json:"max_attempts"`
	WaitMs      int64          `json:"wait_ms"`
}

// ApprovalRequestedPayload describes an approval request.
type ApprovalRequestedPayload struct {
	ApprovalID domain.EventID    `json:"approval_id"`
	CallID     domain.ToolCallID `json:"call_id"`
	ToolName   string            `json:"tool_name"`
	// Source identifies the tool's origin (builtin / MCP / subagent).
	Source      domain.ToolSource `json:"source,omitempty"`
	Risk        domain.RiskLevel  `json:"risk"`
	Description string            `json:"description"`
	// AskReason is the policy verdict's provenance — why this call needs
	// a human decision (an indicator hit, an explicit ask rule, a
	// boundary crossing the active mode does not auto-grant). Frontends
	// show it so the card answers "why are you asking me", not only
	// "what is wanted".
	AskReason  string   `json:"ask_reason,omitempty"`
	ArgsHash   string   `json:"args_hash"`
	ReadPaths  []string `json:"read_paths,omitempty"`
	WritePaths []string `json:"write_paths,omitempty"`
	// Target is the primary subject of the call (the raw command line
	// for run_cmd, else the first write/read path) — the same derivation
	// as ToolPreparedPayload.Target. Frontends render it in a mono block
	// so the audited command is not buried inside the prose description.
	Target string `json:"target,omitempty"`
	// The argument diff is NOT part of this payload: it already travels
	// with tool.prepared (single source), and frontends render it on the
	// tool block. Duplicating it here sent the same diff twice per call.
	// Arguments lets the frontend display the operation being approved.
	Arguments json.RawMessage `json:"arguments,omitempty"`
	// Consequence renders the derived effect of the call in human terms —
	// what the operation DOES (shared-state mutation, local destruction,
	// boundary crossings) rather than what its text looks like — plus any
	// danger indicators attached during effect derivation. Empty for
	// fully-confined calls.
	Consequence string `json:"consequence,omitempty"`
}

// ApprovalResolvedPayload describes an approval resolution.
type ApprovalResolvedPayload struct {
	ApprovalID domain.EventID              `json:"approval_id"`
	CallID     domain.ToolCallID           `json:"call_id"`
	Decision   domain.Decision             `json:"decision"`
	Reviewer   domain.ApprovalReviewerKind `json:"reviewer"`
	Reason     string                      `json:"reason"`
	// Actor names the client that provided a human decision, if known.
	Actor string `json:"actor,omitempty"`
}

// QuestionAskedPayload carries a model question to the interactive
// frontend. The frontend resolves it by id via the controller.
type QuestionAskedPayload struct {
	QuestionID    domain.EventID          `json:"question_id"`
	Text          string                  `json:"text"`
	Options       []domain.QuestionOption `json:"options"`
	AllowMultiple bool                    `json:"allow_multiple,omitempty"`
}

// QuestionAnsweredPayload reports the resolution of a model question.
type QuestionAnsweredPayload struct {
	QuestionID domain.EventID `json:"question_id"`
	Skipped    bool           `json:"skipped,omitempty"`
}

// ToolPreparedPayload describes a prepared tool call.
type ToolPreparedPayload struct {
	CallID   domain.ToolCallID `json:"call_id"`
	ToolName string            `json:"tool_name"`
	Risk     domain.RiskLevel  `json:"risk"`
	// Target is the primary subject of the call (path, pattern or command)
	// for one-line display.
	Target string `json:"target,omitempty"`
	// Diff is a compact line diff for file-editing calls, shown when the
	// tool block is expanded.
	Diff string `json:"diff,omitempty"`
}

// ToolStartedPayload describes the start of tool execution.
type ToolStartedPayload struct {
	CallID    domain.ToolCallID `json:"call_id"`
	ToolName  string            `json:"tool_name"`
	StartedAt time.Time         `json:"started_at"`
}

// ToolActivityPayload brackets a real Execute invocation. Running is false
// once the worker returns, even if its result is still waiting for commit.
type ToolActivityPayload struct {
	CallID   domain.ToolCallID `json:"call_id"`
	ToolName string            `json:"tool_name"`
	Running  bool              `json:"running"`
}

// ToolCompletedPayload describes the completion of tool execution.
type ToolCompletedPayload struct {
	CallID     domain.ToolCallID `json:"call_id"`
	ToolName   string            `json:"tool_name"`
	Status     domain.ToolStatus `json:"status"`
	DurationMs int64             `json:"duration_ms"`
	Error      string            `json:"error,omitempty"`
	// ErrorMessage is the human-readable failure reason (e.g. "request
	// failed with status 418"), shown inline next to the error code.
	ErrorMessage string    `json:"error_message,omitempty"`
	FinishedAt   time.Time `json:"finished_at,omitempty"`
	// Preview is a bounded excerpt of the tool output for expandable display.
	Preview string `json:"preview,omitempty"`
	// Artifacts carries the artifact references found in the tool result
	// content (e.g. generate_image output), so live clients can render them
	// without waiting for a snapshot rebuild. References are tiny (id + size);
	// the blob bytes never travel on the event stream.
	Artifacts []domain.ArtifactRef `json:"artifacts,omitempty"`
	// ImageReference identifies the present_image artifact eligible for a
	// same-run final-answer reference. Empty for legacy previews.
	ImageReference string `json:"image_reference,omitempty"`
}

// ToolProgressPayload describes bounded progress.
type ToolProgressPayload struct {
	CallID   domain.ToolCallID `json:"call_id"`
	Stage    string            `json:"stage"`
	Progress float64           `json:"progress,omitempty"`
}

// BudgetUpdatedPayload describes a budget update.
type BudgetUpdatedPayload struct {
	Turns        int   `json:"turns"`
	InputTokens  int64 `json:"input_tokens"`
	OutputTokens int64 `json:"output_tokens"`
	ToolCalls    int   `json:"tool_calls"`
	// CachedInputTokens / ContextTokens are the session-cumulative
	// cache-hit numerator and denominator (provider-metered): the hit
	// ratio is CachedInputTokens/ContextTokens when ContextTokens > 0.
	CachedInputTokens int64 `json:"cached_input_tokens"`
	ContextTokens     int64 `json:"context_tokens"`
}

// UsageUpdatedPayload is a lightweight usage snapshot.
type UsageUpdatedPayload struct {
	InputTokens  int64 `json:"input_tokens"`
	OutputTokens int64 `json:"output_tokens"`
	Turns        int   `json:"turns"`
}

// ContextCompactedPayload summarizes one context compaction pass. Token
// counts are estimates (bytes/4), not provider-metered usage. Summarized
// marks a model-written handoff compaction (history rebuilt around a
// summary), which frontends flag as accuracy-relevant.
type ContextCompactedPayload struct {
	Trigger          string `json:"trigger,omitempty"`
	Phase            string `json:"phase,omitempty"`
	MaskedOutputs    int    `json:"masked_outputs"`
	MaskedBytes      int    `json:"masked_bytes"`
	ArchivedMessages int    `json:"archived_messages,omitempty"`
	EstTokensBefore  int    `json:"est_tokens_before"`
	EstTokensAfter   int    `json:"est_tokens_after"`
	Summarized       bool   `json:"summarized,omitempty"`
}

// BudgetNoticePayload describes one graduated budget reminder injected
// into the transcript (budget notices, runaway warnings) and the
// soft-landing wrap-up entry (level 0 with the wrap-up dimension).
type BudgetNoticePayload struct {
	Text      string `json:"text"`
	Dimension string `json:"dimension"`
	Level     int    `json:"level"`
	WrapUp    bool   `json:"wrap_up,omitempty"`
}

// ContextUsagePayload reports the calibrated occupancy of the next model
// request — the same value the compaction trigger checks: the
// provider-metered footprint of the last completed call (cache-inclusive)
// plus a byte/4 estimate of everything appended since, or a full request
// estimate (system prompt, plan note, transcript, tool schemas) before
// the first metered call.
type ContextUsagePayload struct {
	OccupancyTokens int64 `json:"occupancy_tokens"`
}

// SteerQueuedPayload reports a user message accepted into a pending
// queue while a turn is busy. The state is volatile but delivered reliably
// to live subscribers; snapshots rebuild it after a resubscribe.
type SteerQueuedPayload struct {
	ID       domain.MessageID `json:"id,omitzero"`
	Revision uint64           `json:"revision,omitzero"`
	Text     string           `json:"text"`
	QueueLen int              `json:"queue_len"`
	// Queue names the delivery target: "" (or "steer") injects into the
	// running turn at the next model call; "followup" holds the message
	// until the turn ends and relays it as the next turn's prompt.
	Queue string `json:"queue,omitempty"`
}

// SteerDequeueReason distinguishes a claim from a user's queue mutation.
type SteerDequeueReason string

const (
	SteerClaimedForModel SteerDequeueReason = "next_step"
	SteerRelayed         SteerDequeueReason = "next_turn"
	SteerWithdrawn       SteerDequeueReason = "withdrawn"
	SteerCleared         SteerDequeueReason = "cleared"
)

// SteerDequeuedPayload updates the volatile queue at the point where the
// prompts stop being retractable, before any matching transcript event.
type SteerDequeuedPayload struct {
	IDs      []domain.MessageID `json:"ids"`
	Revision uint64             `json:"revision"`
	Reason   SteerDequeueReason `json:"reason"`
}

// SteerInjectedPayload is emitted when a claimed steer has been persisted
// as a regular user message. The queue was already updated when it was claimed.
type SteerInjectedPayload struct {
	MessageID domain.MessageID `json:"message_id,omitzero"`
	Text      string           `json:"text"`
}

// SubagentStartedPayload reports that a delegate_task call spawned its
// child run. Frontends bind it to the delegate tool block via CallID and
// use ChildSessionID for the read-only drill-in view.
type SubagentStartedPayload struct {
	CallID         domain.ToolCallID `json:"call_id"`
	ChildSessionID domain.SessionID  `json:"child_session_id"`
	Task           string            `json:"task"`
}

// SubagentProgressPayload is a periodic counters snapshot of a running
// child, pulled from the child checkpoint (the child loop publishes no
// events of its own). ElapsedMs is wall time since the child started.
type SubagentProgressPayload struct {
	CallID         domain.ToolCallID `json:"call_id"`
	ChildSessionID domain.SessionID  `json:"child_session_id"`
	ToolCalls      int               `json:"tool_calls"`
	InputTokens    int64             `json:"input_tokens"`
	OutputTokens   int64             `json:"output_tokens"`
	ElapsedMs      int64             `json:"elapsed_ms"`
}

// SubagentFinishedPayload reports the child run's terminal outcome with
// its final counters.
type SubagentFinishedPayload struct {
	CallID         domain.ToolCallID `json:"call_id"`
	ChildSessionID domain.SessionID  `json:"child_session_id"`
	Outcome        string            `json:"outcome"`
	ToolCalls      int               `json:"tool_calls"`
	InputTokens    int64             `json:"input_tokens"`
	OutputTokens   int64             `json:"output_tokens"`
}

// RunCancelRequestedPayload identifies the stopped turn even if its run
// has not yet been recorded.
type RunCancelRequestedPayload struct {
	TurnID domain.TurnID `json:"turn_id"`
}

// RunCancelledPayload describes a cancellation.
type RunCancelledPayload struct {
	Reason string `json:"reason"`
}

// TurnFileChange is one file touched by this turn's write tools,
// deduplicated by path (a file edited twice appears once, with Edits
// counting the mutations). Created marks a file that did not exist
// before the turn. The list is the review-oriented projection of the
// turn's file.changed events — display-safe (paths only, no content).
type TurnFileChange struct {
	Path    string `json:"path"`
	Created bool   `json:"created,omitempty"`
	Edits   int    `json:"edits"`
	// Size is the post-mutation size of the LAST change (0 for
	// events written before the size field existed).
	Size int64 `json:"size,omitempty"`
}

// TurnFinishedPayload describes the end of a turn. Error is empty for a clean
// finish and otherwise carries the user-visible failure summary. Changes is
// the per-path projection of the turn's file mutations (empty when the turn
// wrote no files): frontends render it as the turn's closing review summary
// without a second round-trip.
// TurnClosure is derived exclusively from a persisted terminal domain event.
// Empty references mean consumers must conservatively retain process details.
type TurnClosure struct {
	RunID                 domain.RunID       `json:"run_id"`
	Outcome               domain.Outcome     `json:"outcome"`
	FinalAnswerMessageIDs []domain.MessageID `json:"final_answer_message_ids,omitempty"`
	DurationMs            int64              `json:"duration_ms,omitzero"`
}

type TurnFinishedPayload struct {
	TurnID    domain.TurnID    `json:"turn_id,omitzero"`
	Closure   *TurnClosure     `json:"closure,omitempty"`
	Error     string           `json:"error,omitempty"`
	Cancelled bool             `json:"cancelled,omitzero"`
	Changes   []TurnFileChange `json:"changes,omitempty"`
}

// RuntimeWarningPayload describes a non-fatal runtime warning.
type RuntimeWarningPayload struct {
	Message string `json:"message"`
}

// RuntimeFatalPayload describes a fatal runtime error.
type RuntimeFatalPayload struct {
	Message string `json:"message"`
}
