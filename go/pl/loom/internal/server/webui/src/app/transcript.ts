// transcript.ts — framework-agnostic message-flow controller: event → block
// model dispatch.
// State comes only from snapshot (first paint) + SSE (everything after);
// unknown kinds are always ignored.
// Logic mirrors the legacy static/js/components/transcript.js, but produces a
// data model (BlockModel) instead of touching the DOM; the React view layer
// (components/TranscriptView) subscribes to the model and renders. The
// streaming throttle curve matches the legacy version (60ms min interval + rAF
// batching).

import type {
  ApprovalDecision,
  ApprovalRequestedPayload,
  ApprovalResolvedPayload,
  ArtifactRef,
  ContextCompactedPayload,
  FailurePayload,
  ImagePayload,
  QuestionPayload,
  RuntimeEvent,
  ToolCompletedPayload,
  ToolPreparedPayload,
  TurnFileChange,
} from '../protocol/events'
import type {
  Message,
  RevertOutcome,
  RunChangeStat,
  Snapshot,
  ToolResult,
  TurnSummary,
  TurnClosure,
} from '../protocol/types'
import { diffForToolCall } from '../lib/diff'
import {
  continuesSnapshotRun,
  hasCompleteFinalReferences,
  snapshotBodyComplete,
  snapshotReadingHolds,
} from '../lib/toolGroups'
import { Store } from '../store/store'

function sameClosure(a: TurnClosure, b: TurnClosure): boolean {
  const left = a.final_answer_message_ids || []
  const right = b.final_answer_message_ids || []
  return (
    a.run_id === b.run_id &&
    a.outcome === b.outcome &&
    left.length === right.length &&
    left.every((id, index) => id === right[index])
  )
}

// --- block model ---

// Image attachments on user messages: artifact reference ({id, size}) or
// inline base64 ({data}).
export type UserImage = ArtifactRef | ImagePayload

export function isInlineImage(img: UserImage): img is ImagePayload {
  return (img as ImagePayload).data != null
}

export interface ToolCompletion {
  status?: string
  duration_ms?: number
  preview?: string
  full_text?: string
  error_message?: string
  error?: string
  images?: { media_type: string; data: string }[]
  artifacts?: ArtifactRef[]
  image_reference?: string
  // Snapshots retain the content flag. Live events emit image_reference only
  // for a present-only artifact, so they need no separate flag per artifact.
  snapshotPresentOnlyIds?: string[]
}

interface PendingApproval {
  kind: 'pending'
  payload: ApprovalRequestedPayload & { approval_id: string }
  resolving?: boolean
}

export interface ResolvedApproval {
  kind: 'resolved'
  approvalId: string
  decision: ApprovalDecision
  actor?: string
  reviewer?: ApprovalResolvedPayload['reviewer']
  reason?: string
}

export type ToolApproval = PendingApproval | ResolvedApproval

interface ApprovalEntry {
  approval: ToolApproval
  runId?: string
  callId?: string
  argsHash?: string
  fallbackId?: string
  // A successful POST disables the waiter, but the SSE result remains authoritative.
  optimistic?: boolean
}

function approvalKey(approvalId: string, reviewer?: ApprovalResolvedPayload['reviewer']) {
  return `${reviewer === 'auto_review' ? 'auto' : 'human'}:${approvalId}`
}

function sameApprovalBinding(entry: ApprovalEntry, callId?: string, runId?: string) {
  return (
    (!callId || !entry.callId || callId === entry.callId) &&
    (!runId || !entry.runId || runId === entry.runId)
  )
}

export interface AssistantActionContext {
  createdAt?: string
  runId?: string
  feedback?: string // "up" | "down" | ""
}

interface Base {
  id: string
  v: number // change version: the comparison basis for React memo
  sourceMessageId?: string
  sourceRole?: string
  sourcePromptKind?: string
  sourceRequestId?: string
  runId?: string
  sourceBodyComplete?: boolean
  appendOrder?: number
}

// Distributive Omit: Omit each union member individually (plain Omit would
// collapse the union to its common properties)
type DistributiveOmit<T, K extends keyof never> = T extends unknown ? Omit<T, K> : never

export type BlockModel = Base &
  (
    | { kind: 'user'; text: string; createdAt?: string; images?: UserImage[] }
    | { kind: 'assistant'; text: string; actions?: AssistantActionContext }
    | { kind: 'stream'; text: string }
    | { kind: 'reasoning'; text: string; durationMs?: number; live?: boolean }
    | { kind: 'thinking' }
    | {
        kind: 'tool'
        callId?: string
        toolName: string
        target?: string
        diff?: string
        // Lazy diff params for snapshot rebuilds: edit/write history diffs are not in the
        // snapshot, so recompute them locally (LCS 400×400 cap); ToolBlock computes on demand
        // when the block enters the render window instead of computing them during the rebuild.
        diffArgs?: { name: string; args: unknown }
        approvals?: readonly ToolApproval[]
        completion?: ToolCompletion
        // The receipt is attached to the call row, which can precede the
        // receipt itself. Keep the actual boundary for answer image selection.
        completionOrder?: number
        completionUnverified?: boolean // no unique, final same-run result in the snapshot
      }
    | { kind: 'approval'; approval: PendingApproval } // actionable fallback until the tool arrives
    | { kind: 'question'; payload: QuestionPayload; resolving?: boolean }
    | { kind: 'notice'; text: string; warn?: boolean; queuedPromptId?: string }
    | { kind: 'fatal'; text: string }
    | { kind: 'interrupted'; text: string }
    | { kind: 'compact'; payload: ContextCompactedPayload }
    | { kind: 'image'; mediaType: string; data: string }
    | { kind: 'artifact'; artifact: ArtifactRef }
    // Closing review summary of a finished turn: the per-path write-tool
    // projection (server: TurnFinishedPayload.changes live, snapshot
    // turn_summaries on rebuild). Live only when the turn wrote files.
    // revertNote appears after a per-turn revert; revertWarn marks partial
    // outcomes (conflicts / uncapturable paths).
    | {
        kind: 'turn_summary'
        runId: string
        cancelled?: boolean
        failed?: boolean
        changes: TurnFileChange[]
        reverting?: boolean
        revertNote?: string
        revertWarn?: boolean
      }
  )

// State of in-session full-text search: the view layer (TranscriptSearch) holds a
// local copy of the input text and writes it here debounced on each change; matches
// is the hit block id list, navSeq increments on every query change/page turn — the view layer scrolls to position on it (same mechanism as followSeq).
export interface TranscriptSearchState {
  query: string
  matches: string[]
  index: number
  navSeq: number
}

export interface TranscriptState {
  blocks: BlockModel[]
  closures: TurnClosure[]
  activeRunIds: string[]
  deferredClosureRunIds: string[]
  readingClosureRunIds: string[]
  unknownActivity: boolean
  // Scroll-follow intent: the view layer uses this to decide whether to snap
  // to bottom after render.
  // forceFollow forces a snap for new blocks (not cancelled by user scrolling
  // before the rAF); following is the streaming follow.
  following: boolean
  followSeq: number // bumped on every snap-to-bottom request (view-layer effect trigger)
  // Preserve scroll on resync: the caller writes the pre-rebuild scrollTop
  // before applySnapshot(preserveScroll); the view layer restores it after the
  // DOM rebuild and clears it.
  preserveScrollTop?: number | null
  search: TranscriptSearchState | null
}

// --- IO dependencies (injected by AppController) ---

export interface TranscriptIO {
  resolveApproval: (
    payload: ApprovalRequestedPayload,
    decision: ApprovalDecision,
  ) => Promise<{ resolved: true }>
  answerQuestion: (questionId: string, answer: unknown) => Promise<unknown>
  sendFeedback?: (runId: string, value: 0 | 1) => Promise<unknown>
  getFeedback?: (runId: string) => string
  // Per-turn file revert (the turn-summary block's revert action):
  // restores the workspace files one run mutated; absent in read-only
  // surfaces (share page) where the button must not render.
  revertRun?: (runId: string) => Promise<RevertOutcome>
  // Per-turn review projection (per-path +/− stats and inline diffs,
  // ledger-before vs current workspace content — git-free). Absent on the
  // share page, where blocks must fall back to their static rows.
  runChanges?: (runId: string) => Promise<RunChangeStat[]>
  onQueueGap?: (revision: number) => void
  onError: (e: Error & { code?: string }) => void
}

let nextBlockId = 1

const STREAM_RENDER_MIN_INTERVAL_MS = 60

export class TranscriptController {
  readonly store = new Store<TranscriptState>({
    blocks: [],
    closures: [],
    activeRunIds: [],
    deferredClosureRunIds: [],
    readingClosureRunIds: [],
    unknownActivity: false,
    following: true,
    followSeq: 0,
    search: null,
  })

