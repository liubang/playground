// types.ts — wire types for REST/snapshot (one-to-one with the JSON responses
// of the Go-side internal/server; field names keep the wire's snake_case).

import type {
  ApprovalResolvedPayload,
  ArtifactRef,
  FailurePayload,
  ModelSelection,
  Plan,
  ReasoningSpec,
  SessionState,
  TokenUsage,
  TurnFileChange,
} from './events'

// --- snapshot message history ---

export interface ToolCall {
  id?: string
  name?: string
  arguments?: Record<string, unknown>
}

export interface ToolResultContent {
  kind?: 'text' | 'image' | 'artifact_ref' | string
  text?: string
  image?: { media_type: string; data: string }
  artifact?: ArtifactRef
  model_only?: boolean
  present_only?: boolean
}

export interface ToolResult {
  call_id?: string
  status?: 'success' | 'error' | 'cancelled' | string
  content?: ToolResultContent[]
  error?: { message?: string }
  started_at?: string
  finished_at?: string
  metadata?: { image_reference?: string }
}

export interface MessagePart {
  kind?: 'text' | 'reasoning' | 'tool_call' | 'tool_result' | 'image' | 'artifact_ref' | string
  text?: string
  reasoning?: { text?: string; duration_ms?: number }
  tool_call?: ToolCall
  tool_result?: ToolResult
  image?: { media_type: string; data: string }
  artifact?: ArtifactRef
  model_only?: boolean
}

export interface Message {
  id: string
  role?: 'user' | 'assistant' | string
  status?: 'interrupted' | string
  created_at?: string
  metadata?: { run_id?: string; prompt_kind?: string; kind?: string }
  parts?: MessagePart[]
}

export interface PendingRequest {
  kind?: 'approval' | 'question' | string
  approval?: import('./events').ApprovalRequestedPayload
  question?: import('./events').QuestionPayload
}

export type ApprovalResult = ApprovalResolvedPayload & { run_id?: string }

export interface ContextWindow {
  nominal?: number
  effective?: number
  compact_trigger?: number
  compact_target?: number
}

// Per-turn file-change projection (GET /v1/sessions/{id}/snapshot and the
// shared view): the closing review card of one finished turn, keyed to
// the turn via run_id (assistant messages carry the same run_id metadata).
export interface TurnSummary {
  run_id?: string
  turn?: number
  cancelled?: boolean
  failed?: boolean
  changes?: TurnFileChange[]
}

/**
 * Per-path review data of one run, served by
 * GET /v1/sessions/{id}/runs/{runID}/changes: the ledger's before-content
 * compared against the file's CURRENT workspace content — no git involved,
 * so the review affordance works in non-git workspaces too (at the honest
 * cost of including any edits made after the turn, by anyone).
 */
export interface RunChangeStat {
  path: string
  created?: boolean
  edits?: number
  before_size: number // -1 when the ledger never captured the content
  after_size: number // -1 when the file no longer exists or is unreadable
  added: number
  removed: number
  /** Compact rendered diff (prefixed lines, "..." separators) — empty when identical. */
  diff?: string
  diff_truncated?: boolean
  /** Reason the diff is unavailable (never captured / oversized / binary / unreadable). */
  not_comparable?: string
}

export interface RunChangeStatsResponse {
  run_id: string
  entries: RunChangeStat[]
}

// Per-turn revert outcome (POST /v1/sessions/{id}/runs/{runID}/revert):
// restored files got their pre-turn content back, deleted files were
// created by the turn; conflicts report external modifications that were
// overwritten, skipped paths were never captured (e.g. oversized files).
export interface RevertOutcome {
  restored?: string[]
  deleted?: string[]
  conflicts?: string[]
  skipped?: string[]
}

export interface TurnClosure {
  run_id: string
  outcome: string
  final_answer_message_ids?: string[]
}

export interface QueuedPrompt {
  id: string
  text: string
  followup?: boolean
}

