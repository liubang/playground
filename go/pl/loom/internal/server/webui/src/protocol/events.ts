// events.ts — type model of SSE runtime events, one-to-one with the Go-side
// internal/runtimeevent. Dispatch uses kind discrimination + a never fallback for compile-time exhaustiveness checking.

export type SessionState =
  'idle' | 'running' | 'awaiting_approval' | 'cancelling' | 'booting' | 'fatal' | 'closed'

export interface TokenUsage {
  input_tokens?: number
  output_tokens?: number
  context_tokens?: number
  cached_input_tokens?: number
}

export interface ArtifactRef {
  id: string
  size: number
  media_type?: string
}

export interface ImagePayload {
  media_type: string
  data: string // base64 (no data: prefix)
}

export interface ToolImage {
  media_type: string
  data: string
}

// --- payload types (by event kind) ---

export interface TurnStartedPayload {
  turn_id?: string
  prompt?: string
  images?: ArtifactRef[]
}

export interface TurnFinishedPayload {
  turn_id?: string
  closure?: import('./types').TurnClosure
  // User-visible failure summary; empty for a clean finish
  error?: string
  cancelled?: boolean
  // Per-path projection of the turn's write-tool file mutations (deduped;
  // empty when the turn wrote no files) — the closing review summary
  changes?: TurnFileChange[]
}

// One file touched by a turn's write tools (deduped by path; created marks
// a file that did not exist before the turn)
export interface TurnFileChange {
  path: string
  created?: boolean
  edits?: number
  // post-mutation byte size of the last change (0 when unknown)
  size?: number
}

export interface TextDeltaPayload {
  delta?: string
}

export interface ResponseCompletedPayload {
  message_id?: string
  text?: string
}

export interface FailurePayload {
  code?: string
  stage?: string
  message?: string
}

export interface RequestRetryingPayload {
  code?: string
  wait_ms?: number
  attempt?: number
  max_attempts?: number
}

export interface ToolPreparedPayload {
  call_id?: string
  tool_name?: string
  target?: string
  diff?: string
  arguments?: Record<string, unknown>
}

export interface ToolCompletedPayload {
  call_id?: string
  status?: 'success' | 'error' | 'cancelled' | string
  duration_ms?: number
  preview?: string
  error_message?: string
  error?: string
  images?: ToolImage[]
  artifacts?: ArtifactRef[]
  image_reference?: string
}

export type ApprovalDecision = 'allow' | 'deny'

export interface ApprovalRequestedPayload {
  approval_id?: string
  call_id?: string
  args_hash?: string
  tool_name?: string
  arguments?: Record<string, unknown>
  target?: string
  description?: string
  risk?: number | string
  consequence?: string
  // Why this call needs a human decision (the policy verdict's
  // provenance). Distinct from consequence: that one says what the
  // operation DOES, this one says why you're being ASKED.
  ask_reason?: string
}

export interface ApprovalResolvedPayload {
  approval_id?: string
  call_id?: string
  decision?: ApprovalDecision
  actor?: string
  reviewer?: 'auto_review' | 'human'
  reason?: string
}

export interface QuestionOption {
  label: string
  description?: string
}

export interface QuestionPayload {
  question_id?: string
  id?: string
  text?: string
  allow_multiple?: boolean
  options?: QuestionOption[]
}

export interface QuestionAnsweredPayload {
  question_id?: string
  skipped?: boolean
}

export interface SteerQueuedPayload {
  id?: string
  revision?: number
  queue?: 'steer' | 'followup' | string
  text?: string
  prompt?: string
}

export interface SteerDequeuedPayload {
  ids: string[]
  revision: number
  reason: 'next_step' | 'next_turn' | 'withdrawn' | 'cleared'
}

export interface SteerInjectedPayload {
  message_id?: string
  text?: string
}

export interface ContextUsagePayload {
  occupancy_tokens?: number
}

export interface ContextCompactedPayload {
  est_tokens_before?: number
  est_tokens_after?: number
  trigger?: string
  masked_outputs?: number
  masked_bytes?: number
  archived_messages?: number
  summarized?: boolean
}

export interface BudgetNoticePayload {
  text?: string
}

export interface ReasoningSpec {
  effort?: string
  budget_tokens?: number
}

export interface ModelSelection {
  provider: string
  name: string
  context_window?: number
  window?: import('./types').ContextWindow
  reasoning?: import('./types').ModelReasoningOptions
}

export interface ReasoningChangedPayload {
  effective?: ReasoningSpec
  overridden?: boolean
  fallback_from?: string
  model?: ModelSelection
}

export interface PlanItem {
  // Canonical post-rename values; pre-rename sessions may still replay
  // 'todo'/'done', so consumers must normalize (see PlanPanel.normStatus).
  status?: 'pending' | 'in_progress' | 'completed' | 'blocked' | string
  goal?: string
  blocker?: string
}

export interface Plan {
  title?: string
  items?: PlanItem[]
}

export interface SubagentPayload {
  role?: string
  session_id?: string
}

export interface RuntimeMessagePayload {
  message?: string
}

// --- event envelope ---

interface Envelope<K extends string, P> {
  kind: K
  session_id?: string
  sequence?: number
  time?: string
  run_id?: string
  request_id?: string
  payload?: P
}

export type RuntimeEvent =
  | Envelope<'turn.started', TurnStartedPayload>
  | Envelope<'turn.finished', TurnFinishedPayload>
  | Envelope<'session.titled', { title: string }>
  | Envelope<'model.text_delta', TextDeltaPayload>
  | Envelope<'model.reasoning_delta', TextDeltaPayload>
  | Envelope<'model.response_completed', ResponseCompletedPayload>
  | Envelope<'model.request_failed', FailurePayload>
  | Envelope<'model.request_retrying', RequestRetryingPayload>
  | Envelope<'tool.prepared', ToolPreparedPayload>
  | Envelope<'tool.started', Record<string, unknown>>
  | Envelope<'tool.activity', { call_id: string; tool_name: string; running: boolean }>
  | Envelope<'tool.completed', ToolCompletedPayload>
  | Envelope<'approval.requested', ApprovalRequestedPayload>
  | Envelope<'approval.resolved', ApprovalResolvedPayload>
  | Envelope<'question.asked', QuestionPayload>
  | Envelope<'question.answered', QuestionAnsweredPayload>
  | Envelope<'steer.queued', SteerQueuedPayload>
  | Envelope<'steer.dequeued', SteerDequeuedPayload>
  | Envelope<'steer.injected', SteerInjectedPayload>
  | Envelope<'run.cancel_requested', { turn_id?: string }>
  | Envelope<'run.cancelled', Record<string, unknown>>
  | Envelope<'context.usage', ContextUsagePayload>
  | Envelope<'context.compacted', ContextCompactedPayload>
  | Envelope<'budget.updated', TokenUsage>
  | Envelope<'budget.notice', BudgetNoticePayload>
  | Envelope<'plan.updated', Plan>
  | Envelope<'reasoning.changed', ReasoningChangedPayload>
  | Envelope<'runtime.warning', RuntimeMessagePayload>
  | Envelope<'runtime.fatal', RuntimeMessagePayload>
  | Envelope<'subagent.started', SubagentPayload>
  | Envelope<'subagent.finished', SubagentPayload>
// Note: no "unknown kind" fallback member — it would break the switch's type
// narrowing by kind. Unknown kinds on the wire are ignored by the runtime default branch (contract clause 2).
