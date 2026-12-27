// App.tsx — app shell: gate / main UI (sidebar + top bar + message stream +
// composer + status bar) + global overlays (toast / confirm / settings /
// directory browser / banner).

import {
  lazy,
  Suspense,
  useCallback,
  useEffect,
  useMemo,
  useState,
  type CSSProperties,
} from 'react'
import { captureStopTarget, type AppController } from './app/controller'
import { useStore } from './store/store'
import { Gate } from './components/Gate'
import { Header } from './components/Header'
import { Sidebar } from './components/Sidebar'
import {
  TranscriptSearch,
  TranscriptView,
  type TranscriptViewIO,
} from './components/TranscriptView'
import { Composer } from './components/Composer'
import { StatusBar } from './components/StatusBar'
import { DirPicker } from './components/DirPicker'
import { RightPanel } from './components/panel/RightPanel'
import { SettingsPanel } from './components/settings/SettingsPanel'
import { Palette } from './components/Palette'
// These heavy pages (maze / trace / compare) pull in big dependencies such as SVG rendering / maze data / diff
// highlighting: split them into separate chunks with React.lazy so the initial session page only loads the chat stream, not these.
const MazePage = lazy(() =>
  import('./components/maze/MazePage').then((m) => ({ default: m.MazePage })),
)
const CompareView = lazy(() =>
  import('./components/maze/CompareView').then((m) => ({ default: m.CompareView })),
)
const TracePage = lazy(() =>
  import('./components/trace/TraceView').then((m) => ({ default: m.TracePage })),
)
import { SessionTabs } from './components/SessionTabs'
import { ToastHost } from './components/ui/Toast'
import { ConfirmHost, isConfirmOpen } from './components/ui/Confirm'
import { BlocksIOContext } from './components/blocks/context'
import { Icon } from './lib/icons'
import { LoomBrand } from './components/ui/LoomMark'

