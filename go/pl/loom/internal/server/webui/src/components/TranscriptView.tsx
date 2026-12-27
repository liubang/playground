// TranscriptView.tsx — message stream view: renders the block model it subscribes to from the TranscriptController.
// Scroll following: streaming deltas respect `following` (never disturb a user reading up-scroll); new blocks/cards
// force a snap to bottom (controller-side forceFollow semantics). Block components are memoized by reference — the
// controller keeps object identity for unchanged blocks, so re-renders only happen on blocks whose version changed.
//
// Virtual scrolling: for long sessions only blocks inside the viewport (+ overscan) are rendered, reducing DOM nodes from O(N) to
// O(viewport). Block heights are measured with ResizeObserver (unmeasured ones use estimates); top/bottom
// padding placeholders keep the scroll height intact; scroll-following and preserveScroll semantics are unchanged.

import {
  memo,
  useCallback,
  useEffect,
  useLayoutEffect,
  useId,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from 'react'
import type { BlockModel, TranscriptController } from '../app/transcript'
import type { ApprovalDecision } from '../protocol/events'
import type { RunChangeStat } from '../protocol/types'
import { useStore } from '../store/store'
import { Icon } from '../lib/icons'
import {
  AssistantBlock,
  CompactBlock,
  FatalBlock,
  InterruptedBlock,
  NoticeBlock,
  ReasoningBlock,
  StreamBlock,
  ThinkingBlock,
  TurnSummaryBlock,
  UserBlock,
} from './blocks/blocks'
import {
  COMMAND_TOOLS,
  EDIT_TOOLS,
  READ_ONLY_TOOLS,
  ToolBlock,
  riskLevel,
  toolGroupSummary,
} from './blocks/ToolBlock'
import { LoomBrand } from './ui/LoomMark'
import {
  lowerBound,
  projectRenderItems,
  projectTurnIndex,
  readingAnchorTop,
  readProcessPreferences,
  writeProcessPreference,
  shouldHoldProcessOpen,
  revealedProcessRuns,
  type RenderItem,
  type TurnIndexEntry,
} from '../lib/toolGroups'
import { fmtDuration } from '../lib/format'
import { QuestionCard } from './blocks/cards'
import { ArtifactBlock, InlineImage } from './blocks/images'
import { useRafScroll } from '../lib/rafScroll'
import type { AnswerMarkdownPart } from '../lib/markdown'

const FOLLOW_THRESHOLD_PX = 80
const TURN_JUMP_INSET = 28 // Clear the transcript's top scroll fade.
const TURN_READING_EDGE = TURN_JUMP_INSET + 20

type ScrollAnchor = { id: string; kind: 'detail' | 'turn' }

// Inter-block spacing (kept in sync with .block-wrap { margin-bottom }).
const BLOCK_GAP_PX = 20
// Extra blocks rendered above/below the viewport to avoid blank flashes while
// scrolling fast.
const OVERSCAN = 6

// Estimated height for unmeasured blocks: tiered by block type + text volume (previously a flat ESTIMATED_H=140,
// underestimating large blocks / overestimating small ones, so the scrollbar jumped noticeably when flipping up fast
// through history). Estimates should err conservative: offsets converge on the next frame once ResizeObserver measures.
function estimateHeight(b: BlockModel): number {
  const wrapLines = (text: string, cols: number) =>
    text.split('\n').reduce((n, l) => n + Math.max(1, Math.ceil(Math.max(l.length, 1) / cols)), 0)
  switch (b.kind) {
    case 'user':
      return 40 + wrapLines(b.text, 60) * 23 + (b.images?.length ?? 0) * 200
    case 'assistant':
    case 'stream': {
      const lines = wrapLines(b.text, 90)
      const fences = (b.text.match(/```/g) || []).length
      return 16 + lines * 26 + Math.ceil(fences / 2) * 20
    }
    case 'reasoning':
      return 46
    case 'thinking':
      return 32
    case 'tool': {
      // The diff may be lazy (snapshot rebuild): estimate roughly from the new_string/content volume
      let diffLines = b.diff ? Math.min(b.diff.split('\n').length, 30) : 0
      if (!b.diff && b.diffArgs) {
        const a = b.diffArgs.args as { new_string?: unknown; content?: unknown }
        const body = typeof a?.new_string === 'string' ? a.new_string : a?.content
        if (typeof body === 'string') diffLines = Math.min(Math.ceil(body.length / 60), 30)
      }
      const prevLines = b.completion?.preview
        ? Math.min(b.completion.preview.split('\n').length, 12)
        : 0
      const pendingCount =
        b.approvals?.filter((approval) => approval.kind === 'pending').length ?? 0
      return 60 + pendingCount * 220 + (diffLines + (diffLines ? 8 : 0) + prevLines) * 19
    }
    case 'approval':
      return 300
    case 'question':
      return 220
    case 'image':
    case 'artifact':
      return 340
    case 'turn_summary':
      return 64 // collapsed head + action row; expansion is measured once rendered
    default:
      return 48 // notice / compact / fatal / interrupted
  }
}

// View-layer callbacks injected by App. The share page has historical receipts
// but supplies no approval/question/feedback actions.
export interface TranscriptViewIO {
  onResolveApproval?: (approvalId: string, decision: ApprovalDecision) => void
  onAnswerQuestion?: (
    questionId: string,
    answer: { selected: string[]; custom_text: string; skipped: boolean },
  ) => void
  onFeedback?: (runId: string, value: 0 | 1) => Promise<unknown>
  onWithdrawPrompt?: (promptId: string) => Promise<void>
  fetchToolOutput?: (callId: string) => Promise<string>
  // Per-turn revert (turn-summary block): resolves through the transcript
  // controller so the block's own note state updates in place
  onRevertRun?: (blockId: string, runId: string) => void
  // Jump the right workspace panel to its changes tab (turn-summary block)
  onShowChanges?: () => void
  // Per-turn review projection (per-path +/− stats and inline diffs,
  // git-free). Absent on the share page, where the block shows static rows.
  fetchRunChanges?: (runId: string) => Promise<RunChangeStat[]>
}

const BlockView = memo(
  function BlockView({
    block,
    io,
    searchHit,
    answerMarkdown,
    grouped = false,
  }: {
    block: BlockModel
    io: TranscriptViewIO
    searchHit?: boolean
    answerMarkdown?: readonly AnswerMarkdownPart[]
    grouped?: boolean
  }) {
    switch (block.kind) {
      case 'user':
        return <UserBlock text={block.text} createdAt={block.createdAt} images={block.images} />
      case 'assistant':
        return (
          <AssistantBlock
            text={block.text}
            actions={block.actions}
            onFeedback={io.onFeedback}
            answerMarkdown={answerMarkdown}
          />
        )
      case 'stream':
        return <StreamBlock text={block.text} />
      case 'reasoning':
        return <ReasoningBlock text={block.text} durationMs={block.durationMs} live={block.live} />
      case 'thinking':
        return <ThinkingBlock />
      case 'tool':
        return (
          <ToolBlock
            callId={block.callId}
            toolName={block.toolName}
            target={block.target}
            diff={block.diff}
            diffArgs={block.diffArgs}
            approvals={block.approvals}
            onResolveApproval={io.onResolveApproval}
            revealApproval={searchHit}
            completion={block.completion}
            grouped={grouped}
            fetchToolOutput={
              io.fetchToolOutput && block.callId
                ? () => io.fetchToolOutput!(block.callId!)
                : undefined
            }
          />
        )
      case 'approval':
        // The tool may not have arrived yet. Keep a tool shell instead of a
        // standalone card, then replace it when the call can be matched.
        return (
          <ToolBlock
            toolName={block.approval.payload.tool_name || 'tool'}
            target={block.approval.payload.target}
            approvals={[block.approval]}
            onResolveApproval={io.onResolveApproval}
          />
        )
      case 'question': {
        const qid = block.payload.question_id || block.payload.id || ''
        return (
          // key on question_id: force unmount+remount if the payload identity
          // ever changes, so the controlled selected/custom state can't leak
          // across distinct questions.
          <QuestionCard
            key={qid}
            payload={block.payload}
            resolving={block.resolving}
            onAnswer={(answer) => io.onAnswerQuestion?.(qid, answer)}
          />
        )
      }
      case 'notice': {
        const { queuedPromptId } = block
        const withdraw = io.onWithdrawPrompt
        return (
          <NoticeBlock
            text={block.text}
            warn={block.warn}
            onWithdraw={queuedPromptId && withdraw ? () => withdraw(queuedPromptId) : undefined}
          />
        )
      }
      case 'fatal':
        return <FatalBlock text={block.text} />
      case 'interrupted':
        return <InterruptedBlock text={block.text} />
      case 'compact':
        return <CompactBlock payload={block.payload} />
      case 'image':
        return (
          <div className="block block-image">
            <InlineImage mediaType={block.mediaType} data={block.data} />
          </div>
        )
      case 'turn_summary':
        return (
          <TurnSummaryBlock
            changes={block.changes}
            cancelled={block.cancelled}
            failed={block.failed}
            reverting={block.reverting}
            revertNote={block.revertNote}
            revertWarn={block.revertWarn}
            onRevert={io.onRevertRun ? () => io.onRevertRun!(block.id, block.runId) : undefined}
            onShowChanges={io.onShowChanges}
            fetchRunChanges={
              io.fetchRunChanges && block.runId ? () => io.fetchRunChanges!(block.runId) : undefined
            }
          />
        )
      case 'artifact':
        return <ArtifactBlock artifact={block.artifact} />
      default:
        return null
    }
  },
  (prev, next) =>
    prev.block === next.block &&
    prev.io === next.io &&
    prev.searchHit === next.searchHit &&
    prev.answerMarkdown === next.answerMarkdown &&
    prev.grouped === next.grouped,
)

function timelineNodeInfo(
  item: RenderItem,
): { tone: string; pulsing: boolean; compact: boolean } | null {
  if (item.kind === 'tool-group') {
    return { tone: 'is-info', pulsing: false, compact: true }
  }
  if (item.kind !== 'block') return null
  const b = item.block
  if (b.kind === 'reasoning') {
    const active = !!b.live && b.durationMs == null
    return { tone: active ? 'is-primary' : 'is-muted', pulsing: active, compact: true }
  }
  if (b.kind === 'tool') {
    const pendingRisk = b.approvals?.reduce(
      (max, a) => (a.kind === 'pending' ? Math.max(max, riskLevel(a.payload.risk)) : max),
      0,
    )
    if (b.approvals?.some((a) => a.kind === 'pending')) {
      return {
        tone: (pendingRisk ?? 0) >= 3 ? 'is-error' : 'is-warn',
        pulsing: false,
        compact: false,
      }
    }
    const status = b.completion?.status
    if (status === 'failed' || status === 'error') {
      return { tone: 'is-error', pulsing: false, compact: false }
    }
    if (status === 'cancelled') {
      return { tone: 'is-warn', pulsing: false, compact: false }
    }
    const running = !b.completion
    if (running || COMMAND_TOOLS.has(b.toolName)) {
      return {
        tone: 'is-primary',
        pulsing: running,
        compact: READ_ONLY_TOOLS.has(b.toolName) && !running,
      }
    }
    if (EDIT_TOOLS.has(b.toolName)) {
      return { tone: 'is-warn', pulsing: false, compact: false }
    }
    if (READ_ONLY_TOOLS.has(b.toolName)) {
      return { tone: 'is-info', pulsing: false, compact: true }
    }
    return { tone: 'is-muted', pulsing: false, compact: false }
  }
  return null
}

function ToolGroupView({
  item,
  io,
  open,
  onToggle,
}: {
  item: Extract<RenderItem, { kind: 'tool-group' }>
  io: TranscriptViewIO
  open: boolean
  onToggle: () => void
}) {
  const contentId = useId()
  const { verbs, duration } = toolGroupSummary(item.tools)
  return (
    <div className="tool-group">
      <button
        type="button"
        className="tool-group-toggle"
        aria-expanded={open}
        aria-controls={contentId}
        onClick={onToggle}
      >
        <span className="tool-group-caret" aria-hidden="true">
          {open ? '▾' : '▸'}
        </span>
        <span className="tool-group-title">{item.tools.length} successful tools</span>
        <span className="tool-group-verbs">{verbs}</span>
        {duration != null && (
          <span className="tool-group-duration mono">{fmtDuration(duration)}</span>
        )}
      </button>
      <div id={contentId} className="tool-group-body" hidden={!open}>
        {open &&
          item.tools.map((tool) => (
            <div key={tool.callId} data-block-id={tool.id}>
              <BlockView block={tool} io={io} grouped />
            </div>
          ))}
      </div>
    </div>
  )
}

function ProcessDisclosure({
  item,
  onToggle,
  onLocate,
}: {
  item: Extract<RenderItem, { kind: 'process-head' }>
  onToggle: () => void
  onLocate: (id: string) => void
}) {
  const { total, failed, cancelled, firstIssueId } = item.toolSummary
  const issues = [failed ? `${failed} failed` : '', cancelled ? `${cancelled} cancelled` : '']
    .filter(Boolean)
    .join(' · ')
  return (
    <div className="process-disclosure">
      <button
        type="button"
        className="process-toggle"
        aria-expanded={!item.hidden}
        disabled={item.awaitingApproval}
        onClick={onToggle}
      >
        <span aria-hidden="true">{item.hidden ? '▸' : '▾'}</span>
        {item.awaitingApproval
          ? 'Processing details · awaiting approval'
          : item.hidden
            ? 'View processing details'
            : 'Hide processing details'}
        {total > 0 && (
          <span>
            · {total} tool {total === 1 ? 'call' : 'calls'}
          </span>
        )}
      </button>
      {firstIssueId && (
        <button
          type="button"
          className="process-toggle process-issues"
          aria-label={`${issues}. Jump to the first unsuccessful tool call`}
          title="Jump to the first unsuccessful tool call"
          onClick={() => onLocate(firstIssueId)}
        >
          <Icon name="triangle-exclamation" /> {issues}
        </button>
      )}
    </div>
  )
}

// MeasuredBlock wraps a rendered block and reports its height via ResizeObserver
// so the virtualizer can maintain per-block offsets. The wrapper carries the
// flex-column context (so .block-user's align-self:flex-end still works) and the
// inter-block margin.
//
// seenIds tracks ids that have already been mounted once: the .block fadein
// entrance animation is meant for genuinely new blocks, but virtualization
// remounts blocks every time they re-enter the render window — without this
// gate the animation replays on every scroll, visible as flickering.
function MeasuredBlock({
  id,
  measure,
  seenIds,
  children,
}: {
  id: string
  measure: (id: string, h: number) => void
  seenIds: Set<string>
  children: ReactNode
}) {
  const ref = useRef<HTMLDivElement>(null)
  const seen = seenIds.has(id)
  useLayoutEffect(() => {
    seenIds.add(id)
    const el = ref.current
    if (!el) return
    const ro = new ResizeObserver(() => {
      measure(id, el.getBoundingClientRect().height)
    })
    ro.observe(el)
    return () => ro.disconnect()
  }, [id, measure, seenIds])
  return (
    <div
      ref={ref}
      className={seen ? 'block-wrap seen' : 'block-wrap'}
      data-block-id={id}
      tabIndex={-1}
    >
      {children}
    </div>
  )
}

const TranscriptTurnRail = memo(function TranscriptTurnRail({
  turns,
  activeId,
  onSelect,
}: {
  turns: readonly TurnIndexEntry[]
  activeId?: string
  onSelect: (id: string) => void
}) {
  const railRef = useRef<HTMLElement>(null)
  const previewRef = useRef<HTMLDivElement>(null)
  const [hoveredId, setHoveredId] = useState<string | null>(null)
  const [focusedId, setFocusedId] = useState<string | null>(null)
  const entryIndex = turns.findIndex(({ id }) => id === (hoveredId ?? focusedId))
  const entry = turns[entryIndex]
  const previewId = entry?.id

  const positionPreview = useCallback(() => {
    const rail = railRef.current
    const preview = previewRef.current
    const viewport = rail?.parentElement
    if (!rail || !preview || !viewport || !previewId) return
    const mark = rail.querySelector(`[data-turn-id="${CSS.escape(previewId)}"]`)
    if (!mark) return
    const button = mark.getBoundingClientRect()
    const railBounds = rail.getBoundingClientRect()
    const bounds = viewport.getBoundingClientRect()
    const center = (button.top + button.bottom) / 2
    preview.style.visibility =
      center >= railBounds.top && center <= railBounds.bottom ? 'visible' : 'hidden'
    const height = preview.offsetHeight
    const maxTop = bounds.height - height - 6
    preview.style.top = `${Math.max(6, Math.min(center - bounds.top - height / 2, maxTop))}px`
  }, [previewId])

  useLayoutEffect(() => {
    const rail = railRef.current
    const viewport = rail?.parentElement
    const preview = previewRef.current
    if (!rail || !viewport || !preview) return
    positionPreview()
    const observer = new ResizeObserver(positionPreview)
    observer.observe(rail)
    observer.observe(viewport)
    observer.observe(preview)
    return () => observer.disconnect()
  }, [positionPreview])

  useLayoutEffect(() => {
    const rail = railRef.current
    if (!rail || previewId || !activeId) return
    const mark = rail.querySelector<HTMLElement>(`[data-turn-id="${CSS.escape(activeId)}"]`)
    if (!mark) return
    // Scroll only the rail. Bringing a marker into view must not move the chat.
    const top = mark.offsetTop
    const bottom = top + mark.offsetHeight
    if (top < rail.scrollTop) rail.scrollTop = top
    else if (bottom > rail.scrollTop + rail.clientHeight)
      rail.scrollTop = bottom - rail.clientHeight
  }, [activeId, previewId, turns.length])

  return (
    <>
      <nav
        ref={railRef}
        className="transcript-turn-rail"
        aria-label="Conversation turns"
        onPointerLeave={() => setHoveredId(null)}
        onScroll={positionPreview}
      >
        {turns.map(({ id, prompt, reply }, index) => (
          <button
            key={id}
            type="button"
            className="transcript-turn-mark"
            data-turn-id={id}
            data-hovered={id === hoveredId ? '' : undefined}
            aria-label={`Turn ${index + 1}: ${prompt}`}
            aria-description={reply}
            aria-current={id === activeId ? 'step' : undefined}
            onPointerEnter={(event) => {
              if (event.pointerType !== 'touch') setHoveredId(id)
            }}
            onFocus={(event) => {
              if (event.currentTarget.matches(':focus-visible')) setFocusedId(id)
            }}
            onBlur={() => setFocusedId(null)}
            onClick={() => onSelect(id)}
          />
        ))}
      </nav>
      {entry && (
        <div ref={previewRef} className="transcript-turn-preview" aria-hidden="true">
          <div className="turn-preview-number">Turn {entryIndex + 1}</div>
          <div className="turn-preview-prompt">{entry.prompt}</div>
          {entry.reply && <div className="turn-preview-reply">{entry.reply}</div>}
        </div>
      )}
    </>
  )
})

export interface EmptyState {
  hidden: boolean
  hint: string
  showAddWs: boolean
  onAddWs: () => void
}

export function TranscriptView({
  controller,
  io,
  empty,
  className,
  scrollerOut,
  loading,
  active = true,
  sessionId = '',
  children,
}: {
  controller: TranscriptController
  io: TranscriptViewIO
  empty?: EmptyState
  className?: string
  // scrollerOut: lets the caller hold the scroll container reference (used to preserve scroll position on resync)
  scrollerOut?: { el: HTMLDivElement | null }
  // sessionLoading (snapshot fetch in flight): when old content exists, overlay it semi-transparently; when there are
  // no blocks, show a skeleton screen — avoids a "click did nothing" blank wait while a large snapshot loads
  loading?: boolean
  // Unknown activity (e.g. share snapshots) is conservative: keep the last turn visible.
  active?: boolean
  sessionId?: string
  children?: ReactNode
}) {
  const blocks = useStore(controller.store, (s) => s.blocks)
  const search = useStore(controller.store, (s) => s.search)
  const [expandedGroups, setExpandedGroups] = useState<ReadonlyMap<string, boolean>>(new Map())
  const [revealedIds, setRevealedIds] = useState<ReadonlySet<string>>(new Set())
  const [anchorTarget, setAnchorTarget] = useState<ScrollAnchor | null>(null)
  const [clampedTurnId, setClampedTurnId] = useState<string | null>(null)
  const pendingAnchor = useRef<ScrollAnchor | null>(null)
  const anchorScrollTop = useRef<number | null>(null)
  const requestAnchor = useCallback((id: string, kind: ScrollAnchor['kind'] = 'detail') => {
    if (pendingAnchor.current?.id === id && pendingAnchor.current.kind === kind) return
    const target = { id, kind }
    pendingAnchor.current = target
    anchorScrollTop.current = null
    setClampedTurnId(null)
    setAnchorTarget(target)
  }, [])
  const cancelAnchor = () => {
    if (!pendingAnchor.current) return
    pendingAnchor.current = null
    anchorScrollTop.current = null
    setAnchorTarget(null)
  }
  useLayoutEffect(() => {
    cancelAnchor()
    setClampedTurnId(null)
  }, [controller, sessionId])
  const closures = useStore(controller.store, (s) => s.closures)
  const activeRunIds = useStore(controller.store, (s) => s.activeRunIds)
  const unknownActivity = useStore(controller.store, (s) => s.unknownActivity)
  const deferredClosureRunIds = useStore(controller.store, (s) => s.deferredClosureRunIds)
  const readingClosureRunIds = useStore(controller.store, (s) => s.readingClosureRunIds)
  const following = useStore(controller.store, (s) => s.following)
  const turnInFlight = active || unknownActivity || activeRunIds.length > 0
  const processActivity = useMemo(
    () => ({
      activeRunIds: new Set([...activeRunIds, ...deferredClosureRunIds]),
      unknownActivity,
    }),
    [activeRunIds, deferredClosureRunIds, unknownActivity],
  )
  const turns = useMemo(
    () => projectTurnIndex(blocks, closures, turnInFlight, processActivity),
    [blocks, closures, turnInFlight, processActivity],
  )
  const latestTurnId = turns.at(-1)?.id
  const jumpToTurn = useCallback(
    (id: string) => {
      controller.pinReadingPosition()
      requestAnchor(id, 'turn')
    },
    [controller, requestAnchor],
  )
  const [processTick, setProcessTick] = useState(0)
  // Hold-open decisions survive resync and session switching, but are not
  // persisted: only explicit disclosure preferences go to localStorage.
  const processSessions = useRef(
    new Map<
      string,
      {
        preferences: Map<string, boolean>
        seen: Set<string>
        held: Set<string>
        interacted: Set<string>
      }
    >(),
  )
  const processSessionKey = sessionId || 'anonymous'
  let processState = processSessions.current.get(processSessionKey)
  if (!processState) {
    processState = {
      preferences: readProcessPreferences(sessionId),
      seen: new Set(),
      held: new Set(),
      interacted: new Set(),
    }
    processSessions.current.set(processSessionKey, processState)
    if (processSessions.current.size > 20) {
      const oldest = processSessions.current.keys().next().value
      if (oldest !== undefined) processSessions.current.delete(oldest)
    }
  }
  const currentProcessState = processState
  const items = useMemo(() => {
    const searchRuns = revealedProcessRuns(blocks, new Set(search?.matches ?? []))
    // Make the arrival decision once, even if final references are not yet
    // resolvable. Returning to the bottom later never revokes a reading hold.
    for (const runId of readingClosureRunIds) currentProcessState.held.add(runId)
    for (const closure of closures) {
      if (currentProcessState.seen.has(closure.run_id)) continue
      currentProcessState.seen.add(closure.run_id)
      if (
        readingClosureRunIds.includes(closure.run_id) ||
        shouldHoldProcessOpen(
          controller.store.get().following,
          typeof window !== 'undefined' &&
            !!window.getSelection() &&
            !window.getSelection()!.isCollapsed,
          currentProcessState.interacted.has(closure.run_id),
          !!search?.query,
        )
      )
        currentProcessState.held.add(closure.run_id)
    }
    for (const runId of revealedProcessRuns(blocks, revealedIds))
      currentProcessState.held.add(runId)
    const expandedRunIds = new Set(currentProcessState.held)
    for (const [runId, open] of currentProcessState.preferences) {
      if (open) expandedRunIds.add(runId)
      else if (!currentProcessState.held.has(runId)) expandedRunIds.delete(runId)
    }
    // Search is a projection-only expansion, never a persisted reading hold.
    for (const runId of searchRuns) expandedRunIds.add(runId)
    const excluded = new Set([...revealedIds, ...(search?.matches ?? [])])
    return projectRenderItems(blocks, active, excluded, {
      ...processActivity,
      closures,
      expandedRunIds,
    })
  }, [
    blocks,
    active,
    revealedIds,
    search?.matches,
    search?.query,
    closures,
    processActivity,
    readingClosureRunIds,
    controller,
    currentProcessState,
    processTick,
  ])
  const toggleProcess = (runId: string, expanded: boolean) => {
    controller.setFollowing(false)
    currentProcessState.preferences.set(runId, expanded)
    currentProcessState.held.delete(runId)
    if (expanded) controller.holdProcessRuns([runId])
    else controller.releaseProcessHold(runId)
    if (!expanded)
      setRevealedIds(
        (prev) =>
          new Set([...prev].filter((id) => !blocks.some((b) => b.id === id && b.runId === runId))),
      )
    writeProcessPreference(sessionId, runId, expanded)
    setProcessTick((n) => n + 1)
  }
  const markProcessInteraction = () => {
    const ids = [...activeRunIds, ...deferredClosureRunIds]
    for (const id of ids) currentProcessState.interacted.add(id)
    controller.holdProcessRuns(ids)
  }
  useEffect(() => {
    const mark = () => {
      // Capture runs before click handlers request a new anchor: the opening
      // click cancels only an older seek, never its own newly requested seek.
      cancelAnchor()
      const state = controller.store.get()
      const ids = [...state.activeRunIds, ...state.deferredClosureRunIds]
      for (const id of ids) currentProcessState.interacted.add(id)
      controller.holdProcessRuns(ids)
    }
    document.addEventListener('pointerdown', mark, true)
    document.addEventListener('keydown', mark, true)
    document.addEventListener('wheel', mark, { capture: true, passive: true })
    return () => {
      document.removeEventListener('pointerdown', mark, true)
      document.removeEventListener('keydown', mark, true)
      document.removeEventListener('wheel', mark, true)
    }
  }, [controller, currentProcessState])
  useLayoutEffect(() => {
    controller.holdProcessRuns([...currentProcessState.held])
  }, [items, controller, currentProcessState])
  const followSeq = useStore(controller.store, (s) => s.followSeq)
  const scrollerRef = useRef<HTMLDivElement>(null)
  // Ids that have entered the render window at least once (fadein gate — see
  // MeasuredBlock). Lives here so it survives block remounts.
  const seenIdsRef = useRef<Set<string>>(new Set())

  // --- virtual scroll state ---
  const heightsRef = useRef<Map<string, number>>(new Map())
  // Height-estimate cache: estimateHeight does a full-text scan (split/regex) on unmeasured blocks, while the visible-range
  // computation recalculates it for all unmeasured blocks on every scroll/measure frame — when a block's version v is
  // unchanged, reuse the previous estimate directly.
  const estRef = useRef<Map<string, { v: number; h: number }>>(new Map())
  const [measureTick, setMeasureTick] = useState(0)
  const [viewport, setViewport] = useState({ top: 0, height: 0 })

  // Block height: the measured value wins; unmeasured blocks use the estimate cache (a stream block's v grows with text, so its cache entry invalidates automatically).
  const blockHeightOf = useCallback((b: BlockModel) => {
    const measured = heightsRef.current.get(b.id)
    if (measured != null) return measured
    const cached = estRef.current.get(b.id)
    if (cached && cached.v === b.v) return cached.h
    const h = estimateHeight(b)
    estRef.current.set(b.id, { v: b.v, h })
    return h
  }, [])

  // Group layout keys include membership, versions and disclosure state. A
  // collapsed measurement must never be reused for an expanded virtual remount.
  const layoutKey = useCallback(
    (item: RenderItem) =>
      item.kind === 'block'
        ? item.layoutVariant
          ? `${item.id}:${item.layoutVariant}`
          : item.id
        : item.kind === 'delivery-tool'
          ? `${item.id}:${item.tool.v}:${item.review ? 'review' : 'media'}`
          : item.kind === 'process-head'
            ? `${item.id}:${item.members.map((b) => `${b.id}.${b.v}`).join(',')}:${item.hidden ? 'closed' : 'open'}`
            : `${item.id}:${item.tools.map((b) => `${b.id}.${b.v}`).join(',')}:${expandedGroups.get(item.firstCallId) ? 'open' : 'closed'}`,
    [expandedGroups],
  )
  const heightOf = useCallback(
    (item: RenderItem) => {
      if (item.kind === 'block' && !item.layoutVariant) return blockHeightOf(item.block)
      const measured = heightsRef.current.get(layoutKey(item))
      if (measured != null) return measured
      if (item.kind === 'block') {
        const figures = item.answerMarkdown?.filter((part) => part.kind === 'image').length ?? 0
        return estimateHeight(item.block) + figures * 340
      }
      if (item.kind === 'process-head') return 28
      if (item.kind === 'delivery-tool') {
        const completion = item.tool.completion
        const mediaCount = completion?.images?.length || completion?.artifacts?.length || 0
        return 36 + mediaCount * 340 + (item.review ? 28 : 0)
      }
      return expandedGroups.get(item.firstCallId)
        ? 44 + item.tools.reduce((sum, b) => sum + blockHeightOf(b), 0)
        : 44
    },
    [blockHeightOf, expandedGroups, layoutKey],
  )
  const lastLayoutKeyRef = useRef<string | undefined>(undefined)
  lastLayoutKeyRef.current = items.length ? layoutKey(items[items.length - 1]) : undefined

  // --- search state (opened/closed by the TranscriptSearch bar) ---
  const searchNavSeq = search?.navSeq ?? 0
  const searchTarget = search?.matches[search.index]

  const layoutSignature = useMemo(() => items.map(layoutKey).join('|'), [items, layoutKey])
  // Shared geometry: scroll-only updates reuse these arrays, rather than scanning
  // the transcript again. The snapshot owns old heights even after cache pruning.
  const geometry = useMemo(() => {
    const offsets: number[] = []
    const heights: number[] = []
    const userOffsets = new Map<string, number>()
    let total = 0
    for (const item of items) {
      if (item.kind === 'block' && item.block.kind === 'user') userOffsets.set(item.id, total)
      offsets.push(total)
      const height = heightOf(item)
      heights.push(height)
      total += height + BLOCK_GAP_PX
    }
    return { items, offsets, heights, total, userOffsets }
  }, [items, measureTick, heightOf])
  const turnPositions = useMemo(() => {
    const ids: string[] = []
    const offsets: number[] = []
    for (const { id } of turns) {
      const offset = geometry.userOffsets.get(id)
      if (offset != null) {
        ids.push(id)
        offsets.push(offset)
      }
    }
    return { ids, offsets }
  }, [turns, geometry.userOffsets])
  // A seek samples current virtual geometry without restarting its retry budget
  // on every ResizeObserver measurement or projection update.
  const seekGeometry = useRef(geometry)
  seekGeometry.current = geometry
  const previousLayoutRef = useRef<{
    geometry: typeof geometry
    firstBlockId?: string
    controller: TranscriptController
    top: number
    inset: number
    searchNavSeq: number
    followSeq: number
  } | null>(null)
  // Record actual scroll intent before React changes the projection. Reading
  // only the post-commit DOM scrollTop loses it when content shrinks/clamps.
  const readingTopRef = useRef(0)
  const restoredTopRef = useRef<number | null>(null)

  useLayoutEffect(() => {
    const el = scrollerRef.current
    if (!el) return
    const prev = previousLayoutRef.current
    const state = controller.store.get()
    const firstBlockId = blocks[0]?.id
    const sameSession = prev?.controller === controller && prev.firstBlockId === firstBlockId
    if (!sameSession) restoredTopRef.current = null
    const inner = el.querySelector('.transcript-inner')
    const inset = inner ? parseFloat(getComputedStyle(inner).paddingTop) || 0 : 24
    const navigatingSearch = searchNavSeq !== 0 && searchNavSeq !== prev?.searchNavSeq
    if (
      prev &&
      sameSession &&
      firstBlockId &&
      prev.geometry !== geometry &&
      !state.following &&
      state.preserveScrollTop == null &&
      !anchorTarget &&
      !navigatingSearch &&
      prev.followSeq === followSeq &&
      el.clientHeight > 0
    ) {
      const bottomInset = inner ? parseFloat(getComputedStyle(inner).paddingBottom) || 0 : 12
      const top = readingAnchorTop(
        prev.geometry,
        geometry,
        prev.top,
        prev.inset,
        inset,
        bottomInset,
        el.clientHeight,
      )
      if (top != null) {
        // A shrinking layout may already have clamped scrollTop. Still mark
        // the restoration so that clamp is not mistaken for user follow intent.
        if (top !== el.scrollTop) el.scrollTop = top
        readingTopRef.current = el.scrollTop
        restoredTopRef.current = el.scrollTop
        setViewport({ top: el.scrollTop, height: el.clientHeight })
      }
    }
    previousLayoutRef.current = {
      geometry,
      firstBlockId,
      controller,
      top: readingTopRef.current,
      inset,
      searchNavSeq,
      followSeq,
    }
  }, [geometry, blocks, controller, searchNavSeq, followSeq, anchorTarget])

  // Programmatic search/jump/follow/snapshot effects publish their final top
  // through viewport; ordinary scroll updates also refresh this without scans.
  useLayoutEffect(() => {
    readingTopRef.current = viewport.top
    if (previousLayoutRef.current) previousLayoutRef.current.top = viewport.top
  }, [viewport.top])

  // Block ids are globally monotonically increasing and never reused: not clearing heights/seenIds on session switch
  // is a slow leak (old session ids occupy the Maps forever). Clear on empty/reset
  // and prune stale layout keys and disclosure state after projection changes.
  useLayoutEffect(() => {
    const heights = heightsRef.current
    const ests = estRef.current
    const seen = seenIdsRef.current
    if (blocks.length === 0) {
      heights.clear()
      ests.clear()
      seen.clear()
      setExpandedGroups((prev) => (prev.size ? new Map() : prev))
      setRevealedIds((prev) => (prev.size ? new Set() : prev))
      cancelAnchor()
      return
    }
    const callIds = new Set(
      blocks.flatMap((b) => (b.kind === 'tool' && b.callId ? [b.callId] : [])),
    )
    setExpandedGroups((prev) => {
      if ([...prev.keys()].every((id) => callIds.has(id))) return prev
      return new Map([...prev].filter(([id]) => callIds.has(id)))
    })
    const blockIds = new Set(blocks.map((b) => b.id))
    if (anchorTarget && !blockIds.has(anchorTarget.id)) cancelAnchor()
    if (clampedTurnId && !blockIds.has(clampedTurnId)) setClampedTurnId(null)
    setRevealedIds((prev) => {
      if ([...prev].every((id) => blockIds.has(id))) return prev
      return new Set([...prev].filter((id) => blockIds.has(id)))
    })
    const layoutIds = new Set(items.map(layoutKey))
    // Grouped children are not individually measured. Discard their old
    // singleton measurements: a later ungroup/remount resets child disclosures
    // and must use estimates until ResizeObserver measures the new layout.
    for (const id of [...heights.keys()]) if (!layoutIds.has(id)) heights.delete(id)
    for (const id of [...ests.keys()]) if (!blockIds.has(id)) ests.delete(id)
    const seenIds = new Set([...blockIds, ...layoutIds])
    for (const id of [...seen]) if (!seenIds.has(id)) seen.delete(id)
  }, [blocks, items, layoutKey, anchorTarget, clampedTurnId])

  const measure = useCallback(
    (id: string, h: number) => {
      const map = heightsRef.current
      const prev = map.get(id)
      if (prev == null || Math.abs(prev - h) > 1) {
        map.set(id, h)
        setMeasureTick((t) => t + 1)
        // Pure-DOM resizes of the last block (e.g. the reasoning <details>
        // being toggled) produce no store update, so no follow request is
        // scheduled — re-snap here when following to keep the bottom pinned.
        const st = controller.store.get()
        if (st.following && lastLayoutKeyRef.current === id) {
          controller.followNow()
        }
      }
    },
    [controller],
  )

  // Track the container size and initial scroll position.
  useLayoutEffect(() => {
    const el = scrollerRef.current
    if (!el) return
    const update = () => setViewport({ top: el.scrollTop, height: el.clientHeight })
    update()
    const ro = new ResizeObserver(update)
    ro.observe(el)
    return () => ro.disconnect()
  }, [])

  useLayoutEffect(() => {
    if (!scrollerOut) return
    scrollerOut.el = scrollerRef.current
    return () => {
      scrollerOut.el = null
    }
  }, [scrollerOut])

  // Cross-view jumps use the same seeking mechanism as Trace/Maze/share. Match
  // the selector against a detached anchor, so even unmounted grouped children
  // remain discoverable without parsing CSS escapes or touching the model.
  useLayoutEffect(() => {
    const el = scrollerRef.current
    if (!el) return
    const reveal = (event: Event) => {
      const selector = (event as CustomEvent<string>).detail
      if (typeof selector !== 'string') return
      let target: BlockModel | undefined
      try {
        const current = el.querySelector(selector)
        if (current instanceof HTMLElement && current.offsetParent !== null) {
          controller.setFollowing(false)
          return
        }
        const probe = document.createElement('div')
        target = blocks.find((b) => {
          if (b.kind !== 'tool' || !b.callId) return false
          probe.dataset.callId = b.callId
          return probe.matches(selector)
        })
      } catch {
        // Ignore malformed view-only anchor requests without changing scroll intent.
        return
      }
      if (!target) return
      controller.setFollowing(false)
      setRevealedIds((prev) => new Set([...prev, target.id]))
      if (target.runId) currentProcessState.held.add(target.runId)
      setProcessTick((n) => n + 1)
      requestAnchor(target.id)
    }
    el.addEventListener('loom-reveal-anchor', reveal)
    return () => el.removeEventListener('loom-reveal-anchor', reveal)
  }, [blocks, controller, currentProcessState, requestAnchor])

  useLayoutEffect(() => {
    if (!anchorTarget) return
    const { id, kind } = anchorTarget
    const inset = kind === 'turn' ? TURN_JUMP_INSET : 80
    let tries = 0
    let corrections = 0
    let settled = 0
    let timer = 0
    const finish = () => {
      if (pendingAnchor.current !== anchorTarget) return
      pendingAnchor.current = null
      anchorScrollTop.current = null
      setAnchorTarget(null)
    }
    const seek = () => {
      if (pendingAnchor.current !== anchorTarget) return
      const el = scrollerRef.current
      if (el && el.clientHeight > 0) {
        const target = el.querySelector<HTMLElement>(`[data-block-id="${CSS.escape(id)}"]`)
        let desired: number | undefined
        if (target && target.offsetParent !== null) {
          // Correct estimates only after the requested row is mounted.
          // Actual rects include current padding and all measured predecessors.
          desired =
            el.scrollTop +
            target.getBoundingClientRect().top -
            el.getBoundingClientRect().top -
            el.clientTop -
            inset
        } else {
          const current = seekGeometry.current
          const index = current.items.findIndex((item) => item.kind === 'block' && item.id === id)
          if (index >= 0) {
            const inner = el.querySelector('.transcript-inner')
            const padding = inner ? parseFloat(getComputedStyle(inner).paddingTop) || 0 : 24
            desired = current.offsets[index] + padding - inset
          }
        }
        if (desired != null) {
          const top = Math.max(0, Math.min(desired, el.scrollHeight - el.clientHeight))
          if (Math.abs(el.scrollTop - top) > 1) {
            anchorScrollTop.current = top
            el.scrollTop = top
            anchorScrollTop.current = el.scrollTop
            readingTopRef.current = el.scrollTop
            setViewport({ top: el.scrollTop, height: el.clientHeight })
            settled = 0
            if (target) corrections++
          } else if (target) {
            anchorScrollTop.current = el.scrollTop
            settled++
          }
          if (target && (settled >= 2 || corrections >= 3)) {
            if (kind === 'turn') {
              const gap = el.scrollHeight - el.clientHeight - el.scrollTop
              if (id === latestTurnId && gap <= 1) controller.setFollowing(true)
              else {
                // Older turns may clamp to the end when several fit on screen.
                // That is still an explicit history jump, not a request to follow.
                if (desired > top + 1) setClampedTurnId(id)
                restoredTopRef.current = el.scrollTop
              }
            } else target.focus({ preventScroll: true })
            finish()
            return
          }
        }
      }
      // Same bounded polling window as seekToAnchor; unlike that external
      // helper, this local correction is cancellable and never smooth-scrolls.
      if (++tries < 40) timer = window.setTimeout(seek, 100)
      else finish()
    }
    seek()
    return () => window.clearTimeout(timer)
  }, [anchorTarget, controller, latestTurnId, sessionId])

  // A projection/disclosure change can shrink earlier rows without resizing the
  // last singleton. Keep a following reader pinned even in that case; never
  // steal an up-scrolled reader's position.
  useLayoutEffect(() => {
    if (controller.store.get().following) controller.followNow()
  }, [layoutSignature, controller])

  // Snap-to-bottom requests: the controller's rAF callback bumps followSeq; this consumes it
  useLayoutEffect(() => {
    if (followSeq === 0) return
    const el = scrollerRef.current
    if (!el) return
    el.scrollTop = el.scrollHeight
    // Sync the virtualizer's viewport immediately instead of waiting for the
    // async scroll event: the blocks at the snap target must enter the render
    // range in this same commit, otherwise the bottom block can stay
    // unrendered (blank) until the browser dispatches the scroll event.
    setViewport({ top: el.scrollTop, height: el.clientHeight })
  }, [followSeq])

  // Preserve scroll on resync: AppController writes preserveScrollTop before applySnapshot; it's restored here
  // after the DOM rebuild (content is from the same source, so scrollTop stays approximately valid)
  useLayoutEffect(() => {
    const t = controller.store.get().preserveScrollTop
    if (t != null && scrollerRef.current) {
      scrollerRef.current.scrollTop = t
      setViewport({ top: t, height: scrollerRef.current.clientHeight })
      controller.store.update((s) => {
        s.preserveScrollTop = null
      })
    }
  }, [blocks, controller])

  // Search navigation: navSeq changes (query change / paging) → scroll to the current hit block and flash a hint.
  // Only navSeq increments count: streaming output rebuilds the blocks/search objects every frame; without limiting
  // to navSeq, the user inspecting hits would be yanked back to the match by every new token.
  const lastNavSeqRef = useRef(0)
  useLayoutEffect(() => {
    // Reset to zero after search closes (Esc / session switch): the next session's navSeq recounts from 1
    // and must not collide with a stale value
    if (!search) {
      lastNavSeqRef.current = 0
      return
    }
    if (searchNavSeq === 0 || searchNavSeq === lastNavSeqRef.current) return
    cancelAnchor()
    setClampedTurnId(null)
    lastNavSeqRef.current = searchNavSeq
    const targetId = search.matches[search.index]
    if (!targetId) return
    const el = scrollerRef.current
    if (!el) return
    // The target block may never have entered the render window (unmeasured): accumulate with the same estimates the virtualizer uses
    let offset: number | null = null
    let acc = 0
    for (const b of items) {
      if (b.id === targetId) {
        offset = acc
        break
      }
      acc += heightOf(b) + BLOCK_GAP_PX
    }
    if (offset == null) return
    // Jumping to a historical hit: detach from bottom following (streaming output shouldn't steal the view during search browsing)
    controller.store.update((s) => {
      s.following = false
    })
    el.scrollTop = Math.max(0, offset - 80)
    setViewport({ top: el.scrollTop, height: el.clientHeight })
    // Quick flash to mark the hit position. The target block may just have entered the render window: wait two frames
    // (virtualizer commit + browser render) before looking for the DOM node.
    let timer = 0
    const raf = requestAnimationFrame(() => {
      requestAnimationFrame(() => {
        const wrap = el.querySelector(`[data-block-id="${targetId}"]`)
        if (!wrap) return
        wrap.classList.remove('search-flash')
        void (wrap as HTMLElement).offsetWidth // reflow: replays the animation on consecutive jumps to the same block
        wrap.classList.add('search-flash')
        timer = window.setTimeout(() => wrap.classList.remove('search-flash'), 1300)
      })
    })
    return () => {
      cancelAnimationFrame(raf)
      if (timer) clearTimeout(timer)
    }
  }, [searchNavSeq, search, items, controller, heightOf])

  // During streaming output: quietly refresh the hit count (new blocks may match the current query; no scrolling is triggered).
  useEffect(() => {
    if (!search?.query) return
    const t = setTimeout(() => controller.refreshSearch(), 300)
    return () => clearTimeout(t)
  }, [blocks, search, controller])

  // --- visible range computation ---
  const { renderStart, renderEnd, topPad, bottomPad } = useMemo(() => {
    const n = geometry.items.length
    if (n === 0) return { renderStart: 0, renderEnd: 0, topPad: 0, bottomPad: 0 }
    const { offsets, total } = geometry

    const top = viewport.top
    const bottom = top + viewport.height
    const start = Math.max(0, lowerBound(offsets, top) - 1)
    const end = lowerBound(offsets, bottom)
    const rs = Math.max(0, start - OVERSCAN)
    const re = Math.min(n, end + OVERSCAN)

    const topPad = rs > 0 ? offsets[rs] : 0
    const bottomPad = re < n ? total - offsets[re] : 0
    return { renderStart: rs, renderEnd: re, topPad, bottomPad }
  }, [geometry, viewport])

  const visible = useMemo(
    () => items.slice(renderStart, renderEnd),
    [items, renderStart, renderEnd],
  )

  const onTranscriptScroll = useRafScroll<HTMLDivElement>((el) => {
    readingTopRef.current = el.scrollTop
    if (previousLayoutRef.current) previousLayoutRef.current.top = el.scrollTop
    setViewport({ top: el.scrollTop, height: el.clientHeight })
    const restoredTop = restoredTopRef.current
    restoredTopRef.current = null
    // Shrinking history can clamp an up-scroll anchor near the bottom. That
    // programmatic restore is not permission to resume streaming follow.
    if (pendingAnchor.current || (restoredTop != null && Math.abs(el.scrollTop - restoredTop) < 1))
      return
    setClampedTurnId(null)
    const gap = el.scrollHeight - el.scrollTop - el.clientHeight
    controller.setFollowing(gap < FOLLOW_THRESHOLD_PX)
  })

  const readingEdge = viewport.top + TURN_READING_EDGE - (previousLayoutRef.current?.inset ?? 24)
  const readingIndex = Math.max(0, lowerBound(turnPositions.offsets, readingEdge) - 1)
  const activeTurnId =
    anchorTarget?.kind === 'turn'
      ? anchorTarget.id
      : following
        ? latestTurnId
        : (clampedTurnId ?? turnPositions.ids[readingIndex])

  const cls =
    'transcript' +
    (className ? ' ' + className : '') +
    (loading && blocks.length > 0 ? ' is-loading' : '')
  const scroller = (
    <div
      id="transcript"
      className={cls}
      ref={scrollerRef}
      onPointerDownCapture={markProcessInteraction}
      onKeyDownCapture={markProcessInteraction}
      onWheelCapture={markProcessInteraction}
      onScroll={(event) => {
        // Our own estimate/correction scroll is expected. Any other scroll
        // intent cancels the pending seek synchronously, before a timer can fire.
        if (
          pendingAnchor.current &&
          (anchorScrollTop.current == null ||
            Math.abs(event.currentTarget.scrollTop - anchorScrollTop.current) > 1)
        )
          cancelAnchor()
        // Capture top synchronously; the layout may change before the rAF flush.
        readingTopRef.current = event.currentTarget.scrollTop
        if (previousLayoutRef.current) previousLayoutRef.current.top = readingTopRef.current
        onTranscriptScroll(event)
      }}
    >
      <div id="blocks" className="transcript-inner">
        {loading && blocks.length === 0 && (
          <div className="skeleton-rows" aria-hidden="true">
            <div className="sk-row sk-w-40" />
            <div className="sk-row sk-w-85" />
            <div className="sk-row sk-w-70" />
            <div className="sk-row sk-w-55" />
            <div className="sk-row sk-w-85" />
          </div>
        )}
        {topPad > 0 && <div style={{ height: topPad }} aria-hidden="true" />}
        {visible.map((b) => {
          const timeline = timelineNodeInfo(b)
          const body =
            b.kind === 'block' ? (
              <BlockView
                block={b.block}
                io={io}
                searchHit={b.id === searchTarget}
                answerMarkdown={b.answerMarkdown}
              />
            ) : b.kind === 'delivery-tool' ? (
              <ToolBlock
                {...b.tool}
                presentation="delivery"
                review={b.review}
                onShowProcess={() => {
                  toggleProcess(b.runId, true)
                  requestAnchor(b.tool.id)
                }}
              />
            ) : b.kind === 'process-head' ? (
              <ProcessDisclosure
                item={b}
                onToggle={() => toggleProcess(b.runId, b.hidden)}
                onLocate={(id) => {
                  toggleProcess(b.runId, true)
                  requestAnchor(id)
                }}
              />
            ) : (
              <ToolGroupView
                item={b}
                io={io}
                open={expandedGroups.get(b.firstCallId) ?? false}
                onToggle={() =>
                  setExpandedGroups((prev) => {
                    const next = new Map(prev)
                    next.set(b.firstCallId, !prev.get(b.firstCallId))
                    return next
                  })
                }
              />
            )
          return (
            <MeasuredBlock
              key={b.id}
              id={layoutKey(b)}
              measure={measure}
              seenIds={seenIdsRef.current}
            >
              {timeline ? (
                <div
                  className={
                    'process-timeline-item ' +
                    timeline.tone +
                    (timeline.pulsing ? ' is-pulsing' : '') +
                    (timeline.compact ? ' is-compact' : '')
                  }
                >
                  {body}
                </div>
              ) : (
                body
              )}
            </MeasuredBlock>
          )
        })}
        {bottomPad > 0 && <div style={{ height: bottomPad }} aria-hidden="true" />}
      </div>
      {children}
      {empty && (
        <div id="empty-state" className="empty-state" hidden={empty.hidden}>
          <div className="brand">
            <LoomBrand size={32} />
          </div>
          <p id="empty-hint">{empty.hint}</p>
          <p>
            <button
              id="empty-add-ws"
              className="btn"
              type="button"
              hidden={!empty.showAddWs}
              onClick={empty.onAddWs}
            >
              Add workspace&hellip;
            </button>
          </p>
        </div>
      )}
      <button
        id="follow-btn"
        className="follow-btn"
        hidden={following}
        onClick={() => {
          setClampedTurnId(null)
          controller.followNow()
        }}
      >
        <Icon name="arrow-down" /> Back to bottom
      </button>
    </div>
  )
  return (
    <div className="transcript-viewport">
      {scroller}
      {!loading && turns.length > 1 && (
        <TranscriptTurnRail
          key={sessionId}
          turns={turns}
          activeId={activeTurnId}
          onSelect={jumpToTurn}
        />
      )}
    </div>
  )
}

// TranscriptSearch — in-session full-text search bar (mounted at the top of App's chat-pane,
// summoned via Cmd/Ctrl+F). The input text is local state, debounced 150ms before being written to the controller;
// scroll positioning and flash happen inside TranscriptView (it's the only one that knows the virtualization geometry).
export function TranscriptSearch({ controller }: { controller: TranscriptController }) {
  const search = useStore(controller.store, (s) => s.search)
  const [q, setQ] = useState('')
  const lastSentRef = useRef('')
  const inputRef = useRef<HTMLInputElement>(null)

  useEffect(() => {
    inputRef.current?.focus()
  }, [])

  // Debounced write to the controller; only react to real q changes (the search object is rebuilt after each submit,
  // so it must not be a trigger source, or it would cause one extra duplicate submit + scroll)
  useEffect(() => {
    if (!search || q === lastSentRef.current) return
    const t = setTimeout(() => {
      lastSentRef.current = q
      controller.setSearchQuery(q)
    }, 150)
    return () => clearTimeout(t)
  }, [q, search, controller])

  if (!search) return null
  const total = search.matches.length
  return (
    <div className="transcript-search" role="search">
      <input
        ref={inputRef}
        className="ts-input"
        type="search"
        placeholder="Search this session…"
        value={q}
        onChange={(e) => setQ(e.target.value)}
        onKeyDown={(e) => {
          if (e.nativeEvent.isComposing) return // Esc/Enter yield to the IME candidate window first
          if (e.key === 'Enter') {
            e.preventDefault()
            controller.searchNav(e.shiftKey ? -1 : 1)
          } else if (e.key === 'Escape') {
            e.stopPropagation() // don't bubble to the global Esc (cancel turn) handler
            controller.closeSearch()
          }
        }}
      />
      <span className="ts-count">{total > 0 ? `${search.index + 1}/${total}` : 'No results'}</span>
      <button
        type="button"
        className="icon-btn sm"
        title="Previous (Shift+Enter)"
        disabled={total === 0}
        onClick={() => controller.searchNav(-1)}
      >
        <Icon name="arrow-up" />
      </button>
      <button
        type="button"
        className="icon-btn sm"
        title="Next (Enter)"
        disabled={total === 0}
        onClick={() => controller.searchNav(1)}
      >
        <Icon name="arrow-down" />
      </button>
      <button
        type="button"
        className="icon-btn sm"
        title="Close (Esc)"
        onClick={() => controller.closeSearch()}
      >
        <Icon name="xmark" />
      </button>
    </div>
  )
}
