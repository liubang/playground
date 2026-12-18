// controller.ts — framework-agnostic app controller: boot orchestration, session
// lifecycle, batched SSE event dispatch, connection health, model/reasoning
// switching, workspace management, sharing, feedback.
// Logic mirrors the legacy static/js/main.js; all DOM manipulation is replaced by
// AppState projection, rendered by the subscribing React view layer.

import { createApi, ApiError, type Api } from '../protocol/api'
import { EventStream, type ConnState } from '../protocol/sse'
import type { RuntimeEvent, Plan, SessionState, TokenUsage } from '../protocol/events'
import type {
  ApprovalMode,
  ContextWindow,
  ModelEntry,
  SessionApprovalMode,
  SessionSummary,
  Snapshot,
  Workspace,
} from '../protocol/types'
import { Store } from '../store/store'
import { TranscriptController } from './transcript'
import type { ArtifactEntry } from '../components/blocks/context'
import { randomId, shortId, copyText } from '../lib/format'
import { toast } from '../components/ui/Toast'
import { confirmDialog } from '../components/ui/Confirm'

export const TOKEN_KEY = 'loom_token'
// Theme is persisted in localStorage (consistent across tabs, retained across
// browser relaunches); early versions used sessionStorage — initTheme carries a
// one-shot migration. The inline script in the index.html head presets data-theme before the first frame; its key name/values must stay in sync here.
const THEME_KEY = 'loom_theme'
const SIDEBAR_KEY = 'loom_sidebar_collapsed'
const RIGHT_PANEL_KEY = 'loom_right_panel'
const RIGHT_PANEL_TAB_KEY = 'loom_right_panel_tab'
const RIGHT_PANEL_W_KEY = 'loom_right_panel_width'
// Panel width bounds (px): below MIN the tree collapses unreadably; above MAX
// the chat column starves. DEFAULT matches the CSS fallback in tokens/base.
export const RIGHT_PANEL_DEFAULT_W = 360
export const RIGHT_PANEL_MIN_W = 260
export const RIGHT_PANEL_MAX_W = 760
// Local feedback vote state: key carries session+run, value is "up"/"down".
// For UI restore only; Langfuse is the source of truth (score id is idempotent,
// re-voting overwrites instead of duplicating).
const fbKey = (sessionId: string, runId: string) => `loom_fb_${sessionId}_${runId}`

const SESSION_PAGE_SIZE = 30
// Batched SSE event rendering: catch-up after reconnect delivers events in
// bursts (hundreds to thousands); handling each synchronously would chain the
// main thread into multi-second long tasks. Queue + rAF batching, at most
// EVENTS_PER_FRAME per frame: yields the main thread between frames, keeps
// catch-up progress visible and the UI responsive.
const EVENTS_PER_FRAME = 120
// Reconnect badge debounce: delay 400ms before showing connecting/reconnecting
// after leaving live — transient drops that recover within the delay never
// disturb the visuals.
const CONN_BADGE_DELAY_MS = 400
// Disconnect escalation: raise a banner once consecutive failures hit the
// threshold (backoff sequence ~15s+) or the connection enters the dead state.
const CONN_WARN_ATTEMPTS = 5

export interface BannerState {
  text: string
  draining: boolean
}

export interface StopTarget {
  sessionId: string
  turnId: string // empty only for a confirmed legacy session
}

function canControlTurn(s: AppState): boolean {
  return !s.sessionLoading && !s.archived && !s.readOnly && s.connState !== 'draining'
}

export function captureStopTarget(s: AppState): StopTarget | null {
  if (!s.sessionId || !canControlTurn(s) || !s.busy || s.sessionState === 'cancelling') return null
  if (!s.turnId && s.turnProtocol !== 'legacy') return null
  return { sessionId: s.sessionId, turnId: s.turnId }
}

export function captureQueueClearTarget(s: AppState, hasQueuedPrompts: boolean): StopTarget | null {
  if (!s.sessionId || !canControlTurn(s) || !s.turnId) return null
  if (!s.busy && !(s.sessionState === 'idle' && hasQueuedPrompts)) return null
  return { sessionId: s.sessionId, turnId: s.turnId }
}

export interface AppState {
  // boot: initial / auth check in progress (render nothing, so a valid-token
  // reload doesn't flash the gate)
  view: 'boot' | 'gate' | 'app'
  gateError: string
  gateLocked: boolean // desktop 401: in-process credential lost; only recourse is restart
  theme: 'dark' | 'light'
  sidebarCollapsed: boolean
  sessionId: string | null
  sessionState: SessionState | ''
  busy: boolean
  turnId: string
  turnProtocol: 'unknown' | 'legacy' | 'versioned'
  connState: ConnState | ''
  connDetail?: string
  sessionsLoading: boolean // sidebar infinite-scroll loading indicator
  banner: BannerState | null
  sessions: SessionSummary[]
  showArchived: boolean
  sessionLoading: boolean // openSession's snapshot fetch in flight (drives the skeleton/loading state)
  workspaces: Workspace[]
  noWorkspace: boolean // zero-workspace onboarding state
  landingHint: string // landing page copy
  landingShowAddWs: boolean
  landingVisible: boolean
  models: ModelEntry[]
  defaultModelRef: string
  curModelRef: string
  curReasoning: string
  reasoningOverridden: boolean
  readOnly: boolean
  readOnlyLabel: string
  readOnlyTitle: string
  archived: boolean
  usage?: TokenUsage
  turnCount: number
  window: ContextWindow | null
  occupancy: number
  plan: Plan | null
  version: string
  settingsOpen: boolean
  dirPickerOpen: boolean
  imagesEnabled: boolean
  imagesDisabledReason: string
  hdrWorkspace: string // header breadcrumb: workspace name of the current session
  hdrWorkspaceTitle: string
  // Main-area view: session tabs (chat / trace list / maze) plus the
  // two-session compare page (sidebar compare entry).
  mainView: 'chat' | 'trace' | 'maze' | 'compare'
  // Right workspace panel (changes / file tree): collapse preference is
  // persisted; gitStamp is the changes-list invalidation signal — bumped on
  // tool.completed / turn.finished, prompting the panel to refetch git status.
  rightPanelOpen: boolean
  rightPanelTab: 'changes' | 'files'
  gitStamp: number
  // Panel geometry (persisted; null = follow the CSS default so the mid-range
  // breakpoint still applies) and the cross-view "reveal this file" request:
  // transcript path clicks bump seq, the Files tab consumes it.
  rightPanelWidth: number | null
  panelRequest: { path: string; seq: number } | null
  sessionApprovalMode: SessionApprovalMode | null
  approvalModePending: boolean
  approvalModeError: string
}

function initialState(): AppState {
  return {
    view: 'boot',
    gateError: '',
    gateLocked: false,
    theme: 'dark',
    sidebarCollapsed: false,
    sessionId: null,
    sessionState: '',
    busy: false,
    turnId: '',
    turnProtocol: 'unknown',
    connState: '',
    sessionsLoading: false,
    connDetail: undefined,
    banner: null,
    sessions: [],
    showArchived: false,
    sessionLoading: false,
    workspaces: [],
    noWorkspace: false,
    landingHint: 'No session selected — create one, or pick from the list on the left.',
    landingShowAddWs: false,
    landingVisible: true,
    models: [],
    defaultModelRef: '',
    curModelRef: '',
    curReasoning: '',
    reasoningOverridden: false,
    readOnly: false,
    readOnlyLabel: '',
    readOnlyTitle: '',
    archived: false,
    usage: undefined,
    turnCount: 0,
    window: null,
    occupancy: 0,
    plan: null,
    version: '',
    settingsOpen: false,
    dirPickerOpen: false,
    imagesEnabled: true,
    imagesDisabledReason: '',
    hdrWorkspace: '',
    hdrWorkspaceTitle: '',
    mainView: 'chat',
    rightPanelOpen: false,
    rightPanelTab: 'changes',
    gitStamp: 0,
    rightPanelWidth: null,
    panelRequest: null,
    sessionApprovalMode: null,
    approvalModePending: false,
    approvalModeError: '',
  }
}

export class AppController {
  readonly store = new Store<AppState>(initialState())
  readonly transcript: TranscriptController
  readonly api: Api
  readonly stream: EventStream
  // View-layer scroll container (for preserving scroll position on resync),
  // attached by TranscriptView
  readonly scrollerRef: { el: HTMLDivElement | null } = { el: null }
  // TraceView's scroller; maze nodes locate their step here.
  readonly traceScrollerRef: { el: HTMLDivElement | null } = { el: null }