  private io: TranscriptIO
  private sourceContext: {
    sourceMessageId?: string
    sourceRole?: string
    sourcePromptKind?: string
    sourceRequestId?: string
    runId?: string
    sourceBodyComplete?: boolean
  } = {}
  private responseBlocks = new Set<string>()
  private canonicalResponses = new Set<string>()
  private finishedRuns = new Set<string>()
  private streamId: string | null = null // current stream block id
  private streamBuf = ''
  private streamScheduled = false
  private streamDestroyed = false
  private streamLastRender = 0
  // Per-run review stats, cached: the block refetches after a revert
  // (revertRun invalidates), otherwise disk drift is accepted lazily.
  private runChangesCache = new Map<string, Promise<RunChangeStat[]>>()
  private reasoningId: string | null = null
  private reasoningStartTs = '' // first delta's event time, for the thinking duration
  // Merged-frame rendering for reasoning, symmetric to streamBuf: high-frequency reasoning_delta
  // no longer triggers a full blocks scan + store emit per delta (previously find+map double O(N), same chained cost as stream).
  private reasoningBuf = ''
  private reasoningScheduled = false
  private reasoningLastRender = 0
  private thinkingId: string | null = null
  private tools = new Map<string, Map<string | undefined, string[]>>() // call_id → run_id → block ids
  private approvals = new Map<string, ApprovalEntry>() // reviewer class + approval_id → waiter or receipt
  private questions = new Map<string, string>() // question_id → block id
  // Queue revisions are independent of event_seq. An absent revision uses
  // the legacy FIFO notices, while revision zero already opts into ID-based updates.
  private queueRevision: number | undefined
  private queuedPromptBlocks = new Map<string, string>() // prompt ID → notice block ID
  private steers: { id: string; text: string }[] = [] // legacy steer notices (FIFO)
  private followups: { id: string; text: string }[] = [] // legacy followup notices (FIFO)
  private forceFollow = false
  // An explicit jump into history must survive new blocks, not just deltas.
  private pinnedReadingPosition = false
  private pendingStreamTs = '' // first text_delta event time, stamped into the action row at finalize
  private turnAssistantId: string | null = null // latest assistant block of this turn (action row attaches at turn end)
  private turnAssistantTs = ''
  private turnRunID = '' // run id of this turn (feedback vote + turn summary target)
  private previousTurnRunId = '' // turn.started carries the previous run's envelope ID
  private turnCancelled = false // run.cancelled seen for the current turn
  private turnErrorShown = false
  // Staging during applySnapshot rebuild: the whole snapshot's blocks pile up in a
  // local array, committed in a single store.update (avoids per-block O(N) array copies and render ticks).
  private batchedBlocks: BlockModel[] | null = null

  constructor(io: TranscriptIO) {
    this.io = io
  }

  // --- scroll following (reported/consumed by the view layer) ---

  // View-layer scroll event report: within threshold of the bottom counts as
  // following.
  // No emit when the value is unchanged (scroll events are high-frequency;
  // avoid useless broadcasts).
  setFollowing(following: boolean) {
    if (following) this.pinnedReadingPosition = false
    if (this.store.get().following === following) return
    this.store.update((s) => {
      s.following = following
    })
  }

  pinReadingPosition() {
    this.pinnedReadingPosition = true
    this.forceFollow = false
    this.setFollowing(false)
  }

  // Request a snap-to-bottom after render. force=true (new block / approval
  // card / question card): record the forced intent first, so it still scrolls
  // even if a user scroll event flips following back to false before the rAF
  // callback.
  private requestFollow(force: boolean) {
    if (force) this.forceFollow = true
    if (!this.store.get().following && !this.forceFollow) return
    requestAnimationFrame(() => {
      const follow = this.forceFollow || this.store.get().following
      this.forceFollow = false
      if (follow) {
        this.store.update((s) => {
          s.followSeq++
        })
      }
    })
  }

  // Follow-button click: pin to bottom immediately.
  followNow() {
    this.pinnedReadingPosition = false
    this.store.update((s) => {
      s.following = true
      s.followSeq++
    })
  }

  holdProcessRuns(runIds: readonly string[]) {
    const state = this.store.get()
    const next = [...new Set([...state.readingClosureRunIds, ...runIds])]
    if (next.length === state.readingClosureRunIds.length) return
    this.store.update((s) => {
      s.readingClosureRunIds = next
    })
  }

  releaseProcessHold(runId: string) {
    this.store.update((s) => {
      s.readingClosureRunIds = s.readingClosureRunIds.filter((id) => id !== runId)
    })
  }

  // --- block operations ---

  private append(block: DistributiveOmit<BlockModel, 'id' | 'v'>, forceFollow = true): string {
    const follow = forceFollow && !this.pinnedReadingPosition
    const appendOrder = nextBlockId++
    const id = 'b' + appendOrder
    block = { ...this.sourceContext, ...block, appendOrder }
    if (block.kind === 'notice' && block.queuedPromptId)
      this.queuedPromptBlocks.set(block.queuedPromptId, id)
    if (!this.batchedBlocks && ['assistant', 'stream', 'reasoning', 'tool'].includes(block.kind))
      this.responseBlocks.add(id)
    if (this.batchedBlocks) {
      this.batchedBlocks = [...this.batchedBlocks, { ...block, id, v: 0 } as BlockModel]
    } else {
      this.store.update((s) => {
        s.blocks = [...s.blocks, { ...block, id, v: 0 } as BlockModel]
        if (follow) s.following = true
      })
      this.requestFollow(follow)
    }
    return id
  }

  // findIndex+slice replaces the previous map(): single linear scan and no
  // per-element closure/allocation when the target isn't in the list.
  private patchBlock(id: string, patch: Partial<BlockModel>) {
    const blocks = this.blocksNow()
    const i = blocks.findIndex((b) => b.id === id)
    if (i < 0) return
    const next = blocks.slice()
    next[i] = { ...next[i], ...patch, v: next[i].v + 1 } as BlockModel
    this.setBlocks(next)
  }

  private removeBlock(id: string | null) {
    if (!id) return
    this.setBlocks(this.blocksNow().filter((b) => b.id !== id))
  }

  clear() {
    this.sourceContext = {}
    this.responseBlocks.clear()
    this.canonicalResponses.clear()
    this.finishedRuns.clear()
    this.streamId = null
    this.streamBuf = ''
    this.streamScheduled = false
    this.streamDestroyed = false
    this.reasoningId = null
    this.reasoningStartTs = ''
    this.reasoningBuf = ''
    this.reasoningScheduled = false
    this.reasoningLastRender = 0
    this.thinkingId = null
    this.tools.clear()
    this.approvals.clear()
    this.questions.clear()
    this.queueRevision = undefined
    this.queuedPromptBlocks.clear()
    this.steers = []
    this.followups = []
    this.forceFollow = false
    this.pinnedReadingPosition = false
    this.pendingStreamTs = ''
    this.turnAssistantId = null
    this.turnAssistantTs = ''
    this.turnRunID = ''
    this.previousTurnRunId = ''
    this.turnCancelled = false
    this.turnErrorShown = false
    this.store.update((s) => {
      s.blocks = []
      s.closures = []
      s.activeRunIds = []
      s.deferredClosureRunIds = []
      s.readingClosureRunIds = []
      s.unknownActivity = false
      s.following = true
      s.search = null // session switch/clear: search closes with the session
    })
  }

  // --- feedback context: no thumbs up/down when runId is empty (old messages
  // without a trace) ---
  private fbAction(runId: string): AssistantActionContext | undefined {
    if (!runId || !this.io.sendFeedback) return undefined
    return {
      runId,
      feedback: this.io.getFeedback ? this.io.getFeedback(runId) : '',
    }
  }

  // --- block storage helpers ---

  // Reads/writes of the block list go through these two helpers so that
  // applySnapshot can stage an entire rebuild in a local array and commit it
  // in a single store.update (per-block update+emit on a long snapshot is
  // O(N²) work and one render tick per message).
  private blocksNow(): BlockModel[] {
    return this.batchedBlocks ?? this.store.get().blocks
  }

  private setBlocks(blocks: BlockModel[]): void {
    if (this.batchedBlocks) {
      this.batchedBlocks = blocks
      return
    }
    this.store.update((s) => {
      s.blocks = blocks
    })
  }

  // At turn end, attach the action row (copy/feedback + time) to the final
  // assistant block of the turn.
  private attachTurnActions() {
    if (!this.turnAssistantId) return
    const createdAt = this.turnAssistantTs
    const fb = this.fbAction(this.turnRunID)
    // findIndex+slice like patchBlock, but with a wider kind predicate and an
    // in-place rewriting idempotency guard (map() would allocate for all
    // non-matching blocks).
    const blocks = this.blocksNow()
    const i = blocks.findIndex(
      (b) => b.id === this.turnAssistantId && (b.kind === 'assistant' || b.kind === 'stream'),
    )
    if (i < 0) return
    const b = blocks[i]
    if (b.kind === 'assistant' && b.actions) return // idempotent
    const next = blocks.slice()
    // ...b already carries text (both 'assistant' and 'stream' have it); the
    // explicit re-assignment below only pins the kind/actions/v overrides.
    next[i] = {
      ...b,
      kind: 'assistant',
      actions: { createdAt, ...fb },
      v: b.v + 1,
    } as BlockModel
    this.setBlocks(next)
  }

  // --- thinking animation (waiting for model output) ---

  private showThinking(source?: Pick<Base, 'runId' | 'sourceRequestId'>, forceFollow = true) {
    if (this.thinkingId) return
    this.thinkingId = this.append({ kind: 'thinking', ...source }, forceFollow)
  }

  private hideThinking() {
    this.removeBlock(this.thinkingId)
    this.thinkingId = null
  }

  // --- first paint: snapshot → blocks (§3.3) ---

