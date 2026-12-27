// Sidebar.tsx — workspace tree sidebar (docs/WORKSPACE_DESIGN.md §11.3).
// Top level: one collapsible folder node per workspace, with that workspace's
// sessions inside the group; session items keep sub-agent hierarchy indentation
// and hover actions (archive/delete).
// One-to-one with the old components/sidebar.js.

import { memo, useCallback, useEffect, useMemo, useRef, useState } from 'react'
import type { AppController } from '../app/controller'
import type { SessionSummary, Workspace } from '../protocol/types'
import { useStore } from '../store/store'
import { Icon } from '../lib/icons'
import { compactSessionDate, fullSessionTimestamp, shortId } from '../lib/format'
import { useRafScroll } from '../lib/rafScroll'
import { LoomBrand } from './ui/LoomMark'

const COLLAPSE_KEY = 'loom_ws_collapsed'

function loadCollapsed(): Set<string> {
  try {
    return new Set(JSON.parse(sessionStorage.getItem(COLLAPSE_KEY) || '[]') as string[])
  } catch {
    return new Set()
  }
}

function saveCollapsed(collapsed: Set<string>) {
  try {
    sessionStorage.setItem(COLLAPSE_KEY, JSON.stringify([...collapsed]))
  } catch {
    /* ignore */
  }
}