export interface StopTurnResult {
  status: SessionState
  cleared_ids?: string[]
}

export interface ProjectedReasoning {
  reasoning_effort?: string
  reasoning_overridden?: boolean
  reasoning_fallback_from?: string
}

export interface Snapshot extends ProjectedReasoning {
  run_id?: string
  turn_id?: string
  turn_closures?: TurnClosure[]
  state?: SessionState
  event_seq?: number
  model_settings_seq?: number
  reasoning_options?: ModelReasoningOptions
  messages?: Message[]
  turn_summaries?: TurnSummary[]
  pending_requests?: PendingRequest[]
  approval_results?: ApprovalResult[]
  pending_prompts?: QueuedPrompt[]
  // Absent on legacy servers; present even when the new queue is empty.
  queue_revision?: number
  pending_steers?: string[]
  pending_followups?: string[]
  last_error?: FailurePayload
  usage?: TokenUsage
  turn_count?: number
  window?: ContextWindow
  occupancy?: number
  provider_name?: string
  model_name?: string
  delegated?: boolean
  parent_session_id?: string
  plan?: Plan | null
}

// --- sessions/workspaces ---

export interface SessionSummary {
  id: string
  state?: SessionState | string
  title?: string
  created_at?: string
  updated_at?: string
  model_name?: string
  workspace_id?: string
  parent_session_id?: string
}

export interface Workspace {
  id: string
  name?: string
  root_path?: string
  session_count?: number
  is_default?: boolean
}

// --- model catalog ---

export interface ModelReasoningOptions {
  levels: string[]
  default_effort: string
  disables_thinking?: boolean
}

export interface ModelEntry {
  provider: string
  name: string
  context_window?: number
  modalities?: string[]
  reasoning?: ModelReasoningOptions
}

export interface ModelCatalog extends ProjectedReasoning {
  models?: ModelEntry[]
  default?: string
}

// --- directory browsing ---

export interface DirEntry {
  name: string
  path: string
}

export interface DirBrowseResult {
  path: string
  parent?: string
  home?: string
  entries?: DirEntry[]
}

// --- config (settings panel) ---

// --- workspace file browsing / git changes (right panel) ---

export interface WorkspaceFileEntry {
  name: string
  path: string // workspace-relative path
  kind: 'dir' | 'file' | string
  size?: number
  mod_time?: string
}

export interface WorkspaceFileList {
  path: string
  entries?: WorkspaceFileEntry[]
  truncated?: boolean
}

export interface WorkspaceFileContent {
  path: string
  size: number
  truncated?: boolean
  binary?: boolean
  content?: string
}

export type ApprovalMode = 'request-approval' | 'auto-review' | 'full-access'

export interface SessionApprovalMode {
  mode: ApprovalMode
  full_access_allowed: boolean
}

export interface GitFileEntry {
  path: string
  status?: string // M/A/D/R/T (tracked files) or U (untracked)
  staged?: boolean
  unstaged?: boolean
  adds?: number
  dels?: number
  no_stat?: boolean // binary or untracked: no line stats
}

export interface WorkspaceGitStatus {
  is_git?: boolean
  branch?: string
  files?: GitFileEntry[]
  adds?: number
  dels?: number
}

export interface WorkspaceGitDiff {
  path: string
  diff?: string
  truncated?: boolean
  untracked?: boolean
  is_dir?: boolean // untracked directory: no meaningful diff
}

// composer @ file completion
export interface WorkspaceFileMatch {
  path: string
  name: string
  kind: 'dir' | 'file' | string
}

export interface WorkspaceFileSearchResult {
  query: string
  matches?: WorkspaceFileMatch[]
  truncated?: boolean
}

export interface ConfigEnvelope {
  path: string
  exists: boolean
  revision: string
  config: Record<string, unknown>
}

export interface ApplyReport {
  immediate?: string[]
  next_turn?: string[]
  restart?: string[]
}

export interface PutConfigResult {
  revision?: string
  applied?: ApplyReport
  apply_error?: string
}