  // preserveScroll (same-session resync / reconnect rebuild): keep the scroll
  // position when the user is reading up, instead of unconditionally snapping
  // to bottom. Returns whether scroll was preserved — the view layer restores
  // scrollTop accordingly.
  applySnapshot(snap: Snapshot, { preserveScroll = false } = {}): { preserved: boolean } {
    const previous = { ...this.store.get() }
    const wasFollowing = previous.following
    const wasPinned = this.pinnedReadingPosition
    const previousHolds = preserveScroll ? previous.readingClosureRunIds : []
    const previouslyDeferred = preserveScroll ? previous.deferredClosureRunIds : []
    const previousApprovals = preserveScroll ? new Map(this.approvals) : undefined
    const selected =
      typeof window !== 'undefined' &&
      !!window.getSelection() &&
      !window.getSelection()!.isCollapsed
    this.clear()
    // Staged rebuild: the whole snapshot's blocks pile up in a local array and commit in
    // one final store.update (previously one update+emit per block — a 1K-message snapshot
    // meant hundreds of O(N) full array copies and render ticks, plus per-block requestFollow stacking into duplicate snap-to-bottom).
    this.batchedBlocks = []
    try {
      this.buildFromSnapshot(snap, previousApprovals)
    } finally {
      const staged = this.batchedBlocks
      this.batchedBlocks = null
      if (staged) {
        this.store.update((s) => {
          s.blocks = staged
          s.closures = snap.turn_closures || []
          s.readingClosureRunIds = snapshotReadingHolds(
            s.closures,
            previous.closures,
            previousHolds,
            previouslyDeferred,
            preserveScroll,
            wasFollowing,
            selected,
          )
          const running = ['running', 'awaiting_approval', 'cancelling', 'booting'].includes(
            snap.state || '',
          )
          s.activeRunIds = running && this.turnRunID ? [this.turnRunID] : []
          for (const closure of s.closures) {
            if (!running || closure.run_id !== this.turnRunID) this.finishedRuns.add(closure.run_id)
          }
          s.unknownActivity = (running && !this.turnRunID) || this.questions.size > 0
          s.following = true
        })
      }
    }
    if (preserveScroll && !wasFollowing) {
      // Appends during the rebuild already set following/forceFollow and
      // queued snap-to-bottom rAFs; those callbacks fire only after this
      // synchronous method returns, so resetting here suppresses them. The
      // caller (view layer) restores the viewport to its pre-rebuild position.
      this.pinnedReadingPosition = wasPinned
      this.store.update((s) => {
        s.following = false
      })
      this.forceFollow = false
      return { preserved: true }
    }
    this.store.update((s) => {
      s.followSeq++
    })
    return { preserved: false }
  }

  private buildFromSnapshot(
    snap: Snapshot,
    previousApprovals?: ReadonlyMap<string, ApprovalEntry>,
  ) {
    const histTools = new Map<string, { runId?: string; final: boolean; paired: boolean }>()
    let lastAssistantId: string | null = null
    let lastAssistantText = ''
    let lastTs = ''
    let lastRunId = ''

    // Per-turn file-change projection (server-derived, keyed by run_id — the
    // same run_id stamped into assistant message metadata): each becomes a
    // closing turn_summary block appended at its turn boundary.
    const summariesByRun = new Map<string, TurnSummary>()
    for (const ts of snap.turn_summaries || []) {
      if (ts.run_id && (ts.changes?.length ?? 0) > 0) summariesByRun.set(ts.run_id, ts)
    }
    const emittedSummaries = new Set<string>()
    const emitTurnSummary = (runId: string) => {
      if (!runId || emittedSummaries.has(runId)) return
      const ts = summariesByRun.get(runId)
      if (!ts) return
      emittedSummaries.add(runId)
      this.append({
        kind: 'turn_summary',
        sourceMessageId: undefined,
        sourceBodyComplete: undefined,
        runId,
        cancelled: ts.cancelled,
        failed: ts.failed,
        changes: ts.changes || [],
      })
    }

    const closeTurn = () => {
      if (!lastAssistantId) return
      const createdAt = lastTs
      const fb = this.fbAction(lastRunId)
      const id = lastAssistantId
      const blocks = this.blocksNow()
      const i = blocks.findIndex((b) => b.kind === 'assistant' && b.id === id)
      if (i >= 0) {
        const b = blocks[i]
        if (b.kind === 'assistant') {
          const next = blocks.slice()
          next[i] = { ...b, actions: { createdAt, ...fb }, v: b.v + 1 }
          this.setBlocks(next)
        }
      }
      lastAssistantId = null
    }

    const messages = snap.messages || []
    for (const [messageIndex, m] of messages.entries()) {
      if (m.id && m.role === 'assistant') this.canonicalResponses.add(m.id)
      this.sourceContext = {
        sourceMessageId: m.id || undefined,
        sourceRole: m.role,
        sourcePromptKind: m.metadata?.kind,
        runId: m.metadata?.run_id || undefined,
        sourceBodyComplete: snapshotBodyComplete(m),
      }
      let textRun: string[] = []
      // Image attachments on user messages: collected and rendered into the
      // bubble together with the text (images above text), not as standalone
      // blocks after the bubble.
      let userImages: UserImage[] = []
      const createdAt = m.created_at || ''
      const flushText = () => {
        if (textRun.length === 0 && userImages.length === 0) return
        const text = textRun.join('\n')
        const images = userImages
        textRun = []
        userImages = []
        if (
          m.role === 'user' &&
          ['goal_continue', 'plan_reconcile'].includes(m.metadata?.kind || '')
        ) {
          this.append({ kind: 'notice', text })
        } else if (m.role === 'user') {
          if (!continuesSnapshotRun(messages, messageIndex, lastRunId)) {
            closeTurn()
            emitTurnSummary(lastRunId)
          }
          this.append({ kind: 'user', text, createdAt, images })
        } else if (m.role !== 'assistant') {
          // System/developer/unknown roles are visible context, never process.
          this.append({ kind: 'notice', text })
        } else {
          // Feedback target: the agent loop has stamped run_id metadata when
          // persisting the message
          const runId = (m.metadata && m.metadata.run_id) || ''
          if (runId) lastRunId = runId
          if (m.status === 'interrupted') {
            // Partial message from an interrupted stream: render as a
            // persistent interrupted block, not a normal assistant block —
            // otherwise the error trace vanishes after switching sessions
            lastAssistantId = this.append({
              kind: 'interrupted',
              text: (text ? text + '\n' : '') + '[interrupted]',
            })
            lastAssistantText = ''
          } else {
            lastAssistantId = this.append({ kind: 'assistant', text })
            lastAssistantText = text
          }
          lastTs = createdAt
        }
      }
      if (m.role === 'assistant' && m.metadata?.run_id) {
        const runId = m.metadata.run_id
        if (lastRunId && lastRunId !== runId) {
          closeTurn()
          emitTurnSummary(lastRunId)
        }
        lastRunId = runId
      }
      for (const p of m.parts || []) {
        switch (p.kind) {
          case 'text':
            if (p.text) textRun.push(p.text)
            break
          case 'reasoning':
            flushText()
            if (p.reasoning?.text) {
              // duration_ms is persisted with the reasoning part (stamped by the agent
              // at seal time): rebuilt history shows the span too, not just live turns.
              this.append({
                kind: 'reasoning',
                text: p.reasoning.text,
                durationMs: p.reasoning.duration_ms || undefined,
              })
            }
            break
          case 'tool_call': {
            flushText()
            if (p.tool_call) {
              // Diffs are not persisted (they only exist in the live
              // tool.prepared payload): rebuild computes them lazily from
              // edit/write arguments when the block becomes visible (see
              // diffArgs on the tool block model; diff.ts diffForToolCall)
              const id = this.append({
                kind: 'tool',
                callId: p.tool_call.id,
                toolName: p.tool_call.name || 'tool',
                target: histTarget(p.tool_call),
                diffArgs: { name: p.tool_call.name || '', args: p.tool_call.arguments },
              })
              if (p.tool_call.id) {
                histTools.set(id, {
                  runId: this.sourceContext.runId,
                  final: m.role === 'assistant' && m.status === 'final',
                  paired: false,
                })
                this.indexTool(p.tool_call.id, this.sourceContext.runId, id)
              }
            }
            break
          }
          case 'tool_result':
            flushText()
            if (p.tool_result) {
              const id = this.findTool(p.tool_result.call_id, this.sourceContext.runId)
              const call = id ? histTools.get(id) : undefined
              if (id && call) {
                this.patchBlock(id, {
                  completion: histCompletion(p.tool_result),
                  completionOrder: nextBlockId,
                  completionUnverified:
                    call.paired ||
                    !call.final ||
                    !this.sourceContext.sourceBodyComplete ||
                    call.runId !== this.sourceContext.runId,
                })
                call.paired = true
              }
            }
            break
          case 'image':
            // Inline image parts of user messages (historical data) also go
            // into the bubble.
            if (m.role === 'user' && p.image) {
              userImages.push({
                media_type: p.image.media_type,
                data: p.image.data,
              })
              break
            }
            flushText()
            if (p.image) {
              this.append({ kind: 'image', mediaType: p.image.media_type, data: p.image.data })
            }
            break
          case 'artifact_ref':
            // User attachments (artifact refs) go into the bubble; no flush,
            // so the images stay in the same block as the text.
            if (m.role === 'user' && p.artifact && !p.model_only) {
              userImages.push(p.artifact)
              break
            }
            flushText()
            // model_only images are for the model only; the display channel
            // renders a text reference (see the same-name filter in
            // histCompletion).
            if (p.artifact && !p.model_only) {
              this.append({ kind: 'artifact', artifact: p.artifact })
            }
            break
          default:
            break
        }
      }
      flushText()
    }
    this.sourceContext = {}
    const running = ['running', 'awaiting_approval', 'cancelling', 'booting'].includes(
      snap.state || '',
    )
    if (running) {
      // Trust the current run even before its first assistant message. For a
      // legacy snapshot, use its last assistant only if still in that run.
      let lastAssistantIndex = messages.length - 1
      while (lastAssistantIndex >= 0 && messages[lastAssistantIndex].role !== 'assistant')
        lastAssistantIndex--
      const closed = (snap.turn_closures || []).some((c) => c.run_id === lastRunId)
      const laterPrompt = messages
        .slice(lastAssistantIndex + 1)
        .some((m) => m.role === 'user' && m.metadata?.run_id !== lastRunId)
      this.turnRunID = snap.run_id || (!closed && !laterPrompt ? lastRunId : '')
    }
    for (const pr of snap.pending_requests || []) {
      if (pr.kind === 'approval' && pr.approval) {
        const id = pr.approval.approval_id
        this.addApprovalRequest(
          pr.approval,
          snap.run_id || this.turnRunID || undefined,
          id ? previousApprovals?.get(approvalKey(id)) : undefined,
        )
      }
    }
    // A result wins over an overlapping waiter with the same binding, and may
    // recover missing binding fields from it. Historical results otherwise
    // never inherit the current snapshot run.
    for (const result of snap.approval_results || [])
      this.recordApprovalResult(result, result.run_id)
    this.syncApprovalBlocks()
    for (const pr of snap.pending_requests || []) {
      if (pr.kind === 'question' && pr.question) this.addQuestionCard(pr.question)
    }
    // The new snapshot omits pending_prompts when empty. Do not fall back
    // to the legacy text mirrors if the queue revision is present.
    if (snap.queue_revision !== undefined || snap.pending_prompts !== undefined) {
      this.queueRevision = snap.queue_revision ?? 0
      for (const prompt of snap.pending_prompts || [])
        this.addQueueNotice(prompt.text, !!prompt.followup, prompt.id)
    } else {
      for (const text of snap.pending_steers || []) this.addQueueNotice(text, false)
      for (const text of snap.pending_followups || []) this.addQueueNotice(text, true)
    }
    // Persistent error block for the last failed turn: live-path error blocks
    // are not rebuilt from snapshot — without this, failure traces disappear
    // after switching sessions / refreshing
    if (snap.last_error && snap.last_error.message) {
      this.append({ kind: 'fatal', text: failureText(snap.last_error) })
      this.turnErrorShown = true
    }
    // The snapshot may cut mid-turn: an in-flight turn gets no action row
    // (left to the turn-terminal event; state hands off to the live path); a
    // finished turn is closed out here with its action row.
    if (running) {
      if (this.turnRunID && lastRunId === this.turnRunID) {
        this.turnAssistantId = lastAssistantId
        this.turnAssistantTs = lastTs
      } else {
        closeTurn()
        emitTurnSummary(lastRunId)
      }
      void lastAssistantText
    } else {
      closeTurn()
      emitTurnSummary(lastRunId)
    }
  }