export const Sidebar = memo(function Sidebar({
  controller,
  revealWs,
}: {
  controller: AppController
  revealWs: { wsId: string; seq: number } | null
}) {
  const sessions = useStore(controller.store, (s) => s.sessions)
  const workspaces = useStore(controller.store, (s) => s.workspaces)
  const activeId = useStore(controller.store, (s) => s.sessionId)
  const showArchived = useStore(controller.store, (s) => s.showArchived)
  const mainView = useStore(controller.store, (s) => s.mainView)
  const sessionsLoading = useStore(controller.store, (s) => s.sessionsLoading)
  const [collapsed, setCollapsed] = useState<Set<string>>(loadCollapsed)
  const listRef = useRef<HTMLDivElement>(null)
  // First mount: make the most recently active workspace the visual focus
  // (expand it, collapse the other groups)
  const focusedOnce = useRef(false)

  // Relative times ("3m ago") drift with real time: tick once every 30s and pass nowMs to list items,
  // so timestamps on a long-lived page don't go stale. Memoized child components rely on this prop to sense refreshes.
  // Hidden tabs skip ticking entirely — a background window used to re-render the whole session tree
  // twice a minute forever; on visibility restoration we refresh immediately.
  const [nowMs, setNowMs] = useState(() => Date.now())
  useEffect(() => {
    let t: ReturnType<typeof setInterval> | null = null
    const stop = () => {
      if (t !== null) {
        clearInterval(t)
        t = null
      }
    }
    const start = () => {
      setNowMs(Date.now()) // snap after sleep/tab-switch instead of showing stale ages
      if (t === null) t = setInterval(() => setNowMs(Date.now()), 30_000)
    }
    const sync = () => (document.visibilityState === 'visible' ? start() : stop())
    sync()
    document.addEventListener('visibilitychange', sync)
    return () => {
      stop()
      document.removeEventListener('visibilitychange', sync)
    }
  }, [])

  // Stable reference: WorkspaceGroup's memo depends on onToggle staying unchanged (previously a new arrow function was
  // created per render — together with the byWs/ids rebuilt below, the memo of the entire session tree was fully defeated).
  const toggleCollapse = useCallback((wsId: string) => {
    setCollapsed((prev) => {
      const next = new Set(prev)
      if (next.has(wsId)) next.delete(wsId)
      else next.add(wsId)
      saveCollapsed(next)
      return next
    })
  }, [])

  // Startup focus: desktop starts a fresh page session every launch, so the
  // collapsed state is not carried over.
  useEffect(() => {
    if (focusedOnce.current || sessions.length === 0) return
    focusedOnce.current = true
    const wsId = controller.recentWorkspaceId()
    if (!wsId) return
    if (!workspaces.some((w) => w.id === wsId)) return
    setCollapsed(() => {
      const next = new Set(workspaces.filter((w) => w.id !== wsId).map((w) => w.id))
      saveCollapsed(next)
      return next
    })
  }, [sessions, workspaces, controller])

  // User-initiated session open: expand the containing group if collapsed and
  // scroll the item into view — an explicitly selected session must be visible.
  // Re-selecting after a polling refresh neither scrolls nor touches the
  // collapsed state (deliberately collapsing the group containing the current
  // session is a legitimate choice).
  const lastActiveRef = useRef<string | null>(null)
  useEffect(() => {
    if (!activeId || lastActiveRef.current === activeId) return
    lastActiveRef.current = activeId
    const sess = sessions.find((s) => s.id === activeId)
    const wsId = sess?.workspace_id || ''
    setCollapsed((prev) => {
      if (!prev.has(wsId)) return prev
      const next = new Set(prev)
      next.delete(wsId)
      saveCollapsed(next)
      return next
    })
    requestAnimationFrame(() => {
      listRef.current?.querySelector('.sess-item.is-active')?.scrollIntoView({ block: 'nearest' })
    })
  }, [activeId, sessions])

  // Breadcrumb reveal: expand the given workspace group and scroll it — plus the
  // current session inside it — into view
  const lastRevealSeq = useRef(0)
  useEffect(() => {
    if (!revealWs || revealWs.seq === lastRevealSeq.current) return
    lastRevealSeq.current = revealWs.seq
    setCollapsed((prev) => {
      if (!prev.has(revealWs.wsId)) return prev
      const next = new Set(prev)
      next.delete(revealWs.wsId)
      saveCollapsed(next)
      return next
    })
    requestAnimationFrame(() => {
      const node = listRef.current?.querySelector(
        `.ws-node[data-ws-id="${CSS.escape(revealWs.wsId)}"]`,
      )
      node?.scrollIntoView({ block: 'nearest' })
      listRef.current?.querySelector('.sess-item.is-active')?.scrollIntoView({ block: 'nearest' })
    })
  }, [revealWs])

  // Grouping: workspace_id ("" = default/legacy) → [sessions].
  // Workspace order: registered workspaces (newest first), then any that have
  // sessions but are not registered.
  // Memoized on the raw slices: any unrelated store emit (conn badge, polling,
  // busy flips) used to rebuild these containers and defeat the memoized
  // workspace/session subtrees below.
  const { byWs, ordered, ids } = useMemo(() => {
    const byWs = new Map<string, SessionSummary[]>()
    for (const s of sessions) {
      const k = s.workspace_id || ''
      if (!byWs.has(k)) byWs.set(k, [])
      byWs.get(k)!.push(s)
    }
    const ordered = workspaces.map((w) => w.id)
    for (const k of byWs.keys()) {
      if (!ordered.includes(k)) ordered.push(k)
    }
    const ids = new Set(sessions.map((s) => s.id))
    return { byWs, ordered, ids }
  }, [sessions, workspaces])

  // Hoisted out of JSX: an inline hook call inside the onScroll attribute
  // would be re-created per render (same hygiene issue fixed in ReasoningBlock).
  const onListScroll = useRafScroll<HTMLDivElement>((el) => {
    // Session-list waterfall: load the next page when scrolled near the bottom
    if (el.scrollHeight - el.scrollTop - el.clientHeight < 120) {
      void controller.loadMoreSessions()
    }
  })

  return (
    <>
      <div className="ws-bar">
        <span className="ws-bar-title">Workspaces</span>
        <button
          id="ws-add"
          className="icon-btn"
          title="Add workspace"
          onClick={() => controller.openDirPicker()}
        >
          <Icon name="folder-plus" />
        </button>
      </div>
      <div id="session-list" className="session-list" ref={listRef} onScroll={onListScroll}>
        {ordered.map((wsId) => {
          const ws = workspaces.find((w) => w.id === wsId)
          const wsSessions = byWs.get(wsId) || []
          // The archived view is read-only history: skip workspace groups with no
          // archived sessions.
          if (showArchived && wsSessions.length === 0) return null
          return (
            <WorkspaceGroup
              key={wsId || '$default'}
              wsId={wsId}
              ws={ws}
              sessions={wsSessions}
              allIds={ids}
              collapsed={collapsed.has(wsId)}
              activeId={activeId}
              archivedView={showArchived}
              onToggle={toggleCollapse}
              nowMs={nowMs}
              controller={controller}
            />
          )
        })}
        {sessionsLoading && (
          <div className="session-list-more" aria-hidden="true">
            <span className="spinner" /> Loading more sessions…
          </div>
        )}
      </div>
      <div className="sidebar-foot">
        <button
          id="toggle-archived"
          className={'foot-btn' + (showArchived ? ' is-active' : '')}
          title={showArchived ? 'Back to sessions' : 'View archived sessions'}
          onClick={() => controller.toggleArchivedView()}
        >
          {showArchived ? (
            <>
              <Icon name="arrow-left" /> Back
            </>
          ) : (
            'Archive'
          )}
        </button>
        <button
          id="open-compare"
          className={'foot-btn' + (mainView === 'compare' ? ' is-active' : '')}
          title="Compare traces: pick two sessions to compare side by side"
          onClick={() => controller.openCompare()}
        >
          <Icon name="layer-group" /> Compare
        </button>
        <span className="sidebar-foot-brand">
          <LoomBrand size={16} />
        </span>
      </div>
    </>
  )
})