export function App({ controller }: { controller: AppController }) {
  const view = useStore(controller.store, (s) => s.view)
  const sidebarCollapsed = useStore(controller.store, (s) => s.sidebarCollapsed)
  const noWorkspace = useStore(controller.store, (s) => s.noWorkspace)
  const landingVisible = useStore(controller.store, (s) => s.landingVisible)
  const landingHint = useStore(controller.store, (s) => s.landingHint)
  const landingShowAddWs = useStore(controller.store, (s) => s.landingShowAddWs)
  const banner = useStore(controller.store, (s) => s.banner)
  const mainView = useStore(controller.store, (s) => s.mainView)
  const rightPanelOpen = useStore(controller.store, (s) => s.rightPanelOpen)
  const rightPanelWidth = useStore(controller.store, (s) => s.rightPanelWidth)
  const sessionId = useStore(controller.store, (s) => s.sessionId)
  const sessionLoading = useStore(controller.store, (s) => s.sessionLoading)
  const queueLocked = useStore(
    controller.store,
    (s) => s.archived || s.readOnly || s.sessionLoading,
  )
  const busy = useStore(controller.store, (s) => s.busy)
  const connState = useStore(controller.store, (s) => s.connState)
  const [revealWs, setRevealWs] = useState<{ wsId: string; seq: number } | null>(null)

  // Cmd/Ctrl+K: open/close the command palette (global hotkey; the palette itself handles Esc and internal navigation)
  const [paletteOpen, setPaletteOpen] = useState(false)
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault()
        setPaletteOpen((v) => !v)
      }
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [])

  // TranscriptView interaction callbacks (stable references: controller methods
  // are all bound arrow functions)
  const transcriptIO = useMemo<TranscriptViewIO>(
    () => ({
      onResolveApproval:
        sessionId && !queueLocked
          ? (approvalId, decision) => {
              if (controller.store.get().sessionId === sessionId)
                void controller.transcript.resolveApproval(approvalId, decision)
            }
          : undefined,
      onAnswerQuestion: (questionId, answer) =>
        void controller.transcript.answerQuestion(questionId, answer, answer.skipped),
      onFeedback: (runId, value) => controller.transcript.sendFeedback(runId, value),
      onWithdrawPrompt:
        sessionId && !queueLocked ? (id) => controller.withdrawPrompt(sessionId, id) : undefined,
      fetchToolOutput: controller.fetchToolOutput,
      // Turn-summary block actions: the per-turn revert flows through the
      // transcript controller (in-place note state); changes entry jumps the
      // right panel to its changes tab
      onRevertRun: (blockId, runId) => void controller.transcript.revertRun(blockId, runId),
      onShowChanges: () => {
        controller.setRightPanelTab('changes')
        if (!controller.store.get().rightPanelOpen) controller.toggleRightPanel()
      },
      // Per-turn review projection (git-free +/− stats and inline diffs);
      // caching/invalidation lives in the transcript controller
      fetchRunChanges: (runId) => controller.transcript.fetchRunChanges(runId),
    }),
    [controller, sessionId, queueLocked],
  )

  const blocksIO = useMemo(
    () => ({
      fetchArtifactURL: controller.fetchArtifactURL,
      // Tool-block paths are clickable: reveal the file in the right panel
      revealFile: controller.revealFileInPanel,
    }),
    [controller],
  )

  // The user's custom panel width lives on #app as an inline CSS variable so it
  // overrides the default; null keeps the responsive CSS value.
  const panelStyle = useMemo<CSSProperties | undefined>(
    () =>
      rightPanelWidth != null
        ? ({ '--rpanel-w': `${rightPanelWidth}px` } as unknown as CSSProperties)
        : undefined,
    [rightPanelWidth],
  )

  // Stable props: Header (memo)/TranscriptView must not re-render passively on unrelated App slice changes (conn
  // badge, landing state, etc.) — the previous inline arrows/objects were new references on every render.
  const onRevealWorkspace = useCallback(
    (wsId: string) => setRevealWs((prev) => ({ wsId, seq: (prev?.seq || 0) + 1 })),
    [],
  )
  const transcriptEmpty = useMemo(
    () => ({
      hidden: !landingVisible,
      hint: landingHint,
      showAddWs: landingShowAddWs,
      onAddWs: () => controller.openDirPicker(),
    }),
    [landingVisible, landingHint, landingShowAddWs, controller],
  )

  // Global shortcuts:
  // - Cmd/Ctrl+F opens in-session search (with virtual scrolling the browser's native Cmd+F can't find
  //   blocks outside the viewport, so this must take over). Only take over in the chat view; trace/maze lists aren't
  //   virtualized, so the browser's native search works there.
  // - Esc stops the observed turn without clearing its queue. Overlays and
  //   search take priority; holding Esc must not stop the next relayed turn.
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if ((e.metaKey || e.ctrlKey) && (e.key === 'f' || e.key === 'F')) {
        if (controller.store.get().view !== 'app' || controller.store.get().mainView !== 'chat')
          return
        e.preventDefault()
        controller.transcript.openSearch()
        return
      }
      if (e.key !== 'Escape' || e.defaultPrevented || e.repeat || e.isComposing) return
      if (isConfirmOpen()) return
      const s = controller.store.get()
      if (s.view !== 'app' || s.settingsOpen || s.dirPickerOpen) return
      if (controller.transcript.store.get().search) {
        controller.transcript.closeSearch()
        return
      }
      const target = captureStopTarget(s)
      if (target) {
        e.preventDefault()
        void controller.stopTurn(target)
      }
    }
    // Cmd/Ctrl+B toggles the workspace panel (VS Code convention). Skipped while
    // typing so it never shadows a text field's own binding.
    const onPanelKey = (e: KeyboardEvent) => {
      if (!(e.metaKey || e.ctrlKey) || e.key.toLowerCase() !== 'b') return
      const t = e.target as HTMLElement | null
      if (t && (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA' || t.isContentEditable)) return
      const s = controller.store.get()
      if (s.view !== 'app' || s.noWorkspace) return
      e.preventDefault()
      controller.toggleRightPanel()
    }
    document.addEventListener('keydown', onKey)
    document.addEventListener('keydown', onPanelKey)
    return () => {
      document.removeEventListener('keydown', onKey)
      document.removeEventListener('keydown', onPanelKey)
    }
  }, [controller])

  if (view === 'boot') {
    // Auth check in progress: render nothing (equivalent to the old index.html
    // keeping both gate/app hidden — avoids flashing the login box when
    // refreshing with a valid token)
    return null
  }

  if (view === 'gate') {
    return (
      <>
        <Gate controller={controller} />
        <ToastHost />
        <ConfirmHost />
      </>
    )
  }

  return (
    <BlocksIOContext.Provider value={blocksIO}>
      <div
        id="app"
        className={
          'shell' +
          (sidebarCollapsed ? ' sidebar-collapsed' : '') +
          (rightPanelOpen ? ' panel-open' : '')
        }
        style={panelStyle}
      >
        {/* Narrow-screen drawer backdrop: visible only within the breakpoint;
            clicking it collapses the drawer */}
        <div
          className="sidebar-backdrop"
          aria-hidden="true"
          onClick={() => controller.dismissSidebarDrawer()}
        />
        {/* Right-panel drawer scrim (narrow screens only; inert on desktop) */}
        {rightPanelOpen && (
          <div
            className="right-panel-backdrop"
            aria-hidden="true"
            onClick={() => controller.toggleRightPanel()}
          />
        )}
        <div className="app-body">
          <aside id="sidebar" className="sidebar">
            <Sidebar controller={controller} revealWs={revealWs} />
          </aside>
          <main className="main">
            <Header controller={controller} onRevealWorkspace={onRevealWorkspace} />
            {/* Zero-workspace onboarding state: fills the main area when no
                workspace exists */}
            {noWorkspace ? (
              <div id="no-workspace" className="no-workspace">
                <div className="no-workspace-card">
                  <div className="brand">
                    <LoomBrand size={32} />
                  </div>
                  <h2>Add your first workspace</h2>
                  <p className="no-workspace-desc">
                    A workspace is Loom's code-context root — pick a project directory to start
                    chatting.
                  </p>
                  <button
                    id="no-ws-add"
                    className="btn btn-primary"
                    type="button"
                    onClick={() => controller.openDirPicker()}
                  >
                    <Icon name="folder-plus" /> Add workspace
                  </button>
                </div>
              </div>
            ) : (
              <>
                {/* Session tabs: hidden on the compare page (a separate
                    two-session context with its own chrome). */}
                {!!sessionId && mainView !== 'compare' && <SessionTabs controller={controller} />}
                {mainView === 'compare' ? (
                  <Suspense fallback={<div className="lazy-pane" aria-hidden="true" />}>
                    <CompareView controller={controller} />
                  </Suspense>
                ) : (
                  <>
                    {/* The chat tree stays mounted but hidden on other
                        tabs so its state survives the switch. */}
                    <div className="chat-pane" hidden={mainView !== 'chat'}>
                      <TranscriptSearch controller={controller.transcript} />
                      <TranscriptView
                        controller={controller.transcript}
                        sessionId={sessionId || ''}
                        io={transcriptIO}
                        scrollerOut={controller.scrollerRef}
                        loading={sessionLoading}
                        active={busy}
                        className={
                          connState !== 'live' && connState !== '' ? 'is-offline' : undefined
                        }
                        empty={transcriptEmpty}
                      />
                      <Composer controller={controller} />
                    </div>
                    {mainView === 'trace' && (
                      <Suspense fallback={<div className="lazy-pane" aria-hidden="true" />}>
                        <TracePage controller={controller} />
                      </Suspense>
                    )}
                    {mainView === 'maze' && (
                      <Suspense fallback={<div className="lazy-pane" aria-hidden="true" />}>
                        <MazePage controller={controller} />
                      </Suspense>
                    )}
                  </>
                )}
              </>
            )}
          </main>
          {/* Right workspace panel (changes/file tree): docked right of the session
              area, collapsible */}
          {rightPanelOpen && !noWorkspace && (
            <aside className="right-panel">
              <RightPanel controller={controller} />
            </aside>
          )}
        </div>

        <div id="banner" className="banner" role="alert" aria-live="assertive" hidden={!banner}>
          {banner && (
            <>
              <span>
                <Icon name="triangle-exclamation" /> {banner.text}
              </span>
              <button
                className="banner-retry"
                type="button"
                onClick={() => void controller.resync('manual_retry')}
              >
                Retry now
              </button>
            </>
          )}
        </div>
        <StatusBar controller={controller} />
      </div>

      <SettingsPanel controller={controller} />
      <DirPicker controller={controller} />
      {paletteOpen && <Palette controller={controller} onClose={() => setPaletteOpen(false)} />}
      <ToastHost />
      <ConfirmHost />
    </BlocksIOContext.Provider>
  )
}