  private clearReplayedResponseDraft(evt: RuntimeEvent) {
    // run_id alone cannot distinguish model requests. Unknown ownership must
    // leave a potentially newer draft intact, even when text happens to match.
    if (!evt.request_id || !evt.run_id) return
    const belongs = (id: string | null) => {
      const b = id ? this.blocksNow().find((block) => block.id === id) : undefined
      return (
        !!b && !b.sourceMessageId && b.runId === evt.run_id && b.sourceRequestId === evt.request_id
      )
    }
    const discardedStream = belongs(this.streamId) ? this.streamId : null
    if (discardedStream) {
      this.discardStream()
      this.responseBlocks.delete(discardedStream)
      if (this.turnAssistantId === discardedStream) this.turnAssistantId = null
    }
    if (belongs(this.reasoningId)) {
      const id = this.reasoningId!
      this.reasoningId = null
      this.reasoningBuf = ''
      this.reasoningStartTs = ''
      this.removeBlock(id)
      this.responseBlocks.delete(id)
    }
    if (belongs(this.thinkingId)) this.hideThinking()
  }

  // --- SSE event dispatch (§5; unknown kinds ignored) ---

  handleEvent(evt: RuntimeEvent, turnId?: string): false | void {
    if (evt.kind === 'approval.resolved') {
      const result = this.recordApprovalResult(evt.payload, evt.run_id || undefined)
      if (!result) return false
      this.syncApprovalBlocks()
      // Receipt-only, replayed and out-of-turn events must not change waiting,
      // thinking or run ownership. A canonical SSE result after a local POST
      // still updates the composer, but does not restart the thinking block.
      if (!result.settledWaiter || this.isInactiveApprovalRun(result.runId)) return false
      if (result.settledWaiter.approval.kind === 'pending') this.resumeAfterApproval(result.runId)
      return
    }
    if (evt.kind === 'approval.requested') {
      const id = evt.payload?.approval_id
      if (!id) return false
      const entry = this.approvals.get(approvalKey(id))
      const runId = evt.run_id || undefined
      const callId = evt.payload?.call_id
      if (entry) {
        // A request replay can provide binding fields that a legacy receipt
        // omitted, but must never reopen a decision or switch its owner.
        if (
          entry.approval.kind === 'resolved' &&
          sameApprovalBinding(entry, callId, runId) &&
          ((!entry.callId && callId) || (!entry.runId && runId))
        ) {
          entry.callId ||= callId
          entry.runId ||= runId
          this.syncApprovalBlocks()
        }
        return false
      }
      if (this.isInactiveApprovalRun(runId)) return false
    }
    // Queue-only events must not change the current run's lifecycle state.
    if (evt.kind === 'steer.queued') {
      const p = evt.payload
      if (!p) return
      if (p.id && p.revision !== undefined) {
        if (this.advanceQueueRevision(p.revision))
          this.addQueueNotice(p.text || '', p.queue === 'followup', p.id)
      } else if (this.queueRevision === undefined && !p.id && p.revision === undefined) {
        this.addQueueNotice(p.text || p.prompt || '', p.queue === 'followup')
      }
      return
    }
    if (evt.kind === 'steer.dequeued') {
      const p = evt.payload
      if (p?.ids && this.advanceQueueRevision(p.revision)) this.removeQueuedPrompts(p.ids)
      return
    }
    if (evt.kind === 'steer.injected') {
      const id = evt.payload?.message_id
      if (id && this.blocksNow().some((b) => b.kind === 'user' && b.sourceMessageId === id)) return
    }
    if (evt.kind === 'turn.finished' && evt.run_id && this.finishedRuns.has(evt.run_id)) {
      const closure = evt.payload?.closure
      if (
        closure?.run_id === evt.run_id &&
        !this.store.get().closures.some((existing) => sameClosure(existing, closure))
      ) {
        // Preserve conflicting facts, never last-wins. Replayed lifecycle effects
        // must not finalize a newer run's draft, add reviews or change reading intent.
        this.store.update((s) => {
          s.closures = [...s.closures, closure]
        })
      }
      return false
    }
    if (evt.kind === 'turn.finished' || evt.kind === 'run.cancel_requested') {
      if (turnId && evt.payload?.turn_id && evt.payload.turn_id !== turnId) return false
    }
    if (
      evt.kind === 'turn.finished' ||
      evt.kind === 'run.cancel_requested' ||
      evt.kind === 'run.cancelled' ||
      evt.kind === 'runtime.fatal'
    ) {
      const run = evt.run_id
      const active = this.store.get().activeRunIds
      if (
        run &&
        (run === this.previousTurnRunId ||
          this.finishedRuns.has(run) ||
          (active.length > 0 && !active.includes(run)))
      )
        return false
    }
    const p = (evt.payload || {}) as Record<string, unknown>
    // A canonical snapshot can precede the broker watermark. Return before
    // touching run/follow intent or a newer request's draft on completed replay.
    if (
      evt.kind === 'model.response_completed' &&
      typeof p.message_id === 'string' &&
      p.message_id &&
      this.canonicalResponses.has(p.message_id)
    ) {
      this.clearReplayedResponseDraft(evt)
      return
    }
    this.sourceContext = {
      runId: evt.kind === 'turn.started' ? undefined : evt.run_id || undefined,
      sourceRequestId: evt.request_id || undefined,
    }
    if (
      evt.kind === 'turn.started' ||
      (evt.run_id &&
        [
          'model.text_delta',
          'model.reasoning_delta',
          'tool.prepared',
          'approval.requested',
          'question.asked',
        ].includes(evt.kind))
    ) {
      this.store.update((s) => {
        s.unknownActivity = evt.kind === 'turn.started'
        if (evt.kind === 'turn.started') s.activeRunIds = []
        else if (evt.run_id && !s.activeRunIds.includes(evt.run_id))
          s.activeRunIds = [...s.activeRunIds, evt.run_id]
      })
    }
    // run_id follow policy: turn.started's envelope run_id is untrustworthy
    // (at publish time the new run doesn't exist yet — zero value on the first
    // turn, the previous turn's id afterwards); all other events come from the
    // in-loop publishingStore and carry the real run id, so just track the
    // latest non-empty value.
    if (evt.kind === 'turn.started') {
      this.previousTurnRunId = evt.run_id || ''
      this.turnRunID = ''
    } else if (evt.run_id) {
      this.turnRunID = evt.run_id
    }
    switch (evt.kind) {
      case 'turn.started': {
        this.pinnedReadingPosition = false
        this.hideThinking()
        this.responseBlocks.clear()
        // New turn: if the previous turn's reasoning leaked its live state due
        // to reconnect/lost events (flicker leak), seal it here — the live flag
        // must never survive across turns.
        this.finalizeReasoning('')
        this.turnErrorShown = false
        this.turnCancelled = false
        if (this.queueRevision === undefined) {
          this.drainSteerNotices((p.prompt as string) || '')
          this.drainFollowupNotices((p.prompt as string) || '')
        }
        // Image attachments render live from the event payload (artifact refs,
        // authenticated load) — no longer requiring a snapshot replay after
        // switching sessions to become visible.
        this.append({
          kind: 'user',
          text: (p.prompt as string) || '',
          createdAt: evt.time || '',
          images: (p.images as ArtifactRef[]) || undefined,
        })
        // New turn: the previous turn's trailing action row was attached at
        // that turn's end (as its closing marker); this turn's state starts
        // fresh (run_id arrives with later events)
        this.turnAssistantId = null
        this.turnAssistantTs = ''
        this.showThinking()
        break
      }
      case 'turn.finished': {
        const wasReading = !this.store.get().following
        this.hideThinking()
        this.finalizeStream()
        this.finalizeReasoning(evt.time || '')
        this.sweepLiveReasoning()
        this.attachTurnActions()
        this.dropPendingApprovals(evt.run_id || this.turnRunID)
        // Fallback display for turn-level failures not covered by
        // model.request_failed / runtime.fatal (e.g. persistence errors); skip
        // if an error block was already shown
        if (p.error && !this.turnErrorShown) {
          this.append({
            kind: 'fatal',
            text: `Turn failed — ${String(p.error || '').slice(0, 300)}`,
          })
          this.turnErrorShown = true
        }
        // Closing review block: the turn's write-tool file projection (backend
        // aggregates per path over the run's tool.changed events). Cancelled
        // and failed turns show it too — partial writes are exactly the ones
        // the user may want to revert. No run id (untrusted turn.started
        // envelope aside, every in-turn event carries one) ⇒ no revertable
        // identity ⇒ block skipped.
        {
          const changes = (p.changes as TurnFileChange[]) || []
          const runId = this.turnRunID || evt.run_id || ''
          if (runId && changes.length > 0) {
            this.append({
              kind: 'turn_summary',
              runId,
              cancelled: evt.payload?.cancelled ?? this.turnCancelled,
              failed: !!p.error,
              changes,
            })
          }
          this.turnCancelled = false
        }
        this.store.update((s) => {
          s.activeRunIds = s.activeRunIds.filter((id) => id !== evt.run_id)
          s.unknownActivity = false
          const closure = p.closure as TurnClosure | undefined
          if (closure?.run_id && closure.run_id === evt.run_id) {
            if (wasReading)
              s.readingClosureRunIds = [...new Set([...s.readingClosureRunIds, closure.run_id])]
            if (!hasCompleteFinalReferences(s.blocks, closure))
              s.deferredClosureRunIds = [...new Set([...s.deferredClosureRunIds, closure.run_id])]
            // Identical references are a legal snapshot/live overlap; retain
            // distinct conflicting facts for the conservative projection validator.
            if (!s.closures.some((existing) => sameClosure(existing, closure)))
              s.closures = [...s.closures, closure]
          }
        })
        if (evt.run_id) this.finishedRuns.add(evt.run_id)
        break
      }
      case 'model.text_delta':
        this.hideThinking()
        // Body text starting = thinking is over: seal reasoning immediately
        // (live state / duration both end here).
        // Covers the path where "the provider doesn't send response_completed
        // on tool-call responses" — otherwise the thinking block keeps
        // flickering through the entire tool phase.
        this.finalizeReasoning(evt.time || '')
        // Record the first delta's event time, stamped into the message time
        // hint when the draft finalizes
        if (!this.pendingStreamTs && evt.time) this.pendingStreamTs = evt.time
        this.streamAppend((p.delta as string) || '')
        this.requestFollow(false)
        break
      case 'model.reasoning_delta':
        this.hideThinking()
        this.reasoningAppend((p.delta as string) || '', evt.time || '')
        this.requestFollow(false)
        break
      case 'model.response_completed':
        this.hideThinking()
        // Canonical correction: replace the draft wholesale with
        // completed.text (§3.2 iron rule 3)
        if (p.text) {
          this.discardStream()
          this.turnAssistantId = this.append({ kind: 'assistant', text: p.text as string })
          this.turnAssistantTs = evt.time || ''
        } else {
          this.finalizeStream()
        }
        this.finalizeReasoning(evt.time || '')
        if (typeof p.message_id === 'string' && p.message_id && evt.run_id) {
          for (const id of this.responseBlocks) {
            const block = this.blocksNow().find((b) => b.id === id)
            if (block && block.runId === evt.run_id && !block.sourceMessageId)
              this.patchBlock(id, {
                sourceMessageId: p.message_id,
                sourceBodyComplete: block.kind === 'assistant' || block.kind === 'stream',
              })
          }
        }
        if (typeof p.message_id === 'string' && p.message_id)
          this.canonicalResponses.add(p.message_id)
        this.responseBlocks.clear()
        break
      case 'model.request_failed': {
        this.hideThinking()
        // Failure also ends thinking: seal reasoning, otherwise the live state
        // leaks into a permanent flicker
        this.finalizeReasoning(evt.time || '')
        this.sweepLiveReasoning()
        // Same fatal block as the snapshot.last_error rebuild: live and
        // history stay consistent
        this.append({ kind: 'fatal', text: failureText(p as FailurePayload) })
        this.turnErrorShown = true
        break
      }
      case 'model.request_retrying': {
        // Rate-limit/transient error: waiting to retry. Keep the thinking
        // animation so the turn still looks alive instead of silently stuck
        const waitS = Math.max(1, Math.round(((p.wait_ms as number) || 0) / 1000))
        this.append({
          kind: 'notice',
          text: `Model request ${(p.code as string) || 'failed'}; retrying in ${waitS}s (attempt ${(p.attempt as string) || '?'}/${(p.max_attempts as string) || '?'})`,
          warn: true,
        })
        this.showThinking()
        break
      }
      case 'tool.prepared':
        this.hideThinking()
        // Tool-call responses may not carry response_completed.
        this.finalizeReasoning(evt.time || '')
        this.addTool(evt.payload || {})
        break
      case 'tool.started':
        // Usually already present at tool.prepared, but a reconnect can first
        // see a start (or an approval) without a prepared row in its snapshot.
        if (typeof p.call_id === 'string' && p.call_id) {
          this.addTool({
            call_id: p.call_id,
            tool_name: typeof p.tool_name === 'string' ? p.tool_name : undefined,
          })
        }
        break
      case 'tool.completed': {
        const payload = p as unknown as ToolCompletedPayload
        const id = this.findTool(payload.call_id, this.sourceContext.runId)
        const tool = id ? this.blocksNow().find((b) => b.id === id) : undefined
        if (tool?.kind === 'tool' && !tool.completion) {
          this.patchBlock(tool.id, {
            completion: payload,
            completionOrder: nextBlockId,
            completionUnverified: tool.runId !== this.sourceContext.runId,
          })
        }
        // After the tool completes the model keeps thinking about the next step.
        if (!this.hasPendingApprovals) this.showThinking()
        break
      }
      case 'approval.requested':
        this.hideThinking()
        if (evt.payload && this.addApprovalRequest(evt.payload, this.sourceContext.runId)) {
          this.syncApprovalBlocks()
          this.setFollowing(true)
          this.requestFollow(true)
        }
        break
      case 'question.asked':
        this.hideThinking()
        this.addQuestionCard(p as unknown as QuestionPayload)
        break
      case 'question.answered':
        this.collapseQuestion((p.question_id as string) || '', !!p.skipped)
        this.showThinking()
        break
      case 'steer.injected': {
        const { message_id, text } = evt.payload || {}
        // Only old servers use injection as a queue mutation. On the new
        // protocol dequeue already removed the prompt, possibly much earlier.
        if (!message_id && this.queueRevision === undefined) {
          const head = this.steers.shift()
          if (head) this.removeBlock(head.id)
        }
        if (text)
          this.append({
            kind: 'user',
            text,
            createdAt: evt.time || '',
            sourceMessageId: message_id,
            sourcePromptKind: 'steer',
          })
        this.showThinking()
        break
      }
      case 'run.cancel_requested':
        this.append({ kind: 'notice', text: 'Cancelling…' })
        break
      case 'run.cancelled':
        this.hideThinking()
        this.append({ kind: 'notice', text: 'Turn cancelled', warn: true })
        this.turnCancelled = true // the turn.finished summary marks it cancelled
        this.finalizeStream()
        this.finalizeReasoning(evt.time || '')
        this.attachTurnActions()
        break
      case 'context.compacted':
        this.append({ kind: 'compact', payload: p as unknown as ContextCompactedPayload })
        break
      case 'budget.notice':
        // The backend already produced the concrete copy (graduated reminder /
        // soft landing); display it directly
        this.append({ kind: 'notice', text: (p.text as string) || 'Budget warning', warn: true })
        break
      case 'runtime.warning':
        this.append({
          kind: 'notice',
          text: (p.message as string) || 'Run warning',
          warn: true,
        })
        break
      case 'runtime.fatal':
        this.hideThinking()
        this.append({ kind: 'fatal', text: (p.message as string) || 'Fatal error' })
        this.turnErrorShown = true
        this.finalizeReasoning(evt.time || '')
        this.attachTurnActions()
        break
      case 'subagent.started':
        this.append({
          kind: 'notice',
          text: `Subagent started: ${(p.role as string) || (p.session_id as string) || ''}`,
        })
        break
      case 'subagent.finished':
        this.append({
          kind: 'notice',
          text: `Subagent finished: ${(p.role as string) || (p.session_id as string) || ''}`,
        })
        break
      default:
        break // unknown kind: ignore (contract clause 2)
    }
  }

