// share.tsx — share page entry (/share/{token}): public read-only rendering
// reusing the main UI's Transcript pipeline; no SSE, no composer, no auth (the token is the credential).
// Same three tabs as the main app: chat / trace / maze (direct access via #trace, #maze anchors).

import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import { createRoot } from 'react-dom/client'
import './app.css'
import { TranscriptController } from './app/transcript'
import { useStore } from './store/store'
import { TranscriptView } from './components/TranscriptView'
import { MazeView } from './components/maze/MazeView'
import { TraceView } from './components/trace/TraceView'
import { BlocksIOContext, type ArtifactEntry } from './components/blocks/context'
import { Icon } from './lib/icons'
import { LoomBrand } from './components/ui/LoomMark'
import { seekToAnchor } from './lib/jump'
import type { MazeData, MazeNode, SharedView } from './protocol/types'

const THEME_KEY = 'loom_theme'

type ShareTab = 'chat' | 'trace' | 'maze'

const SHARE_TABS: { key: ShareTab; label: string }[] = [
  { key: 'chat', label: 'Chat' },
  { key: 'trace', label: 'Trace' },
  { key: 'maze', label: 'Maze' },
]

const tabFromHash = (): ShareTab =>
  location.hash === '#maze' ? 'maze' : location.hash === '#trace' ? 'trace' : 'chat'

// Share-page artifacts go through the public endpoint (/v1/shared/* needs no bearer);
// content-addressed and immutable, cached by id+size to avoid duplicate downloads.
function makeArtifactFetcher(token: string) {
  const cache = new Map<string, ArtifactEntry>()
  return async (id: string, size: number): Promise<ArtifactEntry> => {
    const key = `${id}:${size}`
    const cached = cache.get(key)
    if (cached) return cached
    const res = await fetch(
      `/v1/shared/${encodeURIComponent(token)}/artifacts/${encodeURIComponent(id)}?size=${size}`,
    )
    if (!res.ok) throw new Error(`artifact fetch failed (HTTP ${res.status})`)
    const blob = await res.blob()
    const entry: ArtifactEntry = {
      url: URL.createObjectURL(blob),
      mediaType: blob.type || '',
      blob,
    }
    cache.set(key, entry)
    return entry
  }
}

function fmtTime(iso?: string): string {
  const d = new Date(iso || '')
  if (Number.isNaN(d.getTime())) return ''
  return d.toLocaleString()
}

// Back-to-top button: shows once scrolled past a threshold from the top, smooth-scrolls to top on click.
const TOP_BTN_SHOW_PX = 400

function readSavedTheme(): 'dark' | 'light' {
  try {
    return localStorage.getItem(THEME_KEY) === 'light' ? 'light' : 'dark'
  } catch {
    return 'dark'
  }
}

