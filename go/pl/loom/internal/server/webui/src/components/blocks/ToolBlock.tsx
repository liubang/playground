// ToolBlock.tsx — tool block renderer (one-to-one with the old blocks.js toolBlock).
// The live event's preview is a bounded excerpt; full content is fetched on demand
// via fetchToolOutput. The snapshot rebuild path has full_text and never needs it.

import { memo, useEffect, useId, useMemo, useState } from 'react'
import type { ToolApproval, ToolCompletion } from '../../app/transcript'
import {
  combinedToolTime,
  runCmdResult,
  toolDelivery,
  toolOutcome,
  type ToolModel,
} from '../../lib/toolGroups'
import { fmtDuration, copyText } from '../../lib/format'
import { diffForToolCall, parseDiff } from '../../lib/diff'
import { Icon, type IconName } from '../../lib/icons'
import { DiffView } from './DiffView'
import { ArtifactBlock, InlineImage, RunCmdAttachment } from './images'
import type { ApprovalDecision, ArtifactRef } from '../../protocol/events'
import { ApprovalCard, ApprovalReceipt } from './cards'
import { useBlocksIO } from './context'

const TOOL_STATUS = {
  success: ['ok', 'check', 'Succeeded'],
  failed: ['err', 'xmark', 'Failed'],
  cancelled: ['canceled', 'ban', 'Cancelled'],
  unknown: ['unknown', 'circle-question', 'Result unknown'],
} as const

// Tool kind → [icon, plain-language verb]: the header row shows verb + target
// (what the agent is doing at a glance); the raw toolName goes into the tooltip
// for debugging. MCP tools take the mcp__ prefix branch.
const TOOL_META: Record<string, [IconName, string]> = {
  read_file: ['eye', 'read'],
  list_dir: ['folder-open', 'list'],
  glob: ['magnifying-glass', 'glob'],
  grep: ['magnifying-glass', 'grep'],
  search: ['magnifying-glass', 'search'],
  search_text: ['magnifying-glass', 'search'],
  edit: ['pen-to-square', 'edit'],
  write: ['file', 'write'],
  run_cmd: ['terminal', 'run'],
  exec_session: ['terminal', 'exec'],
  // Retired tool names stay mapped so historical transcripts (merged into
  // exec_session/update_task/memory) still render their icon and label.
  write_stdin: ['terminal', 'stdin'],
  delegate_task: ['robot', 'delegate'],
  cancel_subagent: ['ban', 'cancel subagent'],
  update_task: ['square-check', 'task'],
  update_plan: ['square-check', 'plan'],
  update_goal: ['star', 'goal'],
  memory: ['database', 'memory'],
  view_image: ['image', 'view image'],
  present_image: ['image', 'image'],
  generate_image: ['image', 'generate image'],
  web_fetch: ['download', 'fetch'],
  web_search: ['magnifying-glass', 'web search'],
  kb_search: ['database', 'kb search'],
  kb_read: ['database', 'kb read'],
  read_skill: ['puzzle-piece', 'skill'],
}

function toolMeta(toolName: string): [IconName, string] {
  const meta = TOOL_META[toolName]
  if (meta) return meta
  if (toolName.startsWith('mcp__')) return ['plug', toolName.slice(5) || 'mcp']
  return ['gear', toolName || 'tool']
}

export function toolGroupSummary(tools: readonly ToolModel[]) {
  const verbs = [...new Set(tools.map((tool) => toolMeta(tool.toolName)[1]))].join(' · ')
  const duration = combinedToolTime(tools)
  return { verbs, duration }
}

// Tools whose display target is a workspace file path (and thus revealable in
// the right panel).
const FILE_PATH_TOOLS = new Set(['read_file', 'edit', 'write'])

// Tiered Scheme A tool classification (matches Swift TranscriptModel.swift):
// - Read-only exploration: compact borderless timeline rows
// - Commands: terminal-styled cards with $ prefix & exit pill
// - File edits: structured cards with +N/-M counts & inline diff
export const READ_ONLY_TOOLS = new Set([
  'read_file',
  'list_dir',
  'glob',
  'grep',
  'search',
  'search_text',
  'web_fetch',
  'web_search',
  'kb_search',
  'kb_read',
  'read_skill',
  'view_image',
])
export const COMMAND_TOOLS = new Set(['run_cmd', 'exec_session', 'write_stdin'])
export const EDIT_TOOLS = new Set(['edit', 'write'])