  // --- pending queue notices ---

  get promptQueueRevision(): number | undefined {
    return this.queueRevision
  }

  get hasQueuedPrompts(): boolean {
    return this.queuedPromptBlocks.size > 0
  }

  hasQueuedPrompt(id: string): boolean {
    return this.queuedPromptBlocks.has(id)
  }

  private addQueueNotice(text: string, followup: boolean, promptId?: string) {
    if (promptId && this.queuedPromptBlocks.has(promptId)) return
    const id = this.append({
      kind: 'notice',
      text: followup ? `Queued followup: "${text}"` : `Steer queued: "${text}"`,
      queuedPromptId: promptId,
      runId: undefined, // Pending prompts must remain visible outside folded turns.
      sourceRequestId: undefined,
    })
    if (!promptId) (followup ? this.followups : this.steers).push({ id, text })
  }

  private advanceQueueRevision(revision: number): boolean {
    const previous = this.queueRevision ?? 0
    if (!(revision > previous)) return false
    if (revision - previous !== 1) {
      this.io.onQueueGap?.(revision)
      return false
    }
    if (this.queueRevision === undefined) {
      const legacyIds = new Set([...this.steers, ...this.followups].map((notice) => notice.id))
      this.steers = []
      this.followups = []
      if (legacyIds.size) this.setBlocks(this.blocksNow().filter((b) => !legacyIds.has(b.id)))
    }
    this.queueRevision = revision
    return true
  }