  token: string
  readonly isDesktopShell: boolean
  private sessCursor = ''
  private sessLoading = false
  private sessSig = ''
  private lastSubmit: { fp: string; key: string } | null = null // idempotent resend
  private eventQueue: RuntimeEvent[] = []
  private eventFlushScheduled = false
  private sessionLoad = 0 // invalidates older snapshots, even after switching away and back
  private approvalModeRead = 0
  // A write can outlive its view. Don't read or start another change for the
  // same session until it settles, including when switching away and back.
  private approvalModeChanges = new Set<string>()
  private queueRecoveryRevision = 0 // minimum revision a recovery snapshot must cover
  private snapshotAfterCommand = false // a snapshot already in flight may predate the command
  // Event watermark: snapshot's event_seq is the server-side projection
  // watermark; effects of events with seq ≤ it are already in the snapshot.
  // Late frames arriving after reattach are necessarily ≤ the watermark — drop
  // them to avoid double-rendering on the rebuilt transcript (source of the
  // duplicate-output-per-command bug).
  private eventFloor = 0
  private connBadgeTimer: ReturnType<typeof setTimeout> | null = null
  private connPending: { state: ConnState; detail?: string } | null = null
  private connShownState: ConnState | '' = ''
  private drainPoll: ReturnType<typeof setInterval> | null = null
  // Composer drafts are per-session: stash the current input before switching
  // away, restore on switch back.
  private composerDrafts = new Map<string, string>()
  // Content-addressed artifact cache (blob URLs); LRU-bounded so image-heavy
  // sessions don't accumulate unbounded blob URLs. Map preserves insertion
  // order: get() re-inserts to mark recent use; evict oldest on overflow.
  // Resolved entries live here; in-flight requests live in artifactInflight
  // so a concurrent second caller .await's the same fetch instead of stampeding.
  private artifactURLCache = new Map<string, ArtifactEntry>()
  private artifactInflight = new Map<string, Promise<ArtifactEntry>>()
  private static ARTIFACT_CACHE_MAX = 50
  // Current composer draft text (written back by the controlled view component,
  // for draft stashing)
  composerText = ''
  onComposerRestore: ((text: string) => void) | null = null

  constructor() {
    this.token = sessionStorage.getItem(TOKEN_KEY) || ''
    // Desktop shell bootstrap (docs/DESKTOP_DESIGN.md §4.2): the embedded token
    // arrives via <meta name="loom-token"> or the URL fragment; the native
    // message bridge exists only in the desktop webview and still identifies
    // the desktop shell after a page reload.
    const embeddedToken =
      document.querySelector('meta[name="loom-token"]')?.getAttribute('content') ||
      '' ||
      new URLSearchParams(location.hash.slice(1)).get('token') ||
      ''
    const wailsDrag = (
      window as unknown as { webkit?: { messageHandlers?: { external?: unknown } } }
    ).webkit?.messageHandlers?.external
    this.isDesktopShell = embeddedToken !== '' || !!wailsDrag
    if (embeddedToken) {
      sessionStorage.setItem(TOKEN_KEY, embeddedToken)
      this.token = embeddedToken
      if (location.hash) history.replaceState(null, '', location.pathname)
    }

    this.api = createApi({
      getToken: () => this.token,
      onUnauthorized: () => this.onUnauthorized(),
    })
    this.transcript = new TranscriptController({
      resolveApproval: (payload, decision) => {
        const { sessionId, archived, readOnly, sessionLoading } = this.store.get()
        if (archived || readOnly || sessionLoading) throw new Error('Session is not writable')
        const { approval_id, call_id, args_hash } = payload
        if (!sessionId || !approval_id || !call_id || args_hash === undefined) {
          throw new Error('Missing approval binding')
        }
        return this.api.resolveApproval(sessionId, approval_id, {
          callId: call_id,
          argsHash: args_hash,
          decision,
        })
      },
      answerQuestion: (questionId, answer) =>
        this.api.answerQuestion(this.store.get().sessionId || '', questionId, answer),
      // Feedback vote: write localStorage only on success (in-block selection
      // state is maintained by the view); when tracing is off / the run has no
      // trace the backend returns an error code — rethrow so the block rolls back.
      sendFeedback: async (runId, value) => {
        const sid = this.store.get().sessionId || ''
        await this.api.submitFeedback(sid, runId, value)
        try {
          localStorage.setItem(fbKey(sid, runId), value === 1 ? 'up' : 'down')
        } catch {
          /* private mode etc.: ignore */
        }
      },
      getFeedback: (runId) => {
        try {
          return localStorage.getItem(fbKey(this.store.get().sessionId || '', runId)) || ''
        } catch {
          return ''
        }
      },
      // Per-turn revert: restores the run's before-content server-side; the
      // git panel must refetch afterwards (restored files still show as
      // modified — against the pre-turn content, not HEAD)
      revertRun: async (runId) => {
        const outcome = await this.api.revertRun(this.store.get().sessionId || '', runId)
        this.bumpGitStamp()
        return outcome
      },
      // Per-turn review projection (git-free; the turn-summary block's
      // +/− stats and inline diffs). Cached/invalidated in TranscriptController.
      runChanges: async (runId) => {
        const response = await this.api.runChanges(this.store.get().sessionId || '', runId)
        return response.entries || []
      },
      onQueueGap: (revision) => {
        this.queueRecoveryRevision = Math.max(this.queueRecoveryRevision, revision)
        void this.resync('queue_revision_gap')
      },
      // Approval/question/feedback failures: error toasts stay sticky, leaving time to read and copy
      onError: (e) => toast(e.message, false, true),
    })
    this.stream = new EventStream({
      getToken: () => this.token,
      onEvent: (evt) => this.onRuntimeEvent(evt),
      onResync: (reason) => void this.resync(reason),
      onDraining: () => {
        this.setConn('draining')
        this.store.set({
          banner: { text: "Server restarting — will reconnect once it's back…", draining: true },
        })
        this.startDrainRecovery()
      },
      onConn: (state, detail, attempt) => {
        this.setConn(state, detail)
        this.connHealth(state, detail, attempt)
      },
      onAuthError: () => this.onUnauthorized(),
    })
  }

  // ---------- theme / sidebar collapse ----------

  initTheme() {
    // Dark by default (user preference); light only when explicitly stored.
    // One-shot migration: legacy copies lived in sessionStorage.
    let saved = ''
    try {
      saved = localStorage.getItem(THEME_KEY) || ''
      if (!saved) {
        const legacy = sessionStorage.getItem(THEME_KEY)
        if (legacy) {
          localStorage.setItem(THEME_KEY, legacy)
          sessionStorage.removeItem(THEME_KEY)
          saved = legacy
        }
      }
    } catch {
      /* private mode etc.: default theme */
    }
    const dark = saved !== 'light'
    document.documentElement.dataset.theme = dark ? 'dark' : 'light'
    this.store.set({ theme: dark ? 'dark' : 'light' })
  }

  toggleTheme() {
    const nowDark = document.documentElement.dataset.theme === 'dark'
    const next = nowDark ? 'light' : 'dark'
    document.documentElement.dataset.theme = next
    try {
      localStorage.setItem(THEME_KEY, next)
    } catch {
      /* private mode: in-memory theme still applies */
    }
    this.store.set({ theme: next as 'dark' | 'light' })
  }

  initSidebarToggle() {
    // Narrow screens (drawer mode) default to collapsed; desktop reads the
    // persisted preference
    const stored = localStorage.getItem(SIDEBAR_KEY)
    const collapsed =
      stored === '1' || (stored === null && window.matchMedia('(max-width: 767px)').matches)
    this.store.set({ sidebarCollapsed: collapsed })
  }

  toggleSidebar() {
    const now = !this.store.get().sidebarCollapsed
    this.store.set({ sidebarCollapsed: now })
    localStorage.setItem(SIDEBAR_KEY, now ? '1' : '0')
  }

  // In narrow-screen drawer mode, auto-collapse the drawer after picking a
  // session (does not touch the persisted preference)
  private collapseSidebarIfNarrow() {
    if (window.matchMedia('(max-width: 767px)').matches) {
      this.store.set({ sidebarCollapsed: true })
    }
  }

  // Narrow-screen drawer: collapse on backdrop tap (does not touch the
  // persisted preference; independent of desktop collapse)
  dismissSidebarDrawer() {
    this.store.set({ sidebarCollapsed: true })
  }

  expandSidebar() {
    this.store.set({ sidebarCollapsed: false })
  }

  // ---------- right workspace panel ----------

