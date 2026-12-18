// cards.tsx — approval card and question card (correspond to the old blocks.js approvalCard/questionCard).

import { memo, useState } from 'react'
import type { ResolvedApproval, ToolApproval } from '../../app/transcript'
import type { ApprovalDecision, QuestionPayload } from '../../protocol/events'
import { Icon } from '../../lib/icons'
import { DiffView } from './DiffView'

// --- approval review (inside the tool, or a fallback for an unmatched waiter) ---

export const ApprovalCard = memo(function ApprovalCard({
  approval: { payload, resolving },
  diff,
  onResolve,
}: {
  approval: Extract<ToolApproval, { kind: 'pending' }>
  diff?: string
  onResolve?: (approvalId: string, decision: ApprovalDecision) => void
}) {
  const disabled = resolving || !payload.call_id || payload.args_hash === undefined
  return (
    <div className="card-approval">
      <div className="card-title">
        <span className="card-title-label">
          <Icon name="circle-question" /> Approval required
        </span>
        <span className="risk">{'R' + (payload.risk ?? '?')}</span>
        <span className="mono">{payload.tool_name || ''}</span>
      </div>
      {payload.description && <div className="desc">{payload.description}</div>}
      {/* Consequence row: what this operation "will do" (the derived effect), not the command text itself */}
      {payload.consequence && <div className="consequence">{payload.consequence}</div>}
      {/* Why row: why this call needs a human decision, if not already covered by the consequence. */}
      {payload.ask_reason && !(payload.consequence || '').includes(payload.ask_reason) && (
        <div className="why">
          <Icon name="circle-question" /> {payload.ask_reason}
        </div>
      )}
      {/* Show cmd only when target differs from description, avoiding rendering the same text twice */}
      {payload.target && payload.target !== payload.description && (
        <div className="cmd">
          <code>{payload.target}</code>
        </div>
      )}
      {diff && <DiffView diffText={diff} />}
      {onResolve && (
        <div className="actions">
          <button
            type="button"
            className="btn btn-primary"
            disabled={disabled}
            onClick={() => onResolve(payload.approval_id, 'allow')}
          >
            Allow once
          </button>
          <button
            type="button"
            className="btn btn-danger"
            disabled={disabled}
            onClick={() => onResolve(payload.approval_id, 'deny')}
          >
            Deny
          </button>
        </div>
      )}
    </div>
  )
})

export function ApprovalReceipt({ approval }: { approval: ResolvedApproval }) {
  const { decision, actor, reviewer, reason } = approval
  const allowed = decision === 'allow'
  const reviewerLabel =
    reviewer === 'auto_review' ? 'auto review' : reviewer === 'human' ? 'human review' : undefined
  const attribution = [actor, actor !== reviewerLabel ? reviewerLabel : undefined]
    .filter(Boolean)
    .join(' · ')
  return (
    <div className="resolved">
      <span className={allowed ? 'ok' : 'no'}>
        <Icon name={allowed ? 'check' : 'xmark'} />
      </span>
      <span className="resolved-copy">
        <b>{allowed ? 'Allowed' : 'Denied'}</b>
        {attribution && ` · ${attribution}`}
        {reason && <span className="resolved-reason">{reason}</span>}
      </span>
    </div>
  )
}

// --- question card ---

export const QuestionCard = memo(function QuestionCard({
  payload,
  resolving,
  onAnswer,
}: {
  payload: QuestionPayload
  resolving?: boolean
  onAnswer: (answer: { selected: string[]; custom_text: string; skipped: boolean }) => void
}) {
  // On snapshot rebuild the payload is PendingRequest.Question (wrapped in a question field)
  const q = (payload as { question?: QuestionPayload }).question || payload
  const inputType = q.allow_multiple ? 'checkbox' : 'radio'
  const [name] = useState(() => 'q_' + Math.random().toString(36).slice(2, 8))
  const [custom, setCustom] = useState('')
  // Controlled selection state: previously read the DOM directly via querySelectorAll(':checked'); when the component is
  // reused by React / the payload changes / resolving toggles a re-render, the DOM's checked state can
  // drift from the component's intent. Unified into state.
  const [selected, setSelected] = useState<string[]>([])
  const toggle = (label: string) =>
    q.allow_multiple
      ? setSelected((prev) =>
          prev.includes(label) ? prev.filter((x) => x !== label) : [...prev, label],
        )
      : setSelected([label])

  return (
    <div className="block card-question">
      <div className="card-title">
        <span>? Loom asks</span>
        {q.allow_multiple && <span className="multi">(multi-select)</span>}
      </div>
      <div className="q-text">{q.text || ''}</div>
      {(q.options || []).map((opt) => (
        <label className="opt" key={opt.label}>
          <input
            type={inputType}
            name={name}
            value={opt.label}
            checked={selected.includes(opt.label)}
            onChange={() => toggle(opt.label)}
            disabled={resolving}
          />
          <span>
            {opt.label}
            {opt.description && <span className="desc">{' — ' + opt.description}</span>}
          </span>
        </label>
      ))}
      <input
        type="text"
        placeholder="Custom answer… (optional)"
        value={custom}
        disabled={resolving}
        onChange={(e) => setCustom(e.target.value)}
      />
      <div className="actions">
        <button
          type="button"
          className="btn btn-primary"
          disabled={resolving}
          onClick={() => onAnswer({ selected, custom_text: custom.trim(), skipped: false })}
        >
          Submit
        </button>
        <button
          type="button"
          className="btn btn-secondary"
          disabled={resolving}
          onClick={() => onAnswer({ selected: [], custom_text: '', skipped: true })}
        >
          Skip
        </button>
      </div>
    </div>
  )
})