  private removeQueuedPrompts(ids: string[]) {
    const blockIds = new Set<string>()
    for (const id of ids) {
      const blockId = this.queuedPromptBlocks.get(id)
      if (blockId) {
        blockIds.add(blockId)
        this.queuedPromptBlocks.delete(id)
      }
    }
    if (blockIds.size) this.setBlocks(this.blocksNow().filter((b) => !blockIds.has(b.id)))
  }

  // Followups hand off at the turn boundary: when turn.started's prompt
  // exactly equals the head notice's text, remove that notice (one handoff per
  // turn); a mismatch means this turn was triggered by another submission.
  private drainFollowupNotices(prompt: string) {
    if (this.followups.length === 0) return
    const head = this.followups[0]
    if (head.text && head.text === prompt) {
      this.removeBlock(head.id)
      this.followups.shift()
    }
  }

  // turn.started's prompt may be a steer handoff product (leftovers joined
  // with "\n\n"): remove queued notices whose text matches; unmatched ones
  // stay (steer.injected still fires within the turn).
  private drainSteerNotices(prompt: string) {
    if (this.steers.length === 0) return
    // turn.started's prompt is the remaining steering texts joined by "\n\n":
    // match whole segments so a short text can't substring-hit another notice
    // (e.g. "fix" would consume the notice for "fix the bug").
    const segments = new Set(prompt.split('\n\n').map((t) => t.trim()))
    const kept: { id: string; text: string }[] = []
    for (const s of this.steers) {
      if (s.text && segments.has(s.text.trim())) this.removeBlock(s.id)
      else kept.push(s)
    }
    this.steers = kept
  }

  // --- stream draft block (throttled rendering, curve matches legacy: 60ms
  // min interval + rAF) ---

  private ensureStream(): string {
    if (!this.streamId) {
      // A new draft is this turn's latest assistant block; the action row is
      // attached uniformly at turn end
      this.streamBuf = ''
      this.streamDestroyed = false
      this.streamLastRender = 0
      this.streamId = this.append({ kind: 'stream', text: '' })
      this.turnAssistantId = this.streamId
      this.turnAssistantTs = this.pendingStreamTs
      this.pendingStreamTs = ''
    }
    return this.streamId
  }

  private streamAppend(delta: string) {
    this.ensureStream()
    this.streamBuf += delta
    if (this.streamScheduled || this.streamDestroyed) return
    this.streamScheduled = true
    const wait = Math.max(
      0,
      STREAM_RENDER_MIN_INTERVAL_MS - (performance.now() - this.streamLastRender),
    )
    const flush = () =>
      requestAnimationFrame(() => {
        this.streamScheduled = false
        if (this.streamDestroyed || !this.streamId) return
        this.streamLastRender = performance.now()
        this.patchBlock(this.streamId, { text: this.streamBuf })
      })
    // No throttle debt (idle first token / sparse deltas): draw on the very next frame
    // instead of adding a full timer tick of latency on top.
    if (wait <= 0) flush()
    else setTimeout(flush, wait)
  }

  private finalizeStream() {
    if (!this.streamId) return
    const id = this.streamId
    this.streamId = null
    this.streamDestroyed = true
    this.pendingStreamTs = ''
    // The draft is already live-rendered markdown: just do the final render
    // at finalize; remove empty drafts
    if (this.streamBuf.trim()) {
      this.patchBlock(id, { text: this.streamBuf })
    } else {
      this.removeBlock(id)
    }
    this.streamBuf = ''
    this.requestFollow(false)
  }

  private discardStream() {
    if (!this.streamId) return
    this.streamDestroyed = true
    this.removeBlock(this.streamId)
    this.streamId = null
    this.streamBuf = ''
    this.pendingStreamTs = ''
  }

  private reasoningAppend(delta: string, ts: string) {
    // The block reasoningId points to may no longer exist (dangling reference
    // after a resync rebuild): recreate it when missing, otherwise later
    // deltas would be silently dropped.
    const alive = this.reasoningId && this.store.get().blocks.some((b) => b.id === this.reasoningId)
    if (!alive) {
      this.reasoningId = this.appendReasoningBlock()
      this.reasoningStartTs = ts
      this.reasoningBuf = ''
      this.reasoningLastRender = 0
    }
    this.reasoningBuf += delta
    // Merged-frame rendering, symmetric to streamAppend: high-frequency reasoning_delta
    // no longer triggers patchBlock per delta (previously a find+map double O(N) scan per frame).
    if (this.reasoningScheduled) return
    this.reasoningScheduled = true
    const id = this.reasoningId!
    const wait = Math.max(
      0,
      STREAM_RENDER_MIN_INTERVAL_MS - (performance.now() - this.reasoningLastRender),
    )
    const flush = () =>
      requestAnimationFrame(() => {
        this.reasoningScheduled = false
        if (this.reasoningId !== id) return // already switched away by finalize/clear
        this.reasoningLastRender = performance.now()
        this.patchBlock(id, { text: this.reasoningBuf })
      })
    // Same as streamAppend: idle first token renders on the next frame immediately.
    if (wait <= 0) flush()
    else setTimeout(flush, wait)
  }

  // Under interleaved protocols (OpenAI family: text and reasoning may mix in
  // one chunk), reasoning arriving after body text has started would pile up
  // below the streaming draft if appended at the end; inserting before the
  // draft is correct.
  private appendReasoningBlock(): string {
    const block = { kind: 'reasoning', text: '', live: true } as const
    const streamId = this.streamId
    if (!streamId) return this.append(block)
    const id = 'b' + nextBlockId++
    const nb = { ...this.sourceContext, ...block, id, v: 0 } as BlockModel
    this.responseBlocks.add(id)
    const blocks = this.blocksNow()
    const idx = blocks.findIndex((b) => b.id === streamId)
    this.setBlocks(idx < 0 ? [...blocks, nb] : [...blocks.slice(0, idx), nb, ...blocks.slice(idx)])
    if (!this.batchedBlocks && !this.pinnedReadingPosition) {
      this.setFollowing(true)
      this.requestFollow(true)
    }
    return id
  }

  // Seal the reasoning block: clear the live flag (drives the live
  // presentation — head text, tail preview, pulse) and stamp the thinking
  // span (first delta → the terminal event) so the header can show it.
  private finalizeReasoning(endTs = '') {
    const id = this.reasoningId
    this.reasoningId = null
    if (!id) {
      this.reasoningStartTs = ''
      this.reasoningBuf = ''
      return
    }
    // Fold the not-yet-rendered buffer into this final frame: no further deltas arrive after
    // sealing, and the timer's pending flush is dropped by the reasoningId !== id guard, so it must be applied here.
    const patch: { live: boolean; text?: string; durationMs?: number } = {
      live: false,
      text: this.reasoningBuf,
    }
    if (endTs && this.reasoningStartTs) {
      const ms = Date.parse(endTs) - Date.parse(this.reasoningStartTs)
      if (Number.isFinite(ms) && ms >= 0) patch.durationMs = ms
    }
    this.patchBlock(id, patch)
    this.reasoningStartTs = ''
    this.reasoningBuf = ''
  }

  // Turn-level backstop: any live reasoning block leaked by any path (lost
  // events, reconnect, unknown provider behavior) is force-sealed at the turn
  // boundary — the flicker animation must stop when thinking ends.
  private sweepLiveReasoning() {
    // blocksNow() so the sweep sees the in-batch state during applySnapshot.
    for (const b of this.blocksNow()) {
      if (b.kind === 'reasoning' && b.live) this.patchBlock(b.id, { live: false })
    }
  }

  // --- tool and approval ownership ---

  private indexTool(callId: string, runId: string | undefined, id: string) {
    const runs = this.tools.get(callId) ?? new Map<string | undefined, string[]>()
    const ids = runs.get(runId) ?? []
    ids.push(id)
    runs.set(runId, ids)
    this.tools.set(callId, runs)
  }

  private findTool(callId?: string, runId?: string): string | undefined {
    const runs = callId ? this.tools.get(callId) : undefined
    if (!runs) return undefined
    // A known run never falls back to another run's tool. Legacy events without
    // a run may match only if the call ID identifies exactly one transcript row.
    const ids = runId ? runs.get(runId) : runs.size === 1 ? runs.values().next().value : undefined
    return ids?.length === 1 ? ids[0] : undefined
  }