export function riskLevel(risk?: string | number): number {
  if (typeof risk === 'number') return Number.isFinite(risk) ? risk : 0
  if (typeof risk === 'string') {
    const n = parseInt(risk.replace(/^R/i, ''), 10)
    return Number.isFinite(n) ? n : 0
  }
  return 0
}

// pathFromArgs reads the canonical file path out of edit/write args (snapshot
// rebuilds carry args; the live path carries target).
function pathFromArgs(args: unknown): string {
  if (args && typeof args === 'object') {
    const a = args as Record<string, unknown>
    const v = a.path ?? a.file_path
    if (typeof v === 'string' && v) return v
  }
  return ''
}

export interface ToolBlockProps {
  callId?: string // anchor: the maze's chat jump looks up the DOM row by it (data-call-id)
  toolName: string
  target?: string
  diff?: string
  // Snapshot-rebuilt block: the diff is not in the snapshot; it is recomputed from edit/write args only inside the render window
  diffArgs?: { name: string; args: unknown }
  approvals?: readonly ToolApproval[]
  onResolveApproval?: (approvalId: string, decision: ApprovalDecision) => void
  revealApproval?: boolean // search hit: open the tool's review without persisting a preference
  completion?: ToolCompletion
  // fetchToolOutput: for copying the full output (the live path's preview is bounded)
  fetchToolOutput?: () => Promise<string>
  presentation?: 'process' | 'delivery'
  review?: boolean
  grouped?: boolean
  onShowProcess?: () => void
}