const WorkspaceGroup = memo(function WorkspaceGroup({
  wsId,
  ws,
  sessions,
  allIds,
  collapsed,
  activeId,
  archivedView,
  onToggle,
  nowMs,
  controller,
}: {
  wsId: string
  ws?: Workspace
  sessions: SessionSummary[]
  allIds: Set<string>
  collapsed: boolean
  activeId: string | null
  archivedView: boolean
  onToggle: (wsId: string) => void
  nowMs: number
  controller: AppController
}) {
  // A non-empty wsId with no matching entity = the owning workspace was deleted.
  // Historical data from before cascading deletes shipped may leave such dangling
  // sessions; they still render under the read-only "deleted workspace" group.
  const name = ws ? ws.name : wsId ? 'Deleted workspace' : 'Default workspace'
  // Count of sessions awaiting approval in the group (the only distress signal
  // visible while collapsed) and the current-session membership flag.
  const attnCount = sessions.filter((s) => s.state === 'awaiting_approval').length
  const hasActive = sessions.some((s) => s.id === activeId)

  // In-group session hierarchy: sub-agent sessions render indented under their
  // parent; a session whose parent is not in the group renders at top level
  // (fallback for pagination boundaries).
  const orderedItems = useMemo(() => {
    const childrenOf = new Map<string, SessionSummary[]>()
    const tops: SessionSummary[] = []
    for (const s of sessions) {
      if (s.parent_session_id && allIds.has(s.parent_session_id)) {
        let arr = childrenOf.get(s.parent_session_id)
        if (!arr) childrenOf.set(s.parent_session_id, (arr = []))
        arr.push(s)
      } else {
        tops.push(s)
      }
    }
    const items: { s: SessionSummary; isChild: boolean }[] = []
    for (const s of tops) {
      items.push({ s, isChild: false })
      for (const c of childrenOf.get(s.id) || []) items.push({ s: c, isChild: true })
    }
    return items
  }, [sessions, allIds])

  return (
    <div className="ws-group">
      <div
        className={
          'ws-node' + (collapsed ? ' is-collapsed' : '') + (hasActive ? ' has-active' : '')
        }
        data-ws-id={wsId}
        role="button"
        tabIndex={0}
        aria-expanded={!collapsed}
        onClick={() => onToggle(wsId)}
        onKeyDown={(e) => {
          if (e.key === 'Enter' || e.key === ' ') {
            e.preventDefault()
            onToggle(wsId)
          }
        }}
      >
        <span className="ws-caret">
          <Icon name={collapsed ? 'caret-right' : 'caret-down'} />
        </span>
        {/* No folder icon: a whole column of same-color high-saturation icons is
            the main source of the "template look"; the caret already conveys the
            collapsed state */}
        <span className="ws-name" title={ws?.root_path || undefined}>
          {name}
        </span>
        <span className="ws-count">{String(sessions.length)}</span>
        {attnCount > 0 && (
          <span
            className="ws-attn"
            title={`${attnCount} session${attnCount === 1 ? '' : 's'} awaiting approval`}
          >
            {String(attnCount)}
          </span>
        )}
        {/* New/delete entries only show in the active view (the archived view is
            read-only history) */}
        {!archivedView && (
          <>
            <button
              type="button"
              className="ws-new"
              title="New session in this workspace"
              onClick={(e) => {
                e.stopPropagation()
                controller.onNewSession(wsId)
              }}
            >
              <Icon name="file-document-plus" />
            </button>
            {ws && (
              <button
                type="button"
                className="ws-del"
                title="Delete workspace (its sessions are deleted too; the on-disk directory is kept)"
                onClick={(e) => {
                  e.stopPropagation()
                  void controller.onDeleteWorkspace(wsId)
                }}
              >
                <Icon name="trash" />
              </button>
            )}
          </>
        )}
      </div>
      {!collapsed && (
        <div className="ws-sessions">
          {sessions.length === 0 ? (
            <div className="ws-empty">No sessions</div>
          ) : (
            orderedItems.map(({ s, isChild }) => (
              <SessionItem
                key={s.id}
                s={s}
                isChild={isChild}
                active={s.id === activeId}
                archivedView={archivedView}
                nowMs={nowMs}
                controller={controller}
              />
            ))
          )}
        </div>
      )}
    </div>
  )
})