  private addTool(payload: ToolPreparedPayload) {
    const { call_id: callId, tool_name: toolName, target, diff, arguments: args } = payload
    const { runId } = this.sourceContext
    const existing = callId && this.tools.get(callId)?.get(runId)
    if (existing) {
      // Hydrate a row first seen via tool.started, without overwriting a
      // canonical snapshot/tool.prepared or creating a replay twin.
      if (existing.length !== 1) return
      const tool = this.blocksNow().find((b) => b.id === existing[0])
      if (tool?.kind !== 'tool') return
      const patch: Partial<typeof tool> = {}
      if (toolName && tool.toolName === 'tool') patch.toolName = toolName
      if (target && !tool.target) patch.target = target
      if (diff && !tool.diff) patch.diff = diff
      if (toolName && args && !tool.diffArgs) patch.diffArgs = { name: toolName, args }
      if (Object.keys(patch).length) this.patchBlock(tool.id, patch)
      return
    }
    const id = this.append({
      kind: 'tool',
      callId,
      toolName: toolName || 'tool',
      target,
      diff: diff || undefined,
      diffArgs: toolName && args ? { name: toolName, args } : undefined,
    })
    if (callId) {
      this.indexTool(callId, runId, id)
      for (const entry of this.approvals.values()) {
        if (entry.callId !== callId) continue
        this.syncApprovalBlocks()
        break
      }
    }
  }

  get hasPendingApprovals(): boolean {
    for (const entry of this.approvals.values()) if (entry.approval.kind === 'pending') return true
    return false
  }

  private isInactiveApprovalRun(runId?: string): boolean {
    if (!runId) return false
    const active = this.store.get().activeRunIds
    return (
      this.finishedRuns.has(runId) ||
      runId === this.previousTurnRunId ||
      (active.length > 0 && !active.includes(runId))
    )
  }

  private addApprovalRequest(
    payload: ApprovalRequestedPayload,
    runId?: string,
    previous?: ApprovalEntry,
  ) {
    const { approval_id: id, call_id: callId, args_hash: argsHash } = payload
    if (!id) return false
    const key = approvalKey(id)
    if (this.approvals.has(key)) return false
    if (
      previous &&
      (previous.optimistic ||
        (previous.approval.kind === 'pending' && previous.approval.resolving)) &&
      sameApprovalBinding(previous, callId, runId) &&
      previous.callId === callId &&
      previous.argsHash === argsHash
    ) {
      // Same-session rebuild may sample the waiter just before our POST commits.
      // Keep the in-flight identity only for the same binding; never across clear/switch.
      previous.runId = runId || previous.runId
      previous.fallbackId = undefined
      this.approvals.set(key, previous)
    } else {
      this.approvals.set(key, {
        approval: { kind: 'pending', payload: { ...payload, approval_id: id } },
        callId,
        runId,
        argsHash,
      })
    }
    return true
  }

  private recordApprovalResult(payload?: ApprovalResolvedPayload, runId?: string) {
    const { approval_id: id, call_id, decision, reviewer, actor, reason } = payload || {}
    if (!id || (decision !== 'allow' && decision !== 'deny')) return
    const key = approvalKey(id, reviewer)
    const previous = this.approvals.get(key)
    if (previous && !sameApprovalBinding(previous, call_id, runId)) return
    const oldReceipt = previous?.approval.kind === 'resolved' ? previous.approval : undefined
    const canonical = previous?.optimistic ? undefined : oldReceipt
    if (canonical && canonical.decision !== decision) return
    const approval: ResolvedApproval = {
      kind: 'resolved',
      approvalId: id,
      decision,
      actor:
        canonical?.actor ||
        (typeof actor === 'string' ? actor.trim() : '') ||
        (oldReceipt?.decision === decision ? oldReceipt.actor : undefined),
      reviewer:
        canonical?.reviewer ||
        reviewer ||
        oldReceipt?.reviewer ||
        (previous?.approval.kind === 'pending' ? 'human' : undefined),
      reason: canonical?.reason || (typeof reason === 'string' ? reason.trim() : '') || undefined,
    }
    const entry: ApprovalEntry = {
      approval,
      callId: call_id || previous?.callId,
      runId: runId || previous?.runId,
    }
    if (
      canonical &&
      entry.runId === previous?.runId &&
      entry.callId === previous?.callId &&
      approval.actor === canonical.actor &&
      approval.reviewer === canonical.reviewer &&
      approval.reason === canonical.reason
    )
      return
    this.approvals.set(key, entry)
    const settledWaiter =
      previous?.approval.kind === 'pending' || previous?.optimistic ? previous : undefined
    return { settledWaiter, runId: entry.runId }
  }

  private syncApprovalBlocks() {
    const byTool = new Map<string, ToolApproval[]>()
    const fallbacks = new Map<string, { approval: PendingApproval; runId?: string }>()
    for (const entry of this.approvals.values()) {
      const toolId = this.findTool(entry.callId, entry.runId)
      if (toolId) {
        const list = byTool.get(toolId) ?? []
        list.push(entry.approval)
        byTool.set(toolId, list)
        entry.fallbackId = undefined
      } else if (entry.approval.kind === 'pending') {
        entry.fallbackId ??= 'b' + nextBlockId++
        fallbacks.set(entry.fallbackId, { approval: entry.approval, runId: entry.runId })
      }
    }
    // Move waiters from fallback to their tool in one block update. Orphaned
    // results are held for a later tool event, not appended as chat receipts.
    let changed = false
    const next: BlockModel[] = []
    for (const b of this.blocksNow()) {
      if (b.kind === 'tool') {
        const approvals = byTool.get(b.id)
        if (
          approvals?.length !== b.approvals?.length ||
          approvals?.some((approval, i) => approval !== b.approvals?.[i])
        ) {
          next.push({ ...b, approvals, v: b.v + 1 })
          changed = true
          continue
        }
      } else if (b.kind === 'approval') {
        const fallback = fallbacks.get(b.id)
        if (!fallback) {
          changed = true
          continue
        }
        fallbacks.delete(b.id)
        if (b.approval !== fallback.approval || b.runId !== fallback.runId) {
          next.push({ ...b, ...fallback, v: b.v + 1 })
          changed = true
          continue
        }
      }
      next.push(b)
    }
    for (const [id, fallback] of fallbacks) next.push({ id, v: 0, kind: 'approval', ...fallback })
    if (changed || fallbacks.size) this.setBlocks(next)
  }

  private resumeAfterApproval(runId?: string) {
    if (!this.hasPendingApprovals && this.questions.size === 0)
      this.showThinking({ runId, sourceRequestId: undefined }, false)
  }

  private dropPendingApprovals(runId?: string) {
    let changed = false
    for (const [key, entry] of this.approvals) {
      if (entry.approval.kind === 'pending' && (!entry.runId || entry.runId === runId)) {
        this.approvals.delete(key)
        changed = true
      }
    }
    if (changed) this.syncApprovalBlocks()
  }

  // Approval button callback (invoked by the view layer)
  async resolveApproval(approvalId: string, decision: ApprovalDecision) {
    const key = approvalKey(approvalId)
    const entry = this.approvals.get(key)
    if (!entry || entry.approval.kind !== 'pending' || entry.approval.resolving) return
    const approval = entry.approval
    entry.approval = { ...approval, resolving: true }
    this.syncApprovalBlocks()
    try {
      const result = await this.io.resolveApproval(approval.payload, decision)
      if (this.approvals.get(key) !== entry) return // SSE, a newer waiter, or a session change won
      if (result?.resolved !== true) throw new Error('The server did not resolve this approval')
      entry.approval = { kind: 'resolved', approvalId, decision, actor: 'you', reviewer: 'human' }
      entry.optimistic = true
      this.syncApprovalBlocks()
      if (!this.isInactiveApprovalRun(entry.runId)) this.resumeAfterApproval(entry.runId)
    } catch (e) {
      if (this.approvals.get(key) !== entry) return
      entry.approval = approval
      this.syncApprovalBlocks()
      this.io.onError(e as Error)
    }
  }

  // --- question card lifecycle ---

  private addQuestionCard(payload: QuestionPayload) {
    const id = payload.question_id || payload.id
    if (!id || this.questions.has(id)) return
    const blockId = this.append({ kind: 'question', payload })
    this.questions.set(id, blockId)
  }

  // Question submit callback (invoked by the view layer)
  async answerQuestion(questionId: string, answer: unknown, skipped: boolean) {
    const id = this.questions.get(questionId)
    if (!id) return
    this.patchBlock(id, { resolving: true })
    try {
      await this.io.answerQuestion(questionId, answer)
      this.collapseQuestion(questionId, skipped)
    } catch (e) {
      const err = e as Error & { code?: string }
      if (err.code === 'binding_mismatch') {
        this.collapseQuestion(questionId, false)
      } else {
        this.patchBlock(id, { resolving: false })
        this.io.onError(err)
      }
    }
  }

  private collapseQuestion(questionId: string, skipped: boolean) {
    const id = this.questions.get(questionId)
    if (!id) return
    this.questions.delete(questionId)
    // findIndex+slice (same as patchBlock): no full-array
    // allocation and goes through setBlocks so applySnapshot batching sees it.
    const blocks = this.blocksNow()
    const i = blocks.findIndex((b) => b.id === id)
    if (i < 0) return
    const next = blocks.slice()
    next[i] = {
      id: next[i].id,
      v: next[i].v + 1,
      kind: 'notice',
      text: skipped ? 'Question skipped' : 'Question answered',
    } as BlockModel
    this.setBlocks(next)
    this.requestFollow(false)
  }