export const ToolBlock = memo(function ToolBlock({
  callId,
  toolName,
  target,
  diff,
  diffArgs,
  approvals,
  onResolveApproval,
  revealApproval,
  completion,
  fetchToolOutput,
  presentation = 'process',
  review = false,
  grouped = false,
  onShowProcess,
}: ToolBlockProps) {
  const [targetExpanded, setTargetExpanded] = useState(false)
  const [reviewExpanded, setReviewExpanded] = useState(false)
  const reviewId = useId()
  const firstPendingReview = approvals?.find((approval) => approval.kind === 'pending')
  const awaitingApproval = !!firstPendingReview
  const reviewOpen = awaitingApproval || !!revealApproval || reviewExpanded
  // Pending reviews are pinned open. Leave the result open on this mounted
  // tool after the decision, but let it be folded again like historical reviews.
  useEffect(() => {
    if (awaitingApproval) setReviewExpanded(true)
  }, [awaitingApproval])
  const firstReview = approvals?.[0]
  const { revealFile } = useBlocksIO()
  // A file path we can hand to the right panel: prefer structured args, fall
  // back to the display target for the known file tools.
  const revealPath =
    pathFromArgs(diffArgs?.args) || (FILE_PATH_TOOLS.has(toolName) ? target || '' : '')
  const canReveal = !!revealFile && !!revealPath
  // Lazy diff: this component is only mounted inside the virtualized render window; useMemo caches by
  // diffArgs reference, so the LCS is not recomputed after scrolling away
  const diffText = useMemo(
    () =>
      presentation === 'delivery'
        ? undefined
        : (diff ??
          (diffArgs ? diffForToolCall(diffArgs.name, diffArgs.args) || undefined : undefined)),
    [diff, diffArgs, presentation],
  )

  const outcome = toolOutcome({ toolName, completion })
  let statusEl
  if (awaitingApproval) {
    statusEl = <span className="tool-status awaiting">Awaiting approval</span>
  } else if (outcome === 'pending') {
    statusEl = <span className="tool-status running">Running</span>
  } else {
    const [className, icon, label] = TOOL_STATUS[outcome]
    // Success is icon-only; keep a visible label for anything that needs attention.
    statusEl = (
      <span
        className={`tool-status ${className}`}
        title={outcome === 'success' ? label : undefined}
      >
        <Icon name={icon} /> {outcome !== 'success' && label}
      </span>
    )
  }

  const getFullText = async (): Promise<string> => {
    if (completion?.full_text) return completion.full_text
    if (fetchToolOutput) return fetchToolOutput()
    return completion?.preview || '' // fall back to copying the excerpt when the server is unreachable
  }

  const { command, attachments, images, media, deliveryMedia } = useMemo(
    () => toolDelivery({ toolName, completion }),
    [toolName, completion],
  )
  const diffStats = useMemo(() => {
    if (!diffText) return null
    const parsed = parseDiff(diffText)
    return parsed.adds > 0 || parsed.dels > 0 ? { adds: parsed.adds, dels: parsed.dels } : null
  }, [diffText])
  const commandPreview =
    command?.text && command.text.length > 600 ? command.text.slice(0, 600) + '\n…' : command?.text
  const [icon, verb] = toolMeta(toolName)
  const needsAttention = awaitingApproval || outcome === 'failed' || outcome === 'cancelled'
  const isCompact = !needsAttention && (grouped || READ_ONLY_TOOLS.has(toolName))
  const isCommand = !isCompact && COMMAND_TOOLS.has(toolName)
  const isEdit = !isCompact && EDIT_TOOLS.has(toolName)
  const pendingRisk = approvals?.reduce(
    (max, a) => (a.kind === 'pending' ? Math.max(max, riskLevel(a.payload.risk)) : max),
    0,
  )
  const accentCls = awaitingApproval
    ? (pendingRisk ?? 0) >= 3
      ? ' has-accent is-accent-error'
      : ' has-accent is-accent-warn'
    : outcome === 'failed'
      ? ' has-accent is-accent-error'
      : ''
  const tierCls = isCompact
    ? ' is-compact'
    : isCommand
      ? ' is-command'
      : isEdit
        ? ' is-edit'
        : ' is-card'
  const mediaEl =
    images.length > 0
      ? images.map((img, i) => <InlineImage key={i} mediaType={img.media_type} data={img.data} />)
      : (presentation === 'delivery' ? deliveryMedia : media).map((art) => (
          <ArtifactBlock key={art.id} artifact={art} />
        ))
  if (presentation === 'delivery') {
    return (
      <div className="block tool-delivery">
        <div className="delivery-caption">
          <span title={target}>{`From ${verb}${target ? ` · ${target}` : ''}`}</span>
          {review && onShowProcess && (
            <button type="button" className="process-toggle" onClick={onShowProcess}>
              Review in processing details
            </button>
          )}
        </div>
        {mediaEl}
      </div>
    )
  }
  return (
    <div className={'block block-tool' + tierCls + accentCls} data-call-id={callId || undefined}>
      <div className="tool-head">
        {isCommand ? (
          <span className="tool-prompt mono" title={toolName || 'tool'} aria-hidden="true">
            $
          </span>
        ) : (
          <span className="tool-kind" title={toolName || 'tool'}>
            <Icon name={icon} />
          </span>
        )}
        {!isCommand && <span className="tool-name mono">{verb}</span>}
        {target &&
          (canReveal ? (
            <button
              type="button"
              className={'tool-target mono is-path' + (targetExpanded ? ' expanded' : '')}
              title={`${target} — open in the file panel`}
              onClick={(e) => {
                e.stopPropagation()
                revealFile!(revealPath)
              }}
            >
              {target}
            </button>
          ) : (
            // After CSS ellipsis truncation, both the native tooltip and click-to-expand
            // (wrapped display) reveal the full content.
            <span
              className={'tool-target mono' + (targetExpanded ? ' expanded' : '')}
              title={target}
              onClick={(e) => {
                e.stopPropagation()
                setTargetExpanded((v) => !v)
              }}
            >
              {target}
            </span>
          ))}
        {isEdit && diffStats && (
          <span className="tool-diff-pills mono">
            {diffStats.adds > 0 && <span className="diff-pill is-add">+{diffStats.adds}</span>}
            {diffStats.dels > 0 && <span className="diff-pill is-del">−{diffStats.dels}</span>}
          </span>
        )}
        {isCommand && command?.exitCode != null && (
          <span
            className={'tool-exit-pill mono' + (command.exitCode === 0 ? ' is-ok' : ' is-err')}
            title={`Exit code ${command.exitCode}`}
          >
            exit {command.exitCode}
          </span>
        )}
        {statusEl}
        {!!approvals?.length && (
          <button
            type="button"
            className="tool-review-toggle"
            aria-expanded={reviewOpen}
            aria-controls={reviewId}
            disabled={awaitingApproval || revealApproval}
            onClick={() => setReviewExpanded((open) => !open)}
          >
            <span aria-hidden="true">{reviewOpen ? '▾' : '▸'}</span>{' '}
            {awaitingApproval
              ? 'Review'
              : approvals.length > 1
                ? `${approvals.length} reviews`
                : firstReview?.kind === 'resolved' && firstReview.decision === 'allow'
                  ? 'Allowed'
                  : 'Denied'}
          </button>
        )}
        <span className="tool-dur mono">
          {completion?.duration_ms != null ? fmtDuration(completion.duration_ms) : ''}
        </span>
      </div>
      {!!approvals?.length && (
        <div id={reviewId} className="tool-review" hidden={!reviewOpen}>
          {reviewOpen &&
            approvals.map((approval) =>
              approval.kind === 'pending' ? (
                <ApprovalCard
                  key={`human:${approval.payload.approval_id}`}
                  approval={approval}
                  diff={approval === firstPendingReview ? diffText : undefined}
                  onResolve={onResolveApproval}
                />
              ) : (
                <ApprovalReceipt
                  key={`${approval.reviewer || 'human'}:${approval.approvalId}`}
                  approval={approval}
                />
              ),
            )}
        </div>
      )}
      {completion && (completion.error_message || completion.error) && (
        <div className="tool-error">{completion.error_message || completion.error}</div>
      )}
      {(completion?.preview || command) && (
        <ToolOutput
          preview={commandPreview || completion?.preview || ''}
          getFullText={
            toolName === 'run_cmd'
              ? async () => {
                  const full = await getFullText()
                  return runCmdResult(full)?.text || full
                }
              : getFullText
          }
          commandOutput={command ? { text: command.text, truncated: command.truncated } : undefined}
          isRunCmd={toolName === 'run_cmd'}
          attachments={attachments}
        />
      )}
      {/* Render images from tool results: inline base64 first (synchronously
          available, no second authenticated request); the artifact path is used
          only when there are no inline images. An artifact is not necessarily an
          image (run_cmd's stdout artifact is text) — ArtifactBlock dispatches by
          media type. */}
      {mediaEl}
      {diffText && !awaitingApproval && <DiffView diffText={diffText} />}
    </div>
  )
})