  initRightPanel() {
    // Collapsed by default; force-collapsed on narrow screens (drawer mode is
    // too cramped)
    const open =
      localStorage.getItem(RIGHT_PANEL_KEY) === '1' &&
      !window.matchMedia('(max-width: 767px)').matches
    const tab = localStorage.getItem(RIGHT_PANEL_TAB_KEY) === 'files' ? 'files' : 'changes'
    this.store.set({
      rightPanelOpen: open,
      rightPanelTab: tab,
      rightPanelWidth: this.loadPanelWidth(),
    })
  }

  private loadPanelWidth(): number | null {
    const raw = parseInt(localStorage.getItem(RIGHT_PANEL_W_KEY) || '', 10)
    if (!Number.isFinite(raw)) return null
    return Math.min(RIGHT_PANEL_MAX_W, Math.max(RIGHT_PANEL_MIN_W, raw))
  }

  toggleRightPanel() {
    const now = !this.store.get().rightPanelOpen
    this.store.set({ rightPanelOpen: now })
    localStorage.setItem(RIGHT_PANEL_KEY, now ? '1' : '0')
  }

  setRightPanelWidth(px: number) {
    const w = Math.min(RIGHT_PANEL_MAX_W, Math.max(RIGHT_PANEL_MIN_W, Math.round(px)))
    if (w === this.store.get().rightPanelWidth) return
    this.store.set({ rightPanelWidth: w })
    localStorage.setItem(RIGHT_PANEL_W_KEY, String(w))
  }

  // resetRightPanelWidth drops the explicit width, handing control back to CSS
  // (and the responsive breakpoints).
  resetRightPanelWidth() {
    localStorage.removeItem(RIGHT_PANEL_W_KEY)
    this.store.set({ rightPanelWidth: null })
  }

  setRightPanelTab(tab: 'changes' | 'files') {
    this.store.set({ rightPanelTab: tab })
    localStorage.setItem(RIGHT_PANEL_TAB_KEY, tab)
  }

  // revealFileInPanel is the transcript → file-tree bridge: a path rendered in a
  // tool block (or elsewhere) opens the Files tab focused on that file. The path
  // may be absolute (strip the workspace root) or already workspace-relative.
  //
  // An arrow property (not a method) on purpose: App hands this function
  // straight to BlocksIO for tool-block clicks, so it travels unbound — as a
  // prototype method `this` would be undefined there.
  revealFileInPanel = (path: string) => {
    const rel = this.relativizeToWorkspace(path)
    if (!rel) return
    if (this.store.get().rightPanelTab !== 'files') this.setRightPanelTab('files')
    if (!this.store.get().rightPanelOpen) this.toggleRightPanel()
    const seq = (this.store.get().panelRequest?.seq || 0) + 1
    this.store.set({ panelRequest: { path: rel, seq } })
  }