const SessionItem = memo(function SessionItem({
  s,
  isChild,
  active,
  archivedView,
  nowMs,
  controller,
}: {
  s: SessionSummary
  isChild: boolean
  active: boolean
  archivedView: boolean
  nowMs: number
  controller: AppController
}) {
  const st = s.state || ''
  const showDot = st === 'awaiting_approval' || st === 'running' || st === 'cancelling'
  const dateSource = s.updated_at || s.created_at
  const fullTs = fullSessionTimestamp(dateSource)
  const titleParts = [s.title || shortId(s.id)]
  if (s.model_name) titleParts.push(s.model_name)
  if (fullTs) titleParts.push(fullTs)
  return (
    <button
      type="button"
      className={'sess-item' + (active ? ' is-active' : '') + (isChild ? ' is-child' : '')}
      data-id={s.id}
      title={titleParts.join(' · ')}
      onClick={() => controller.onSelectSession(s.id)}
    >
      {isChild && (
        <span className="child-mark" title="Subagent session">
          <Icon name="robot" />
        </span>
      )}
      {/* Live status dot: awaiting_approval gets an amber breathing light (needs
          attention the most), running/cancelling get green; other states show
          nothing, keeping the list quiet. */}
      {showDot && (
        <span
          className={'st-dot ' + (st === 'awaiting_approval' ? 'is-attn' : 'is-run')}
          title={st === 'awaiting_approval' ? 'Awaiting approval' : 'Running'}
        />
      )}
      <span className="t">{s.title || shortId(s.id)}</span>
      <span className="rt" title={fullTs || undefined}>
        {compactSessionDate(dateSource, nowMs)}
      </span>
      {/* Hover actions: archive/unarchive + delete (take no resting width; they
          replace the timestamp on hover) */}
      <span className="acts">
        <button
          type="button"
          className="act"
          title={archivedView ? 'Unarchive' : 'Archive'}
          onClick={(e) => {
            e.stopPropagation()
            void controller.onSessionAction(s.id, archivedView ? 'unarchive' : 'archive')
          }}
        >
          <Icon name={archivedView ? 'rotate-left' : 'box-archive'} />
        </button>
        <button
          type="button"
          className="act act-del"
          title="Delete session"
          onClick={(e) => {
            e.stopPropagation()
            void controller.onSessionAction(s.id, 'delete')
          }}
        >
          <Icon name="trash" />
        </button>
      </span>
    </button>
  )
})