  // --- in-session full-text search ---
  //
  // Under virtual scrolling the browser's Cmd+F can't reach blocks outside the render
  // window — a built-in search must compensate (search BlockModel text and scroll to
  // position). Scope: message text / reasoning / notices / tool name+target+output preview / approval & question card descriptions.

  openSearch() {
    if (this.store.get().search) return
    this.store.update((s) => {
      s.search = { query: '', matches: [], index: 0, navSeq: 0 }
    })
  }

  closeSearch() {
    if (!this.store.get().search) return
    this.store.update((s) => {
      s.search = null
    })
  }

  private computeMatches(query: string): string[] {
    const q = query.trim().toLowerCase()
    if (!q) return []
    return this.store
      .get()
      .blocks.filter((b) => blockSearchText(b).toLowerCase().includes(q))
      .map((b) => b.id)
  }

  // Query change: recompute matches and jump to the first (navSeq bump triggers view-layer scrolling).
  setSearchQuery(query: string) {
    this.store.update((s) => {
      if (!s.search) return
      s.search = {
        query,
        matches: this.computeMatches(query),
        index: 0,
        navSeq: s.search.navSeq + 1,
      }
    })
  }

  // Page through (wraps). Jumping to a match far from the bottom detaches scroll-follow.
  searchNav(delta: 1 | -1) {
    this.store.update((s) => {
      const sh = s.search
      if (!sh || sh.matches.length === 0) return
      const index = (sh.index + delta + sh.matches.length) % sh.matches.length
      s.search = { ...sh, index, navSeq: sh.navSeq + 1 }
    })
  }

  // During streaming new blocks may match the current query: quietly refresh the hit
  // count (no scrolling, don't interrupt the match being viewed — index is kept by id).
  refreshSearch() {
    const sh = this.store.get().search
    if (!sh || !sh.query.trim()) return
    const matches = this.computeMatches(sh.query)
    if (matches.length === sh.matches.length && matches.every((id, i) => id === sh.matches[i]))
      return
    const current = sh.matches[sh.index]
    const index = Math.max(0, matches.indexOf(current))
    this.store.update((s) => {
      if (!s.search) return
      s.search = { ...s.search, matches, index }
    })
  }

  // Per-turn file revert (invoked by the turn_summary block): restores the
  // run's recorded before-content. Conflicts (external edits since the turn)
  // are overwritten and reported in the note; overall one-click actions stay
  // single-request with no confirm spam, matching the conflict-warn copy.
  async revertRun(blockId: string, runId: string) {
    if (!this.io.revertRun) return
    const block = this.blocksNow().find((b) => b.id === blockId)
    if (!block || block.kind !== 'turn_summary' || block.reverting || block.revertNote) return
    this.patchBlock(blockId, { reverting: true })
    try {
      const outcome = await this.io.revertRun(runId)
      const restored = outcome.restored?.length || 0
      const deleted = outcome.deleted?.length || 0
      const conflicts = outcome.conflicts || []
      const skipped = outcome.skipped || []
      const parts: string[] = []
      if (restored) parts.push(`restored ${restored} ${restored === 1 ? 'file' : 'files'}`)
      if (deleted) parts.push(`removed ${deleted} new ${deleted === 1 ? 'file' : 'files'}`)
      if (conflicts.length)
        parts.push(
          `${conflicts.length} ${conflicts.length === 1 ? 'file' : 'files'} had external edits after the turn (overwritten): ${conflicts.slice(0, 3).join(', ')}${conflicts.length > 3 ? ', …' : ''}`,
        )
      if (skipped.length)
        parts.push(
          `${skipped.length} ${skipped.length === 1 ? 'file' : 'files'} could not be reverted (original content not recorded): ${skipped.slice(0, 3).join(', ')}${skipped.length > 3 ? ', …' : ''}`,
        )
      this.patchBlock(blockId, {
        reverting: false,
        revertNote: parts.length ? parts.join('; ') : 'Nothing to revert',
        revertWarn: conflicts.length > 0 || skipped.length > 0,
      })
      // The review projection compares against the CURRENT workspace
      // content, which the revert just changed: drop the cached stats for
      // this run so an expanded diff refetches.
      this.runChangesCache.delete(runId)
    } catch (e) {
      this.patchBlock(blockId, { reverting: false })
      this.io.onError(e as Error & { code?: string })
    }
  }

  // Per-turn review projection for the turn_summary block's diff
  // affordances: promise-cached per run so re-mounts of a virtualized block
  // (and header/row consumers) share one request. Revert invalidates the
  // entry (see revertRun). Failures surface silently to the block — it
  // keeps its static rows; the caller clears the cache so a later expand
  // retries.
  fetchRunChanges(runId: string): Promise<RunChangeStat[]> {
    let cached = this.runChangesCache.get(runId)
    if (cached) return cached
    cached = this.io.runChanges ? this.io.runChanges(runId) : Promise.resolve([])
    this.runChangesCache.set(runId, cached)
    cached.catch(() => this.runChangesCache.delete(runId))
    return cached
  }

  // Feedback vote (invoked by the view layer): failures are rethrown so the
  // view layer rolls back the selection state.
  async sendFeedback(runId: string, value: 0 | 1) {
    if (!this.io.sendFeedback) return
    try {
      await this.io.sendFeedback(runId, value)
    } catch (e) {
      this.io.onError(e as Error & { code?: string })
      throw e
    }
  }
}

export function approvalSearchText(approval: ToolApproval): string {
  if (approval.kind === 'resolved') {
    const { actor, decision, reason, reviewer } = approval
    const reviewerLabel =
      reviewer === 'auto_review' ? 'auto review' : reviewer === 'human' ? 'human review' : undefined
    return [decision === 'allow' ? 'Allowed' : 'Denied', actor, reviewerLabel, reason].join('\n')
  }
  const { tool_name, target, description, consequence, ask_reason } = approval.payload
  return [tool_name, target, description, consequence, ask_reason].join('\n')
}

// blockSearchText extracts searchable text, including approvals within their tool.
export function blockSearchText(b: BlockModel): string {
  switch (b.kind) {
    case 'user':
    case 'assistant':
    case 'stream':
    case 'reasoning':
    case 'notice':
    case 'fatal':
    case 'interrupted':
      return b.text
    case 'tool': {
      // Search is an explicit user action: compute the lazy diff once here (edit content is important corpus)
      const d = b.diff ?? (b.diffArgs ? diffForToolCall(b.diffArgs.name, b.diffArgs.args) : '')
      return [
        b.toolName,
        b.target,
        d,
        b.completion?.preview,
        ...(b.approvals || []).map(approvalSearchText),
      ].join('\n')
    }
    case 'approval':
      return approvalSearchText(b.approval)
    case 'question':
      return b.payload.text || ''
    case 'turn_summary':
      return (b.changes || []).map((c) => c.path).join('\n')
    default:
      return ''
  }
}

// --- history (snapshot rebuild) tool block helpers (same logic as legacy
// blocks.js) ---

// histTarget extracts the display target from tool_call.arguments (already an
// object on the wire): run_cmd's command line lives in `command`; other
// tools are extracted by known keys like path/pattern/query.
export function histTarget(call: { arguments?: Record<string, unknown> }): string {
  const a = call?.arguments
  if (!a || typeof a !== 'object') return ''
  const v = a.path || a.file_path || a.command || a.cmd || a.query || a.pattern || a.url || ''
  return String(v)
}

// histCompletion maps a ToolResult to a tool completion payload.
// preview is bounded (600 chars) for display; full_text is kept whole for copying.
export function histCompletion(r: ToolResult): ToolCompletion {
  const content = r.content || []
  const texts = content.filter((c) => c.kind === 'text' && c.text).map((c) => c.text as string)
  const fullText = texts.join('\n')
  let preview = fullText
  if (preview.length > 600) preview = preview.slice(0, 600) + '\n…'
  let durationMs: number | undefined
  if (r.started_at && r.finished_at) {
    const ms = new Date(r.finished_at).getTime() - new Date(r.started_at).getTime()
    if (Number.isFinite(ms) && ms >= 0) durationMs = ms
  }
  // model_only media (view_image) skips the display channel; its text
  // header already carries the audit information.
  const visible = content.filter((part) => !part.model_only)
  const images = visible.flatMap((part) =>
    part.kind === 'image' && part.image ? [part.image] : [],
  )
  const artifactParts = visible.filter((part) => part.kind === 'artifact_ref')
  const artifacts = artifactParts.flatMap((part) => (part.artifact ? [part.artifact] : []))
  const imageReference = r.metadata?.image_reference
  return {
    // Preserve unknown statuses: historical rows must not imply a terminal result.
    status: r.status,
    duration_ms: durationMs,
    preview,
    full_text: fullText,
    error_message: r.error ? r.error.message || 'Tool returned an error' : '',
    images,
    artifacts,
    image_reference: imageReference,
    snapshotPresentOnlyIds:
      imageReference === undefined
        ? undefined
        : artifactParts.flatMap((part) =>
            part.present_only && part.artifact ? [part.artifact.id] : [],
          ),
  }
}

// Failure text formatting: the live model.request_failed event and
// snapshot.last_error share the same copy, so the error block looks identical
// before and after switching sessions.
export function failureText(err: FailurePayload): string {
  const detail = (err.message || '').slice(0, 300)
  if (!err.code && !err.stage) return `Turn failed — ${detail}`
  const head = `Model request failed (${err.stage || 'unknown'}): ${err.code || ''}`
  return detail ? `${head} — ${detail}` : head
}

// Message type-guard helper (for snapshot traversal)
export type { Message }