  // relativizeToWorkspace maps an agent-reported path onto a workspace-relative
  // one; returns '' when the path is absolute but outside the workspace (then
  // there is nothing to reveal).
  private relativizeToWorkspace(p: string): string {
    let s = (p || '').trim().replace(/^\.\//, '')
    if (!s) return ''
    const ws = this.store.get().workspaces.find((w) => w.id === this.currentWorkspaceId())
    const root = (ws?.root_path || '').replace(/\/+$/, '')
    if (root && (s === root || s.startsWith(root + '/'))) {
      s = s.slice(root.length)
    } else if (s.startsWith('/')) {
      return ''
    }
    return s.replace(/^\/+/, '')
  }

  // Changes-list invalidation signal: git is the source of truth; transcript
  // events only trigger refetches. Trailing-edge debounce — a long agent turn
  // completes dozens of tools, and each completion would otherwise spawn a git
  // status round (several git subprocesses server-side) plus tree refetches.
  private gitStampTimer: ReturnType<typeof setTimeout> | null = null

  private bumpGitStamp() {
    if (this.gitStampTimer) clearTimeout(this.gitStampTimer)
    this.gitStampTimer = setTimeout(() => {
      this.gitStampTimer = null
      this.store.set({ gitStamp: this.store.get().gitStamp + 1 })
    }, 500)
  }

  // Workspace bound to the right panel: the current session's workspace,
  // falling back to the default workspace when no session is open.
  currentWorkspaceId(): string {
    const s = this.store.get()
    const sess = s.sessions.find((x) => x.id === s.sessionId)
    if (sess && sess.workspace_id) return sess.workspace_id
    const def = s.workspaces.find((w) => w.is_default) || s.workspaces[0]
    return def ? def.id : ''
  }

  // ---------- session permissions ----------

  private isCurrentApprovalSession(sessionId: string, load: number) {
    const s = this.store.get()
    return (
      this.sessionLoad === load &&
      s.view === 'app' &&
      s.sessionId === sessionId &&
      !s.sessionLoading &&
      !s.archived &&
      !s.readOnly
    )
  }

  async refreshApprovalMode() {
    const { sessionId } = this.store.get()
    const load = this.sessionLoad
    if (
      !sessionId ||
      !this.isCurrentApprovalSession(sessionId, load) ||
      this.approvalModeChanges.has(sessionId)
    )
      return
    const read = ++this.approvalModeRead
    const isCurrent = () =>
      this.approvalModeRead === read && this.isCurrentApprovalSession(sessionId, load)
    this.store.set({ approvalModeError: '' })
    try {
      const result = await this.api.getSessionApprovalMode(sessionId)
      if (isCurrent()) this.store.set({ sessionApprovalMode: result })
    } catch (e) {
      if (isCurrent() && (e as ApiError).status !== 401) {
        this.store.set({ sessionApprovalMode: null, approvalModeError: (e as Error).message })
      }
    }
  }

  async pickApprovalMode(
    sessionId: string,
    mode: ApprovalMode,
    confirmFullAccess?: (sessionName: string) => Promise<boolean>,
  ) {
    const load = this.sessionLoad
    const isCurrent = () => this.isCurrentApprovalSession(sessionId, load)
    const s = this.store.get()
    if (
      !isCurrent() ||
      s.sessionState !== 'idle' ||
      s.connState === 'draining' ||
      !s.sessionApprovalMode ||
      s.sessionApprovalMode.mode === mode ||
      this.approvalModeChanges.has(sessionId)
    )
      return
    if (
      mode === 'full-access' &&
      (!s.sessionApprovalMode.full_access_allowed || !confirmFullAccess)
    ) {
      return
    }

    // Invalidate even same-session GETs started before this change.
    this.approvalModeRead++
    this.approvalModeChanges.add(sessionId)
    this.store.set({ approvalModePending: true })
    let refresh = true
    try {
      if (mode === 'full-access') {
        const name = s.sessions.find((item) => item.id === sessionId)?.title || shortId(sessionId)
        const confirmed = await confirmFullAccess?.(name)
        const current = this.store.get()
        if (
          !confirmed ||
          !isCurrent() ||
          current.sessionState !== 'idle' ||
          current.connState === 'draining' ||
          !current.sessionApprovalMode?.full_access_allowed
        )
          return
      }
      const result = await this.api.setSessionApprovalMode(sessionId, mode, mode === 'full-access')
      if (!isCurrent()) return
      refresh = false
      this.store.set({ sessionApprovalMode: result })
      if (result.mode !== mode) {
        toast('The server did not switch to the requested permission mode', false, true)
      }
    } catch (e) {
      if (isCurrent() && (e as ApiError).status !== 401) {
        // A lost response may follow a committed change. Don't send under an
        // unverified mode while waiting for a fresh read.
        this.store.set({ sessionApprovalMode: null })
        toast('Failed to change session permissions: ' + (e as Error).message, false, true)
      }
    } finally {
      this.approvalModeChanges.delete(sessionId)
      if (this.store.get().sessionId === sessionId) {
        this.store.set({ approvalModePending: false })
        // Re-read after rejection or reopening; the old view's response
        // must never be projected into a new view.
        if (refresh) void this.refreshApprovalMode()
      }
    }
  }

  // ---------- gate / boot ----------

  private showGate(err?: string) {
    this.stream.detach()
    this.store.set({ view: 'gate', gateError: err || '' })
  }

  private onUnauthorized() {
    sessionStorage.removeItem(TOKEN_KEY)
    this.token = ''
    if (this.isDesktopShell) {
      // The desktop token is an in-process random value; the user has no
      // credential to paste. A 401 means abnormal process state — the only
      // recourse is restarting the app (docs/DESKTOP_DESIGN.md §4.2).
      this.store.set({
        view: 'gate',
        gateError: 'Desktop auth state lost — please restart the app',
        gateLocked: true,
      })
      return
    }
    this.showGate('Token invalid or expired — paste the current serve token')
  }

  submitGateToken(token: string) {
    if (!token) return
    this.token = token
    sessionStorage.setItem(TOKEN_KEY, token)
    void this.enter()
  }

  async boot() {
    this.initTheme()
    this.initSidebarToggle()
    this.initRightPanel()
    // Proactively probe and reconnect when the page becomes visible again /
    // restores from BFCache / the network recovers: watchdog timers are
    // suspended with the page (App Nap / window occlusion), so without poking
    // we'd never notice the drop.
    document.addEventListener('visibilitychange', () => {
      if (!document.hidden) this.ensureSessionLive()
    })
    window.addEventListener('pageshow', this.ensureSessionLive)
    // Also refresh the session list when the window regains focus: other
    // sessions' approval/run state may have changed in the background; this
    // active refresh covers the gap between polls.
    window.addEventListener('focus', () => {
      this.ensureSessionLive()
      void this.refreshSessions()
      void this.refreshApprovalMode()
    })
    window.addEventListener('online', this.ensureSessionLive)
    // Sidebar polling (while page is visible, 15s). The event stream itself drives
    // refreshSessions on state changes, and window focus/visibility restores trigger
    // one above — the interval is only a backstop for missed events, so 5s of churn
    // (a full sessions query + signature diff every 5s forever) bought nothing.
    setInterval(() => {
      if (document.visibilityState === 'visible' && this.store.get().view === 'app') {
        void this.refreshSessions()
      }
    }, 15_000)

    if (!this.token) {
      this.showGate()
    } else {
      await this.enter()
    }
  }

  private async enter() {
    try {
      const meta = await this.api.metaVersion()
      this.store.set({ version: meta.version || '' })
      // Load the model catalog (picker data source; modalities ship with the
      // catalog and drive the attachment entry)
      await this.refreshModelCatalog()
      this.store.set({ view: 'app' })
      await this.loadWorkspaces()
      await this.refreshSessions()
      // First entry lands on the landing page: don't auto-open a session
      // (auto-restore would spin up the whole controller runtime, and with
      // multiple workspaces the "latest session" is rarely what the user wants)
      this.showLandingState()
    } catch (e) {
      if ((e as ApiError).status !== 401) this.showGate('connect failed: ' + (e as Error).message)
    }
  }

  // ---------- connection badge / banner ----------

  private renderConnBadge(state: ConnState | '', detail?: string) {
    this.connShownState = state
    this.store.set({ connState: state, connDetail: detail })
  }

  private setConn(state: ConnState, detail?: string) {
    const transient = state === 'connecting' || state === 'reconnecting'
    const showingTransient =
      this.connShownState === 'connecting' || this.connShownState === 'reconnecting'
    if (transient && !showingTransient) {
      this.connPending = { state, detail }
      if (!this.connBadgeTimer) {
        this.connBadgeTimer = setTimeout(() => {
          this.connBadgeTimer = null
          const p = this.connPending
          this.connPending = null
          if (p) this.renderConnBadge(p.state, p.detail)
        }, CONN_BADGE_DELAY_MS)
      }
      return
    }
    if (this.connBadgeTimer) {
      clearTimeout(this.connBadgeTimer)
      this.connBadgeTimer = null
      this.connPending = null
    }
    this.renderConnBadge(state, detail)
  }

  private connHealth(state: ConnState, detail?: string, attempt?: number) {
    if (state === 'live') {
      this.stopDrainRecovery()
      this.store.set({ banner: null })
      return
    }
    if (state === 'draining') return // onDraining already raised the banner
    if (state === 'dead') {
      this.showConnBanner(`Connection lost: ${detail || 'disconnected'}`)
    } else if (typeof attempt === 'number' && attempt >= CONN_WARN_ATTEMPTS) {
      this.showConnBanner('Connection lost; reconnecting…')
    }
  }

  // Drain self-healing: after a graceful shutdown the service usually returns
  // quickly as a new instance (desktop restart, rolling deploy). Slowly poll
  // the version endpoint; resync once reachable.
  private startDrainRecovery() {
    if (this.drainPoll) return
    this.drainPoll = setInterval(() => {
      void (async () => {
        try {
          await this.api.metaVersion()
          void this.resync('drain_recovered')
        } catch {
          /* still down: retry next tick */
        }
      })()
    }, 10_000)
  }

  private stopDrainRecovery() {
    if (this.drainPoll) {
      clearInterval(this.drainPoll)
      this.drainPoll = null
    }
  }

  private showConnBanner(text: string) {
    this.store.set({ banner: { text, draining: false } })
  }

  // ---------- session state ----------

  private setSessionState(state: SessionState | '', turnId = this.store.get().turnId) {
    const busy = state === 'running' || state === 'awaiting_approval' || state === 'cancelling'
    this.store.set({ sessionState: state, busy, turnId })
  }

  private noteVersionedTurnControl() {
    if (this.store.get().turnProtocol !== 'versioned') this.store.set({ turnProtocol: 'versioned' })
  }

  // Read-only mode has two sources: sub-agent sessions (snap.delegated) and
  // archived sessions.
  private updateComposerLock() {
    const s = this.store.get()
    const locked = s.readOnly || s.archived
    this.store.set({
      readOnlyLabel: s.readOnly
        ? 'Subagent session · read-only'
        : s.archived
          ? "Archived session · read-only (unarchive it from the sidebar's Archive view to continue)"
          : '',
    })
    void locked // readOnlyLabel === '' means unlocked (the view keys off this)
  }

  private setReadOnly(snap: Snapshot) {
    this.store.set({
      readOnly: !!snap.delegated,
      readOnlyTitle: snap.parent_session_id ? `parent: ${snap.parent_session_id}` : '',
    })
    this.updateComposerLock()
  }

  // setArchived toggles the archived read-only state of the current session.
  setArchived(archived: boolean) {
    this.store.set({ archived, sessionApprovalMode: null, approvalModeError: '' })
    this.updateComposerLock()
    if (!archived) void this.refreshApprovalMode()
  }

  // ---------- artifact / tool output ----------

  // Artifact loading: fetch then mint a blob URL (artifacts are content-
  // addressed immutable blobs; cache by id+size so the snapshot and live paths
  // don't download twice).
  fetchArtifactURL = async (id: string, size: number): Promise<ArtifactEntry> => {
    const key = `${id}:${size}`
    const cached = this.artifactURLCache.get(key)
    if (cached) {
      // LRU touch: re-insert to move to end (most-recently-used position)
      this.artifactURLCache.delete(key)
      this.artifactURLCache.set(key, cached)
      return cached
    }
    // Promise coalescing: a concurrent second caller for the same key awaits
    // the same in-flight promise instead of firing a duplicate fetch (the old
    // "check → fetch → set" window leaked one duplicate per race).
    const inflight = this.artifactInflight.get(key)
    if (inflight) return inflight
    const params = new URLSearchParams({ size: String(size) })
    const promise = (async () => {
      const res = await fetch(`/v1/artifacts/${encodeURIComponent(id)}?${params}`, {
        headers: { Authorization: 'Bearer ' + this.token },
      })
      if (!res.ok) throw new Error(`artifact fetch failed (HTTP ${res.status})`)
      const blob = await res.blob()
      const entry: ArtifactEntry = {
        url: URL.createObjectURL(blob),
        mediaType: blob.type || '',
        blob,
      }
      // LRU evict: drop oldest entries (first in Map iteration order) when over capacity
      while (this.artifactURLCache.size >= AppController.ARTIFACT_CACHE_MAX) {
        const oldest = this.artifactURLCache.keys().next().value
        if (oldest === undefined) break
        const evicted = this.artifactURLCache.get(oldest)
        if (evicted) URL.revokeObjectURL(evicted.url)
        this.artifactURLCache.delete(oldest)
      }
      this.artifactURLCache.set(key, entry)
      return entry
    })()
    this.artifactInflight.set(key, promise)
    try {
      return await promise
    } finally {
      // Clean up the in-flight slot regardless of outcome; failures leave no
      // cache entry, so a later retry re-fetches.
      this.artifactInflight.delete(key)
    }
  }

  // Release all artifact blob URLs on session switch, so the cache can't grow
  // unbounded across image-heavy sessions.
  private clearArtifactURLCache() {
    for (const entry of this.artifactURLCache.values()) URL.revokeObjectURL(entry.url)
    this.artifactURLCache.clear()
  }

  // Copy full tool output: live tool.completed events carry only a bounded
  // preview; the full content comes from the snapshot message history by call_id.
  fetchToolOutput = async (callId: string): Promise<string> => {
    const sid = this.store.get().sessionId
    if (!sid || !callId) throw new Error('No active session')
    const snap = await this.api.snapshot(sid)
    for (const m of snap.messages || []) {
      for (const part of m.parts || []) {
        const r = part.kind === 'tool_result' ? part.tool_result : null
        if (!r || r.call_id !== callId) continue
        const texts = (r.content || [])
          .filter((c) => c.kind === 'text' && c.text)
          .map((c) => c.text as string)
        const out = texts.join('\n')
        if (out) return out
        if (r.error && r.error.message) return r.error.message
        throw new Error('Tool output unavailable (empty or compacted away)')
      }
    }
    throw new Error('Tool result not found in session history')
  }

  // ---------- model / reasoning state sync ----------

  modelLabel(ref: string): string {
    // Show only the model name (drop the provider prefix) — more compact
    return ref ? ref.split('/').pop() || 'model' : 'model'
  }

  // refreshModelCatalog refetches the model catalog and syncs all consumers.
  // The desktop shell has no F5, so after settings hot-apply we must refresh
  // in place, otherwise changes like modalities never surface in the UI.
  refreshModelCatalog = async () => {
    try {
      const cat = await this.api.metaModels()
      this.store.set({ models: cat.models || [], defaultModelRef: cat.default || '' })
      this.syncAttachCapability()
    } catch (e) {
      if ((e as ApiError).status !== 401) console.warn('refresh models:', e)
    }
  }

  // syncAttachCapability gates the composer's image attachment entry on the
  // current model's declared modalities. If the current model is missing from
  // the catalog (stale config etc.), keep it enabled — the server-side submit
  // gate reports the error.
  private syncAttachCapability() {
    const s = this.store.get()
    const entry = s.models.find((m) => m.provider + '/' + m.name === s.curModelRef)
    if (!entry) {
      this.store.set({ imagesEnabled: true, imagesDisabledReason: '' })
      return
    }
    const ok = (entry.modalities || []).includes('image')
    this.store.set({
      imagesEnabled: ok,
      imagesDisabledReason: ok
        ? ''
        : `Model ${entry.name} does not declare image input (modalities); switch to a multimodal model, or enable image input under 设置 → 模型`,
    })
  }

  private applySnapshotMeta(snap: Snapshot) {
    const s = this.store.get()
    let curModelRef = s.curModelRef
    if (snap.provider_name && snap.model_name) {
      curModelRef = snap.provider_name + '/' + snap.model_name
    } else if (snap.model_name) {
      curModelRef = s.defaultModelRef || snap.model_name
    }
    this.store.set({
      curModelRef,
      curReasoning: snap.reasoning_effort || '',
      reasoningOverridden: !!snap.reasoning_overridden,
    })
    this.syncAttachCapability()
  }

  async pickModel(ref: string) {
    const sid = this.store.get().sessionId
    if (!sid) {
      toast('Create or select a session first')
      return
    }
    try {
      const r = await this.api.setModel(sid, ref)
      // Adopt the picker's ref directly: it shares provenance with the
      // currentRef comparison in list items, so it always matches.
      // (SetModelResult has no JSON tags; response keys are capitalized
      // Cur/Meta, easy to misread.)
      this.store.set({ curModelRef: ref })
      this.syncAttachCapability()
      // Window thresholds change on model switch: reset the occupancy ring
      // from the server-derived new window projection; occupancy itself
      // refreshes on the next context.usage / snapshot
      this.store.set({ window: r.Window || r.window || null })
      toast('Model switched to ' + this.modelLabel(ref), true)
    } catch (e) {
      if ((e as ApiError).status !== 401) toast('Failed to switch model: ' + (e as Error).message)
    }
  }

  async pickReasoning(effort: string) {
    const sid = this.store.get().sessionId
    if (!sid) {
      toast('Create or select a session first')
      return
    }
    try {
      const r = await this.api.setReasoning(sid, effort)
      // Same as above: SetReasoningResult response keys are capitalized
      // Effective/Overridden; effort comes from the picker's fixed option set,
      // adopt it directly.
      this.store.set({
        curReasoning: effort,
        reasoningOverridden: r.Overridden ?? r.overridden ?? effort !== 'default',
      })
      toast('reasoning: ' + (effort === 'default' ? 'default' : effort), true)
    } catch (e) {
      if ((e as ApiError).status !== 401) toast('Failed to set reasoning: ' + (e as Error).message)
    }
  }

  // ---------- session loading ----------

  // Session list signature: skip re-render when polling shows no change, so
  // rebuilding the view every 5s doesn't interrupt sidebar hover actions
  // (archive/delete buttons). The view (active/archived) joins the signature.
  private sessionListSig(list: SessionSummary[]): string {
    return (
      this.store.get().showArchived +
      '|' +
      list.map((s) => `${s.id}:${s.state}:${s.updated_at}:${s.title}`).join(',')
    )
  }

  // Workspace signature: registering/deleting an (empty) workspace doesn't
  // change the session list, so the workspace set itself must join
  // refreshSessions' skip check.
  private workspacesSig(list: Workspace[]): string {
    return (list || [])
      .map((w) => `${w.id}:${w.name || ''}:${w.root_path || ''}:${w.session_count}`)
      .join(',')
  }

  // Monotonic refresh counter: concurrent refreshes (turn.finished and
  // session.titled land close together) must apply in issue order — an
  // older response arriving last would otherwise overwrite a newer list
  // (e.g. dropping a just-generated title until the next poll). Same
  // pattern as the Swift client's sessionsRequest counter.
  private sessReqSeq = 0

  refreshSessions = async () => {
    const req = ++this.sessReqSeq
    try {
      const limit = Math.max(this.store.get().sessions.length, SESSION_PAGE_SIZE)
      const { sessions, next_cursor } = await this.api.listSessions(
        limit,
        '',
        this.store.get().showArchived,
        'all',
      )
      if (req !== this.sessReqSeq) return // superseded by a newer refresh
      const list = sessions || []
      this.sessCursor = next_cursor || ''
      const sig = this.sessionListSig(list) + '|' + this.workspacesSig(this.store.get().workspaces)
      if (sig !== this.sessSig) {
        this.sessSig = sig
        this.store.set({ sessions: list })
      }
      if (this.store.get().sessionId) this.syncHdrWorkspace()
    } catch (e) {
      if ((e as ApiError).status !== 401) console.warn('list sessions:', e)
    }
  }

  // Infinite scroll: fetch the next page when scrolling near the bottom.
  loadMoreSessions = async () => {
    if (this.sessLoading || !this.sessCursor) return
    this.sessLoading = true
    this.store.set({ sessionsLoading: true })
    try {
      const { sessions, next_cursor } = await this.api.listSessions(
        SESSION_PAGE_SIZE,
        this.sessCursor,
        this.store.get().showArchived,
        'all',
      )
      const list = this.store.get().sessions.concat(sessions || [])
      this.sessCursor = next_cursor || ''
      this.sessSig =
        this.sessionListSig(list) + '|' + this.workspacesSig(this.store.get().workspaces)
      this.store.set({ sessions: list })
    } catch (e) {
      if ((e as ApiError).status !== 401) console.warn('load more sessions:', e)
    } finally {
      this.sessLoading = false
      this.store.set({ sessionsLoading: false })
    }
  }

  toggleArchivedView() {
    const showArchived = !this.store.get().showArchived
    this.sessCursor = ''
    this.sessSig = ''
    this.store.set({ showArchived, sessions: [] })
    void this.refreshSessions()
  }

  // Archive / unarchive / delete a session (sidebar entry actions)
  onSessionAction = async (id: string, action: 'archive' | 'unarchive' | 'delete') => {
    try {
      if (action === 'delete') {
        const sess = this.store.get().sessions.find((x) => x.id === id)
        const title = (sess && sess.title) || shortId(id)
        // The backend cascades the delete to every sub-agent session the
        // target spawned; reflect that in the confirmation (the count is a
        // lower bound — pagination may not have loaded every child).
        const childCount = this.store
          .get()
          .sessions.filter((x) => x.parent_session_id === id).length
        const body =
          childCount > 0
            ? `"${title}" and its ${childCount}+ sub-agent ${childCount === 1 ? 'session' : 'sessions'} will be permanently deleted, including all messages and event records. This cannot be undone.`
            : `"${title}" will be permanently deleted, including all messages and event records. This cannot be undone.`
        const ok = await confirmDialog({
          title: 'Delete session',
          body,
          okLabel: 'Delete',
        })
        if (!ok) return
        await this.api.deleteSession(id)
        // The cascade also deletes the currently open session when it is a
        // child of the deleted one (direct parentage — children visible in
        // the sidebar never sit deeper than one level).
        const openId = this.store.get().sessionId
        const openSess = openId ? this.store.get().sessions.find((x) => x.id === openId) : undefined
        const openDeleted = id === openId || (openSess && openSess.parent_session_id === id)
        if (openDeleted) {
          // Deleted the currently open session: detach the stream, return to
          // the empty state (read-only state resets too)
          this.stream.detach()
          this.store.set({
            sessionId: null,
            archived: false,
            readOnly: false,
            sessionApprovalMode: null,
            approvalModePending: false,
            approvalModeError: '',
          })
          this.updateComposerLock()
          this.transcript.clear()
          this.store.set({ window: null, occupancy: 0, plan: null, hdrWorkspace: '' })
          this.showLandingState()
          this.setSessionState('closed')
        }
        toast('Session deleted', true)
      } else {
        await this.api.archiveSession(id, action === 'archive')
        toast(action === 'archive' ? 'Archived' : 'Unarchived', true)
        // Archived/unarchived the currently open session: sync the composer
        // read-only state
        if (id === this.store.get().sessionId) this.setArchived(action === 'archive')
      }
    } catch (e) {
      if ((e as ApiError).status !== 401) toast('Operation failed: ' + (e as Error).message)
    }
    await this.refreshSessions()
  }

  // Composer drafts are per-session: stash the current input before switching
  // away, restore on switch back.
  private stashComposerDraft() {
    const sid = this.store.get().sessionId
    if (!sid) return
    const d = this.composerText
    if (d) this.composerDrafts.set(sid, d)
    else this.composerDrafts.delete(sid)
  }

  private restoreComposerDraft(id: string) {
    const saved = this.composerDrafts.get(id) || ''
    this.composerDrafts.delete(id)
    this.onComposerRestore?.(saved)
  }

  openSession = async (id: string, { archived = false }: { archived?: boolean } = {}) => {
    const load = ++this.sessionLoad
    const isCurrent = () => this.sessionLoad === load && this.store.get().sessionId === id
    // Reopening the same session = resync (stream recovery / manual retry):
    // keep the scroll position, don't yank back to the bottom.
    const isResync = this.store.get().sessionId === id
    // Archived read-only state: refresh the lock immediately — if snapshot/
    // resume fails, the composer must not retain the previous session's state.
    if (!isResync) this.stashComposerDraft()
    this.clearArtifactURLCache()
    this.stream.detach()
    // Once the snapshot arrives, events left in the catch-up queue are either
    // covered by it or replayed from its cursor.
    this.eventQueue.length = 0
    if (!isResync) {
      this.queueRecoveryRevision = 0
      this.transcript.clear()
    }
    this.store.set({
      archived,
      sessionId: id,
      landingVisible: false,
      sessionLoading: true,
      sessionApprovalMode: null,
      approvalModePending: this.approvalModeChanges.has(id),
      approvalModeError: '',
      ...(!isResync && { turnId: '', turnProtocol: 'unknown', sessionState: '', busy: false }),
    })
    this.updateComposerLock()
    if (!isResync) this.restoreComposerDraft(id)
    this.collapseSidebarIfNarrow()
    this.syncHdrWorkspace()

    let snap: Snapshot
    try {
      do {
        this.snapshotAfterCommand = false
        try {
          snap = await this.api.snapshot(id)
        } catch (e) {
          if (!isCurrent()) return
          if ((e as ApiError).status !== 404) throw e
          // Resuming a retired controller can start a new queue revision space.
          await this.api.resumeSession(id)
          if (!isCurrent()) return
          this.queueRecoveryRevision = 0
          snap = await this.api.snapshot(id)
        }
        if (!isCurrent()) return
      } while (this.snapshotAfterCommand)
      if ((snap.queue_revision ?? 0) < this.queueRecoveryRevision) {
        throw new Error('Snapshot is missing observed prompt queue changes')
      }
      this.queueRecoveryRevision = 0
    } catch (e) {
      if (!isCurrent()) return
      this.store.set({ sessionLoading: false })
      throw e
    }
    // Preserve scroll on resync: the view layer restores scrollTop after the
    // DOM rebuild
    if (isResync && this.scrollerRef.el) {
      const top = this.scrollerRef.el.scrollTop
      this.transcript.store.update((s) => {
        s.preserveScrollTop = top
      })
    }
    this.transcript.applySnapshot(snap, { preserveScroll: isResync })
    this.setReadOnly(snap)
    this.setSessionState(snap.state || '', snap.turn_id || '')
    const versioned =
      this.store.get().turnProtocol === 'versioned' ||
      snap.turn_id !== undefined ||
      snap.queue_revision !== undefined ||
      snap.pending_prompts !== undefined
    this.applySnapshotMeta(snap)
    this.store.set({
      plan: snap.plan || null,
      sessionLoading: false,
      turnProtocol: versioned ? 'versioned' : 'legacy',
      usage: snap.usage,
      turnCount: snap.turn_count || 0,
      // ctx occupancy ring: both the window threshold and occupancy are
      // server-side projections (same accounting as the compaction trigger);
      // the frontend does no local estimation
      window: snap.window && snap.window.effective ? (snap.window as ContextWindow) : null,
      occupancy: snap.occupancy || 0,
    })
    // Clear the catch-up queue once more before attach: leftover events the
    // old connection dispatched during the snapshot fetch are either already
    // covered by the snapshot (seq ≤ event_seq) or will be replayed by the new
    // stream from event_seq — dropping them is lossless.
    this.eventFloor = snap.event_seq || 0
    this.eventQueue.length = 0
    this.stream.attach(id, snap.event_seq || 0)
    void this.refreshApprovalMode()
  }

  onSelectSession = (id: string) => {
    if (id === this.store.get().sessionId) return
    // A session opened from the archived view = archived (read-only); the
    // default view = active sessions
    this.openSession(id, { archived: this.store.get().showArchived }).catch((e) => {
      if ((e as ApiError).status !== 401)
        toast('Failed to open session: ' + (e as Error).message, false, true)
    })
  }

  // Header breadcrumb: workspace name of the current session.
  private syncHdrWorkspace() {
    const s = this.store.get()
    const sess = s.sessions.find((x) => x.id === s.sessionId)
    if (!sess) {
      this.store.set({ hdrWorkspace: '', hdrWorkspaceTitle: '' })
      return
    }
    const wsId = sess.workspace_id || ''
    const ws = s.workspaces.find((w) => w.id === wsId)
    const name = ws
      ? ws.name || ws.root_path || ''
      : wsId
        ? 'Deleted workspace'
        : 'Default workspace'
    this.store.set({
      hdrWorkspace: name + ' /',
      hdrWorkspaceTitle: ((ws && ws.root_path) || name) + ' (click to locate in the sidebar)',
    })
  }

  // Breadcrumb click: expand the sidebar (if collapsed) and locate the
  // workspace group owning the current session
  revealCurrentWorkspace(): string | null {
    const s = this.store.get()
    if (!s.sessionId) return null
    const sess = s.sessions.find((x) => x.id === s.sessionId)
    if (!sess) return null
    this.expandSidebar()
    return sess.workspace_id || ''
  }

  // ---------- workspace management ----------

  loadWorkspaces = async () => {
    try {
      const { workspaces } = await this.api.listWorkspaces()
      this.store.set({ workspaces: workspaces || [] })
    } catch (e) {
      if ((e as ApiError).status !== 401) console.warn('list workspaces:', e)
    }
  }

  openDirPicker() {
    this.store.set({ dirPickerOpen: true })
  }

  closeDirPicker() {
    this.store.set({ dirPickerOpen: false })
  }

  confirmDirPicker = async (rootPath: string) => {
    if (!rootPath) return
    try {
      const { workspace } = await this.api.registerWorkspace(rootPath, '')
      this.store.set({ dirPickerOpen: false })
      toast('Workspace added: ' + (workspace.name || rootPath), true)
      await this.loadWorkspaces()
      await this.refreshSessions()
      // After adding the first workspace, leave the onboarding state for the
      // landing page (only when no session is open)
      if (this.store.get().workspaces.length === 1 && !this.store.get().sessionId) {
        this.showLandingState()
      }
    } catch (e) {
      if ((e as ApiError).status !== 401) toast('Failed to add workspace: ' + (e as Error).message)
    }
  }

  newSession = async (workspaceId?: string) => {
    const { sessionId } = this.store.get()
    const fromLoad = this.sessionLoad
    const { session_id } = await this.api.createSession(workspaceId || '')
    await this.refreshSessions()
    const current = this.store.get()
    if (fromLoad !== this.sessionLoad || current.sessionId !== sessionId || current.view !== 'app')
      return null
    // openSession increments the generation before any async work.
    const load = this.sessionLoad + 1
    await this.openSession(session_id, { archived: false })
    return this.isCurrentApprovalSession(session_id, load) ? { sessionId: session_id, load } : null
  }

  onNewSession = (wsId: string) => {
    this.newSession(wsId).catch((e) => {
      if ((e as ApiError).status !== 401)
        toast('Failed to create session: ' + (e as Error).message, false, true)
    })
  }

  // Delete a workspace (sidebar workspace node action): cascades to all its
  // sessions; the on-disk directory is untouched.
  onDeleteWorkspace = async (wsId: string) => {
    const ws = this.store.get().workspaces.find((w) => w.id === wsId)
    const name = (ws && (ws.name || ws.root_path)) || wsId
    const count = (ws && ws.session_count) || 0
    const body =
      count > 0
        ? `"${name}" will be deleted along with its ${count} ${count === 1 ? 'session' : 'sessions'} — permanent. The on-disk directory is not affected.`
        : `"${name}" will be removed from the workspace list (no sessions). The on-disk directory is not affected.`
    const ok = await confirmDialog({ title: 'Delete workspace', body, okLabel: 'Delete' })
    if (!ok) return
    try {
      await this.api.deleteWorkspace(wsId)
      toast('Workspace deleted', true)
    } catch (e) {
      if ((e as ApiError).status !== 401)
        toast('Failed to delete workspace: ' + (e as Error).message)
      return
    }
    // If the currently open session belongs to the deleted workspace, detach
    // the stream and clear the transcript
    const s = this.store.get()
    if (s.sessionId) {
      const sess = s.sessions.find((x) => x.id === s.sessionId)
      if (sess && sess.workspace_id === wsId) {
        this.stream.detach()
        this.store.set({
          sessionId: null,
          plan: null,
          hdrWorkspace: '',
          archived: false,
          readOnly: false,
          sessionApprovalMode: null,
          approvalModePending: false,
          approvalModeError: '',
        })
        this.updateComposerLock()
        this.transcript.clear()
        this.setSessionState('closed')
      }
    }
    await this.loadWorkspaces()
    await this.refreshSessions()
    // Deletion may enter the zero-workspace onboarding state; otherwise return
    // to the landing page (only when no session is open)
    if (this.syncWorkspaceGate()) return
    if (!this.store.get().sessionId) this.showLandingState()
  }

  // Zero-workspace onboarding state: hide the chat area and sidebar list when
  // no workspace exists.
  private syncWorkspaceGate(): boolean {
    const noWorkspace = this.store.get().workspaces.length === 0
    this.store.set({ noWorkspace })
    return noWorkspace
  }

  // First entry lands on the landing page: don't auto-open any session
  // (desktop startup should be cheap and predictable).
  private showLandingState() {
    if (this.syncWorkspaceGate()) return
    const hasSessions = this.store.get().sessions.length > 0
    this.store.set({
      landingHint: hasSessions
        ? 'Pick a session from the sidebar, or just start typing.'
        : 'No sessions yet — add a workspace, or just start typing.',
      landingShowAddWs: !hasSessions,
      landingVisible: true,
      hdrWorkspace: '',
    })
    this.store.set({ curModelRef: this.store.get().defaultModelRef })
    this.syncAttachCapability()
  }

  // Most recently active workspace: the session list is sorted by update time
  // (newest first); take the first entry's owner. Default target for new
  // sessions created by typing/enter directly — avoids landing in the process
  // default workspace.
  recentWorkspaceId(): string {
    const s = this.store.get().sessions.find((x) => x.workspace_id)
    return s ? s.workspace_id || '' : ''
  }

  // ---------- prompt / stop ----------

  submitPrompt = async (
    text: string,
    images: { media_type: string; data: string }[] = [],
    followup = false,
  ) => {
    const s = this.store.get()
    if (s.readOnly) {
      toast('Subagent sessions are read-only; follow-ups are not allowed')
      return
    }
    if (s.archived) {
      toast('This session is archived and read-only; unarchive it to continue')
      return
    }
    if (s.view !== 'app' || s.sessionLoading) return
    if (s.sessionId && (!s.sessionApprovalMode || s.approvalModePending)) return
    // followup is text-only: images go with a normal prompt (the backend also
    // rejects followup+images)
    if (followup && images.length) {
      toast('Queued messages are text-only; images were dropped')
      images = []
    }
    // Idempotency key: resending the same "text + image set + delivery mode"
    // shares one key (double-click / network retry won't create duplicate turns)
    const fp = (followup ? 'F:' : '') + text + '#' + images.map((i) => i.data.length).join('+')
    let key: string
    if (this.lastSubmit && this.lastSubmit.fp === fp) {
      key = this.lastSubmit.key
    } else {
      key = randomId()
    }
    this.lastSubmit = { fp, key }
    let sid = s.sessionId
    let load = this.sessionLoad
    const isCurrent = () =>
      this.sessionLoad === load &&
      this.store.get().sessionId === sid &&
      this.store.get().view === 'app'
    try {
      if (!sid) {
        const created = await this.newSession(this.recentWorkspaceId())
        if (!created) return
        sid = created.sessionId
        load = created.load
      }
      // The first prompt belongs to the session we created, not a session
      // the user navigated to while creation was in flight.
      if (!isCurrent()) return
      const result = await this.api.submitPrompt(sid, text, key, images, followup)
      if (isCurrent()) {
        if (result?.queue_id !== undefined || result?.queue_revision !== undefined) {
          this.noteVersionedTurnControl()
        }
        this.onComposerRestore?.('')
        this.lastSubmit = null
      }
      void this.refreshSessions()
    } catch (e) {
      const err = e as ApiError
      if (err.status === 401 || !isCurrent()) return
      // On failure restore only the text; attachments stay in the composer for retry
      this.onComposerRestore?.(text)
      // Session was archived meanwhile (manual/auto): switch to read-only and
      // prompt to unarchive
      if (err.code === 'session_archived') {
        this.setArchived(true)
        void this.refreshSessions()
        toast('This session is archived and read-only; unarchive it to continue')
        return
      }
      toast('Failed to send: ' + err.message, false, true)
    }
  }

  stopTurn = async (target: StopTarget, clearQueue = false) => {
    const { sessionId, turnId } = target
    const s = this.store.get()
    if (s.sessionId !== sessionId || s.archived || s.readOnly) return
    // The menu/shortcut authorizes this exact turn, even if a follow-up has
    // since started. Never substitute the latest ID or fall back after /stop.
    try {
      if (turnId) {
        const result = await this.api.stopTurn(sessionId, turnId, clearQueue)
        this.reconcilePromptRemoval(sessionId, result.cleared_ids || [])
      } else if (!clearQueue && s.turnProtocol === 'legacy' && s.busy && !s.sessionLoading) {
        await this.api.cancelTurn(sessionId)
      }
    } catch (e) {
      const err = e as ApiError
      if (err.status === 401) return
      if (err.code === 'turn_changed') {
        toast(
          'The active turn changed. The newer turn and its queue were not touched.',
          false,
          true,
        )
        this.refreshAfterCommand(sessionId, 'turn_changed')
      } else {
        toast('Failed to stop: ' + err.message, false, true)
      }
    }
  }

  withdrawPrompt = async (sessionId: string, promptId: string) => {
    const s = this.store.get()
    if (s.sessionId !== sessionId || s.sessionLoading || s.archived || s.readOnly) return
    if (!this.transcript.hasQueuedPrompt(promptId)) return
    try {
      await this.api.withdrawPrompt(sessionId, promptId)
    } catch (e) {
      const err = e as ApiError
      if (err.status === 401) return
      if (err.code !== 'prompt_not_pending') {
        toast('Failed to withdraw: ' + err.message, false, true)
        return
      }
      toast('This message is no longer pending; it may already have been picked up.', false, true)
    }
    this.reconcilePromptRemoval(sessionId, [promptId])
  }

  private reconcilePromptRemoval(sessionId: string, ids: string[]) {
    if (this.store.get().sessionId !== sessionId) return
    if (!ids.some((id) => this.transcript.hasQueuedPrompt(id))) return // the event already won
    // The response carries no revision. If an ID is still projected it must
    // disappear at a later revision, but only a delta/snapshot can apply it.
    const revision = (this.transcript.promptQueueRevision ?? 0) + 1
    this.queueRecoveryRevision = Math.max(this.queueRecoveryRevision, revision)
    this.refreshAfterCommand(sessionId, 'prompt_queue_changed')
  }

  private refreshAfterCommand(sessionId: string, reason: string) {
    const s = this.store.get()
    if (s.sessionId !== sessionId) return
    if (s.sessionLoading) this.snapshotAfterCommand = true
    else void this.resync(reason)
  }

  // ---------- events ----------

  onRuntimeEvent(evt: RuntimeEvent) {
    // Late frames from the previous session (leftovers of the old connection
    // after switching) must not enter the new session's view.
    const { sessionId: sid, sessionLoading } = this.store.get()
    if (!sid || sessionLoading || (evt.session_id && evt.session_id !== sid)) return
    if (evt.sequence && evt.sequence <= this.eventFloor) return
    // Capability is known on receipt, even if applying the turn/queue event
    // is still waiting for the next paint. Do not allow a legacy stop then.
    if (
      ((evt.kind === 'turn.started' ||
        evt.kind === 'turn.finished' ||
        evt.kind === 'run.cancel_requested') &&
        evt.payload?.turn_id !== undefined) ||
      evt.kind === 'steer.dequeued' ||
      (evt.kind === 'steer.queued' &&
        (evt.payload?.id !== undefined || evt.payload?.revision !== undefined)) ||
      (evt.kind === 'steer.injected' && evt.payload?.message_id !== undefined)
    ) {
      this.noteVersionedTurnControl()
    }
    this.eventQueue.push(evt)
    if (this.eventFlushScheduled) return
    this.eventFlushScheduled = true
    requestAnimationFrame(() => this.flushEventQueue())
  }

  private flushEventQueue() {
    const batch = this.eventQueue.splice(0, EVENTS_PER_FRAME)
    for (const evt of batch) {
      // A queue gap starts resync synchronously. Any remaining frames in
      // this batch are covered by the snapshot or replayed on reattach.
      if (this.store.get().sessionLoading) break
      this.applyRuntimeEvent(evt)
    }
    if (this.eventQueue.length > 0) {
      requestAnimationFrame(() => this.flushEventQueue())
    } else {
      this.eventFlushScheduled = false
    }
  }

  private applyRuntimeEvent(evt: RuntimeEvent) {
    const { turnId, sessionState } = this.store.get()
    // Reject an old turn before it can finalize the transcript or change the composer.
    if (this.transcript.handleEvent(evt, turnId) === false) return
    switch (evt.kind) {
      case 'turn.started':
        this.setSessionState('running', evt.payload?.turn_id || '')
        break
      case 'turn.finished': {
        // The server preserves this ID at the idle boundary so a captured
        // stop-and-clear can still race safely with the first queued relay.
        this.setSessionState('idle', evt.payload?.turn_id || turnId)
        this.bumpGitStamp()
        void this.refreshSessions()
        void this.refreshApprovalMode()
        break
      }
      case 'session.titled':
        // The title sidecar persisted the generated title — the sidebar
        // and header read it off the session list.
        void this.refreshSessions()
        break
      case 'approval.requested':
        if (sessionState !== 'cancelling') this.setSessionState('awaiting_approval')
        // The sidebar status light and workspace pending-approval badge are
        // fed by the session list: refresh immediately instead of waiting for
        // the 5s poll, otherwise the badge's appear/disappear visibly lags the
        // card's pop-up/collapse.
        void this.refreshSessions()
        break
      case 'approval.resolved':
        if (sessionState === 'awaiting_approval' && !this.transcript.hasPendingApprovals) {
          this.setSessionState('running')
        }
        void this.refreshSessions()
        break
      case 'run.cancel_requested':
        this.setSessionState('cancelling', evt.payload?.turn_id || turnId)
        break
      // run.cancelled and runtime.fatal only update the transcript. The
      // controller can still be finishing or cancelling until turn.finished.
      case 'budget.updated':
        // Session-cumulative accounting (usage.updated is per-call accounting
        // and does not drive the status bar)
        this.store.set({ usage: evt.payload })
        break
      case 'context.usage':
        // Live context occupancy: drives the occupancy ring next to the
        // composer (the backend re-sends a fresh value after compaction)
        this.store.set({ occupancy: evt.payload?.occupancy_tokens ?? 0 })
        break
      case 'plan.updated':
        this.store.set({ plan: evt.payload || null })
        break
      case 'tool.completed':
        // Any tool hitting disk (edit/write/run_cmd...) may have touched
        // workspace files: bump gitStamp to invalidate and refetch the right
        // panel's changes list.
        this.bumpGitStamp()
        break
      case 'reasoning.changed':
        if (evt.payload?.effective) {
          this.store.set({
            curReasoning: evt.payload.effective.effort || '',
            reasoningOverridden: !!evt.payload.overridden,
          })
        }
        break
      default:
        break
    }
  }

  private ensureSessionLive = () => {
    // A failed gap refresh left the stream detached. Reconnecting at its
    // last received cursor would skip the missing delta; retry the snapshot.
    if (this.queueRecoveryRevision) {
      if (this.store.get().view === 'app') void this.resync('queue_revision_gap')
    } else {
      this.stream.ensureLive()
    }
  }

  async resync(reason: string) {
    const { sessionId: sid, archived, sessionLoading } = this.store.get()
    if (!sid || sessionLoading) return
    if (reason === 'instance_changed' || reason === 'session_not_live') {
      this.queueRecoveryRevision = 0 // the old controller's watermark no longer applies
    }
    console.info('resync:', reason)
    try {
      await this.openSession(sid, { archived })
    } catch (e) {
      if ((e as ApiError).status !== 401) {
        this.showConnBanner(
          this.queueRecoveryRevision
            ? 'Could not refresh the prompt queue'
            : 'Could not refresh the session',
        )
        toast('Failed to reconnect: ' + (e as Error).message, false, true)
      }
    }
  }

  // ---------- sharing ----------

  shareSession = async (shiftKey: boolean) => {
    const sid = this.store.get().sessionId
    if (!sid) return
    try {
      if (shiftKey) {
        const ok = await confirmDialog({
          title: 'Unshare',
          body: 'The shared link stops working immediately (sharing again creates a new link).',
          okLabel: 'Unshare',
        })
        if (!ok) return
        await this.api.revokeShare(sid)
        toast('Sharing revoked', true)
        return
      }
      // Desktop: if the share listener is off, confirm in place and enable it —
      // enabling writes through to share.enabled and hot-applies (effective
      // immediately and persisted); loom serve has no toggle (404), so fall
      // back to the current origin.
      try {
        const endpoint = await this.api.getShareEndpoint()
        if (!endpoint.enabled) {
          const ok = await confirmDialog({
            title: 'Enable LAN sharing',
            body: 'The share link needs a LAN-reachable listener. Once enabled, anyone on the same network with the link can view this session read-only (disable anytime under 设置 → 系统 → 局域网分享).',
            okLabel: 'Enable and copy link',
          })
          if (!ok) return
          const resp = await this.api.setShareEndpoint(true)
          if (resp?.endpoint?.error) {
            toast('Failed to start share listener: ' + resp.endpoint.error)
            return
          }
        }
      } catch (err) {
        if ((err as ApiError).status !== 404) throw err
      }
      // When the share listener is online the server returns an absolute url
      // (docs/DESKTOP_DESIGN.md §5.2); otherwise fall back to joining with the
      // current origin.
      const { path, url: absoluteUrl } = await this.api.shareSession(sid)
      const url = absoluteUrl || location.origin + path
      if (await copyText(url)) {
        toast('Share link copied — anyone with the link can view this session read-only', true)
      } else {
        // Clipboard unavailable (insecure context): open the share page and
        // copy from the address bar
        window.open(url, '_blank', 'noopener')
        toast(
          'Clipboard unavailable — the share page was opened in a new tab (copy the link from the address bar)',
        )
      }
    } catch (err) {
      if ((err as ApiError).status !== 401) toast('Failed to share: ' + (err as Error).message)
    }
  }

  copySessionId = async () => {
    const sid = this.store.get().sessionId
    if (!sid) return
    if (await copyText(sid)) toast('Session ID copied', true)
    else toast('Clipboard unavailable, session id: ' + sid)
  }

  // ---------- settings panel ----------

  openSettings() {
    this.store.set({ settingsOpen: true })
  }

  closeSettings() {
    this.store.set({ settingsOpen: false })
  }

  // ---------- execution-trace maze ----------

  setMainView(v: AppState['mainView']) {
    this.store.set({ mainView: v })
  }

  openCompare() {
    this.store.set({ mainView: 'compare' })
  }

  closeCompare() {
    this.store.set({ mainView: 'chat' })
  }
}