// Tool output area: collapsed by default; expanding shows the bounded preview.
// For parsed run_cmd JSON, stdout/stderr are themselves bounded: copy the formatted
// preview, not a purportedly complete process output. Other tools retain full copy.
const ToolOutput = memo(function ToolOutput({
  preview,
  getFullText,
  commandOutput,
  isRunCmd = false,
  attachments = [],
}: {
  preview: string
  getFullText: () => Promise<string>
  commandOutput?: { text: string; truncated: boolean }
  isRunCmd?: boolean
  attachments?: { name: 'stdout' | 'stderr'; artifact: ArtifactRef }[]
}) {
  // 'Copying…' disables the button while the full-output fetch is in flight — a double
  // click previously kicked off two fetches; 'Copy failed' is clickable again so a flaky
  // request can be retried.
  const [label, setLabel] = useState<'Copy' | 'Copying…' | 'Copied' | 'Copy failed'>('Copy')
  const truncated = preview.endsWith('\n…')
  return (
    <details className="tool-output disclosure">
      <summary>
        <span className="tool-output-label">
          {`Output · ${commandOutput ? 'preview · ' : ''}${preview.length} chars${truncated || commandOutput?.truncated ? ' · truncated' : ''}`}
        </span>
        <button
          type="button"
          className="tool-copy"
          title={
            commandOutput
              ? 'Copy formatted stdout/stderr preview'
              : isRunCmd
                ? 'Copy tool output (stdout/stderr may be bounded)'
                : 'Copy full output'
          }
          onClick={async (e) => {
            e.preventDefault() // don't toggle the details disclosure
            e.stopPropagation()
            if (label === 'Copying…') return
            setLabel('Copying…')
            try {
              const text = commandOutput ? commandOutput.text : await getFullText()
              if (!(await copyText(text))) throw new Error('clipboard unavailable')
              setLabel('Copied')
            } catch {
              setLabel('Copy failed')
            }
            setTimeout(() => setLabel('Copy'), 1500)
          }}
        >
          {label === 'Copied' ? (
            <>
              <Icon name="check" /> Copied
            </>
          ) : label === 'Copy' && commandOutput ? (
            'Copy preview'
          ) : (
            label
          )}
        </button>
      </summary>
      <div className="tool-preview mono">{preview}</div>
      {attachments.map(({ name, artifact }) => (
        <RunCmdAttachment key={name} name={name} artifact={artifact} />
      ))}
    </details>
  )
})