export interface SecretRef {
  kind: string
  name?: string
  field?: string
}

// --- Skills ---

export interface SkillInfo {
  name: string
  description?: string
  path: string
  scope?: string
  disabled?: boolean
}

export interface SkillGroup {
  workspace_name: string
  root?: string
  skills?: SkillInfo[]
  issues?: string[]
}

export interface SkillListResult {
  enabled?: boolean
  reason?: string
  groups?: SkillGroup[]
}

// --- MCP ---

export interface McpTool {
  name: string
  description?: string
}

export interface McpServerStatus {
  name: string
  connected?: boolean
  error?: string
  tools?: McpTool[]
}

// --- environment report (settings-system-dev environment) ---

export interface EnvTool {
  name: string
  found?: boolean
  path?: string
}

export interface EnvDir {
  path: string
  source?: 'config' | 'static' | 'glob' | string
  status?: 'prepended' | 'existing' | 'missing' | string
}

export interface EnvironmentReport {
  tools?: EnvTool[]
  dirs?: EnvDir[]
  effective_path?: string
}

// --- sharing ---

export interface ShareEndpoint {
  enabled?: boolean
  url?: string
  error?: string
}

export interface ShareCreateResult {
  path: string
  url?: string
}

export interface SharedView {
  approval_results?: ApprovalResult[]
  turn_closures?: TurnClosure[]
  title?: string
  session_id?: string
  updated_at?: string
  messages?: Message[]
  turn_summaries?: TurnSummary[]
}

// --- other responses ---

export interface SetModelResult {
  Meta?: { Reasoning?: { Effort?: string; BudgetTokens?: number } }
  Window?: ContextWindow | null
  window?: ContextWindow | null
  Reasoning?: SetReasoningResult
}

export interface SetReasoningResult {
  Effective?: ReasoningSpec
  Overridden?: boolean
  overridden?: boolean
  fallback_from?: string
  model?: ModelSelection
  event_seq?: number
}

// --- Execution-trace maze (GET /v1/sessions/{id}/maze and
// /v1/shared/{token}/maze; mirrors the Go Maze* types in
// internal/app/maze.go) ---

export type MazeVerdict = 'ok' | 'answer' | 'error' | 'deadend' | 'retry' | 'pending'
export type MazeToolPhase =
  'pending' | 'awaiting_approval' | 'queued' | 'running' | 'awaiting_result'

export interface MazeTool {
  name: string
  args: string // bar label
  args_full?: string // detail panel
  s: number // start (seconds since the lane's first user message)
  e: number | null // null until an end is known; not proof of execution
  dur: number
  phase?: MazeToolPhase // transient; omitted once a result is committed
  res: string // hover excerpt
  res_full?: string // detail panel
  v: MazeVerdict
  why?: string
  call_id: string
  status?: string
  child_id?: string // sub-session spawned by delegate_task
}

export interface MazeNode {
  step: number
  turn: number
  s: number
  e: number
  tools: MazeTool[]
  rz: number // reasoning block count
  rz_txt?: string // reasoning excerpt
  rz_ms?: number // summed reasoning wall-clock span (ms)
  in_tok?: number | null
  rz_tok?: number | null
  out_tok?: number | null
  v: MazeVerdict
  why?: string
  sub?: boolean // aggregated sub-agent detour node
  label?: string
  attach?: number // main-path step this detour hangs off
  msg_seq?: number // chat-jump anchor
  retries?: number // model-request retry waits
  live?: boolean // in-flight step (growing)
}

export interface MazeStats {
  steps: number
  tools: number
  rz: number
  rz_ms?: number
  in_tok: number
  rz_tok: number
  out_tok: number
  t: number
  main: number
  detours: number
}

export interface MazeLane {
  key: string
  session_id: string
  title?: string
  model?: string
  main: MazeNode[]
  detours: MazeNode[]
  stats: MazeStats
}

export interface MazeData {
  tmax: number
  lanes: MazeLane[]
}