function ShareApp() {
  const [view, setView] = useState<SharedView | null>(null)
  const [error, setError] = useState('')
  const [showTop, setShowTop] = useState(false)
  const [theme, setTheme] = useState<'dark' | 'light'>(readSavedTheme)
  // Tab rides the URL hash (replaceState: no history spam) so a copied
  // link opens on the same view.
  const [tab, setTabState] = useState<ShareTab>(tabFromHash)
  const [maze, setMaze] = useState<MazeData | null>(null)
  const [mazeError, setMazeError] = useState('')
  const scrollerRef = useRef<{ el: HTMLDivElement | null }>({ el: null })
  const traceScrollerRef = useRef<{ el: HTMLDivElement | null }>({ el: null })

  // token comes from the last path segment; malformed format (not 32 hex digits) counts as an invalid link.
  const token = location.pathname.split('/').filter(Boolean).pop() || ''

  const setTab = useCallback((t: ShareTab) => {
    setTabState(t)
    history.replaceState(null, '', t === 'chat' ? location.pathname : `#${t}`)
  }, [])

  // Read-only rendering: io only provides artifact resolution; no sendFeedback → no
  // vote buttons; state is fixed at "closed", and applySnapshot completes the action row (copy/time) for the last turn.
  const transcript = useMemo(
    () =>
      new TranscriptController({
        resolveApproval: () => Promise.reject(new Error('read-only share view')),
        answerQuestion: () => Promise.reject(new Error('read-only share view')),
        onError: () => {},
      }),
    [],
  )
  const blocks = useStore(transcript.store, (s) => s.blocks)
  const blocksIO = useMemo(() => ({ fetchArtifactURL: makeArtifactFetcher(token) }), [token])

  useEffect(() => {
    document.documentElement.dataset.theme = theme
    try {
      localStorage.setItem(THEME_KEY, theme)
    } catch {
      /* private mode */
    }
  }, [theme])

  const toggleTheme = useCallback(() => {
    setTheme((prev) => (prev === 'dark' ? 'light' : 'dark'))
  }, [])

  useEffect(() => {
    if (!/^[0-9a-f]{32}$/.test(token)) {
      setError('This link is invalid or has been revoked.')
      return
    }
    void (async () => {
      let v: SharedView
      try {
        const res = await fetch(`/v1/shared/${encodeURIComponent(token)}`)
        if (res.status === 404) {
          setError('This link is invalid or has been revoked.')
          return
        }
        if (!res.ok) throw new Error(`HTTP ${res.status}`)
        v = (await res.json()) as SharedView
      } catch (e) {
        setError('Failed to load: ' + (e as Error).message)
        return
      }
      setView(v)
      document.title = `${v.title || 'shared session'} · loom`
      transcript.applySnapshot({
        approval_results: v.approval_results,
        turn_closures: v.turn_closures || [],
        turn_summaries: v.turn_summaries || [],
        messages: v.messages || [],
        state: 'closed',
      })
    })()
  }, [token, transcript])

  // Maze data loads lazily on first switch to a trace-flavoured tab
  // (the trace tab's rhythm strip consumes it too).
  useEffect(() => {
    if (tab === 'chat' || maze !== null || mazeError) return
    void (async () => {
      try {
        const res = await fetch(`/v1/shared/${encodeURIComponent(token)}/maze`)
        if (!res.ok) throw new Error(`HTTP ${res.status}`)
        setMaze((await res.json()) as MazeData)
      } catch (e) {
        setMazeError((e as Error).message)
      }
    })()
  }, [tab, maze, mazeError, token])

  const locateInChat = useCallback(
    (callId: string) => {
      setTab('chat')
      seekToAnchor(() => scrollerRef.current.el, `[data-call-id="${CSS.escape(callId)}"]`)
    },
    [setTab],
  )

  const locateInTrace = useCallback(
    (node: MazeNode) => {
      setTab('trace')
      const callId = node.tools[0]?.call_id
      seekToAnchor(
        () => traceScrollerRef.current.el,
        callId ? `[data-call-id="${CSS.escape(callId)}"]` : `[data-turn="${node.turn}"]`,
      )
    },
    [setTab],
  )

  // Invalid/revoked links fall back to the chat tab, which renders the
  // error notice.
  const effTab = error ? 'chat' : tab

  return (
    <>
      <header className="share-header">
        <span className="brand">
          <LoomBrand size={22} />
        </span>
        <span id="share-title" className="share-title" title={view?.session_id || ''}>
          {error ? '' : view?.title || ''}
        </span>
        <span className="spacer" />
        <span id="share-meta" className="share-meta">
          {!error && view?.updated_at ? `Updated ${fmtTime(view.updated_at)}` : ''}
        </span>
        <button
          id="share-theme"
          className="icon-btn"
          type="button"
          title={theme === 'dark' ? 'Switch to light mode' : 'Switch to dark mode'}
          onClick={toggleTheme}
        >
          <Icon name="circle-half-stroke" />
        </button>
      </header>

      <div className="share-main">
        {!error && (
          <div className="sess-tabs" role="tablist">
            {SHARE_TABS.map((t) => (
              <button
                key={t.key}
                type="button"
                role="tab"
                aria-selected={effTab === t.key}
                className={'sess-tab' + (effTab === t.key ? ' is-active' : '')}
                onClick={() => setTab(t.key)}
              >
                {t.label}
              </button>
            ))}
          </div>
        )}

        {/* Chat stays mounted while hidden so its scroll position survives
            tab switches. */}
        <div className="chat-pane" hidden={effTab !== 'chat'}>
          <BlocksIOContext.Provider value={blocksIO}>
            <TranscriptView
              controller={transcript}
              sessionId={view?.session_id || ''}
              active={false}
              io={{}}
              className="share-transcript"
              scrollerOut={scrollerRef.current}
            >
              <div id="share-error" className="share-error" hidden={!error}>
                <div className="brand">
                  <LoomBrand size={32} />
                </div>
                <p id="share-error-text">{error || 'This link is invalid or has been revoked.'}</p>
              </div>
            </TranscriptView>
          </BlocksIOContext.Provider>
        </div>

        {effTab === 'trace' && (
          <BlocksIOContext.Provider value={blocksIO}>
            <TraceView
              blocks={blocks}
              maze={maze}
              scrollerOut={traceScrollerRef.current}
              onLocateInChat={locateInChat}
            />
          </BlocksIOContext.Provider>
        )}

        {effTab === 'maze' && (
          <div className="maze-page">
            {mazeError ? (
              <div className="maze-error">Failed to load trace: {mazeError}</div>
            ) : !maze ? (
              <div className="maze-empty">Building trace…</div>
            ) : maze.lanes.length === 0 || maze.lanes[0].stats.steps === 0 ? (
              <div className="maze-empty">No execution trace for this session yet</div>
            ) : (
              <MazeView data={maze} onLocateStep={locateInTrace} />
            )}
          </div>
        )}
      </div>

      <button
        id="share-top"
        className="share-top"
        type="button"
        title="Back to top"
        hidden={!showTop}
        onClick={() => scrollerRef.current.el?.scrollTo({ top: 0, behavior: 'smooth' })}
      >
        <Icon name="arrow-up" />
      </button>
      {/* Scroll watcher: show the back-to-top button past the threshold */}
      <ScrollWatcher scrollerRef={scrollerRef.current} onChange={setShowTop} />

      <footer className="share-footer">shared session · read-only</footer>
    </>
  )
}

function ScrollWatcher({
  scrollerRef,
  onChange,
}: {
  scrollerRef: { el: HTMLDivElement | null }
  onChange: (show: boolean) => void
}) {
  useEffect(() => {
    const el = scrollerRef.el
    if (!el) return
    const update = () => onChange(el.scrollTop >= TOP_BTN_SHOW_PX)
    el.addEventListener('scroll', update, { passive: true })
    update()
    return () => el.removeEventListener('scroll', update)
  }, [scrollerRef, onChange])
  return null
}

createRoot(document.getElementById('root')!).render(<ShareApp />)
