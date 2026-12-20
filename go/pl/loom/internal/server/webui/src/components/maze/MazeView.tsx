// MazeView.tsx — execution-trace maze renderer: paints MazeData as a
// timeline of main-path capsules plus detour arcs. Single-lane (trace tab,
// share page) and two-lane (compare view) share this renderer; compare adds
// turn-alignment lines and the per-turn detour audit.
//
// Visual language (isomorphic to dsh-trace-compare, styled via styles/maze.css
// + tokens.css):
//   - solid main path: steps that advanced the task — duration capsules
//     filled by verdict color (answers are capsules too, tinted green);
//   - dashed detour arcs: error (red ✗) / dead-end (grey ·) / blind-retry
//     (amber ↻) steps, hanging off the nearest main step;
//   - sub-agent branches: aggregated nodes (purple) whose sub-bars are the
//     child's judged tool calls;
//   - idle folding: >20s of no activity collapses into a ⏸ seam while
//     ticks keep real wall-clock seconds;
//   - drag selects a range to zoom into (Grafana-style brush), Shift-drag
//     or a trackpad horizontal swipe pans, wheel zooms around the cursor,
//     double-click/button resets. Touch: one-finger horizontal drag
//     brushes (vertical drags stay native scrolls via touch-action),
//     two-finger pinch zooms and pans.

import { memo, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react'
import type {
  MazeData,
  MazeLane,
  MazeNode,
  MazeTool,
  MazeToolPhase,
  MazeVerdict,
} from '../../protocol/types'
import { axisTicks, buildFoldedAxis, formatDur, type FoldedAxis } from './axis'
import { Icon } from '../../lib/icons'
import { copyText, fmtDuration } from '../../lib/format'

// --- layout constants ---
const LANE_HEADER_H = 34 // lane header (model / title / stats)
const MAIN_H = 30 // main-path row height
const PAR_BAR_H = 8 // parallel tool sub-bar row height
const DETOUR_H = 30 // detour row height
const AXIS_H = 26 // bottom tick strip
const GAP_BAND_H = 16 // folded-seam caption row (reserved only when gaps exist)
const PAD_X = 12
const MIN_BAR_W = 5
// Viewport culling margin: off-screen nodes beyond this pixel slack don't even
// create React elements (they used to fully render and then return null INSIDE
// the component — hundreds of wasted component renders per pan/zoom frame on long
// sessions). Sized generously so a sub-agent's side label (up to ~300px wide) is
// painted before it scrolls into view, avoiding label pop-in.
const CULL_MARGIN = 320

// Touch devices have no hover; hover cards stick on tap there, so node
// hover handlers check this first (tap still opens the detail panel).
const CAN_HOVER = typeof window !== 'undefined' && window.matchMedia('(hover: hover)').matches

const VERDICT_META: Record<MazeVerdict, { cls: string; label: string }> = {
  ok: { cls: 'v-ok', label: 'OK' },
  answer: { cls: 'v-answer', label: 'Answer' },
  error: { cls: 'v-error', label: 'Error' },
  deadend: { cls: 'v-deadend', label: 'Dead end' },
  retry: { cls: 'v-retry', label: 'No-op retry' },
  pending: { cls: 'v-pending', label: 'Pending' },
}

const TOOL_PHASE_LABEL: Record<MazeToolPhase, string> = {
  pending: 'Pending',
  awaiting_approval: 'Awaiting approval',
  queued: 'Queued',
  running: 'Running',
  awaiting_result: 'Awaiting result commit',
}

function toolEnd(t: MazeTool, stepEnd: number) {
  const end = t.e ?? (t.phase === 'running' ? stepEnd : null)
  return end === null ? null : Math.max(t.s, end)
}

interface HoverCard {
  x: number
  y: number
  title: string
  lines: string[]
}

interface SelectedNode {
  laneKey: string
  step: number
}

/** Parallel tool sub-bar rows a step occupies (waterfall convention: each
 * call sits at its own real span). */
function parRows(n: MazeNode): number {
  return n.tools.length > 1 ? n.tools.length : 0
}

/** Pack detours into rows greedily so detour nodes never overlap on the
 * axis. */
function packDetourRows(detours: MazeNode[]): number[] {
  const rowEnds: number[] = []
  return detours.map((d) => {
    for (let r = 0; r < rowEnds.length; r++) {
      if (rowEnds[r] <= d.s) {
        rowEnds[r] = d.e
        return r
      }
    }
    rowEnds.push(d.e)
    return rowEnds.length - 1
  })
}

function nodeMatches(n: MazeNode, q: string, failOnly: boolean): boolean {
  if (failOnly && n.v !== 'error' && n.v !== 'retry' && n.v !== 'deadend') return false
  if (!q) return true
  const hay = [
    n.label,
    n.rz_txt,
    n.why,
    ...n.tools.flatMap((t) => [t.name, t.args, t.args_full ?? '', t.res, t.res_full ?? '']),
  ]
    .join('\n')
    .toLowerCase()
  return hay.includes(q)
}

/** Estimated rendered width of a 10px label: CJK glyphs ~10px, ASCII ~6px. */
function estTextWidth(s: string): number {
  return [...s].reduce((w, ch) => w + (ch.charCodeAt(0) > 0xff ? 10 : 6), 0)
}

/** Ellipsize a label to fit a pixel budget (estimated). */
function fitLabel(s: string, budget: number): string {
  if (estTextWidth(s) <= budget) return s
  let w = 0
  let i = 0
  for (const ch of s) {
    w += ch.charCodeAt(0) > 0xff ? 10 : 6
    if (w > budget - 8) break
    i++
  }
  return s.slice(0, i) + '…'
}

// useRafState coalesces high-frequency setter calls (per-event pointer/wheel
// updates during pan/zoom/brush) into one state commit per animation frame —
// the whole SVG subtree re-renders at most once per frame during gestures,
// instead of once per raw input event (trackpads can fire >100/s).
function useRafState<S>(initial: S): [S, (v: S) => void] {
  const [state, setState] = useState(initial)
  const pendingRef = useRef<{ has: boolean; value: S }>({ has: false, value: initial })
  const rafRef = useRef<number | null>(null)
  useEffect(
    () => () => {
      if (rafRef.current !== null) cancelAnimationFrame(rafRef.current)
    },
    [],
  )
  const set = useCallback((v: S) => {
    pendingRef.current = { has: true, value: v }
    if (rafRef.current !== null) return // frame already pending: coalesce into the latest value
    rafRef.current = requestAnimationFrame(() => {
      rafRef.current = null
      const p = pendingRef.current
      if (!p.has) return
      p.has = false
      setState(p.value)
    })
  }, [])
  return [state, set]
}

function tokLabel(n: MazeNode): string {
  const parts: string[] = []
  if (n.rz_ms != null && n.rz_ms > 0) parts.push(`Reasoning ${fmtDuration(n.rz_ms)}`)
  if (n.rz_tok != null) parts.push(`${n.rz_tok} tok`)
  else if (n.rz > 0) parts.push(`${n.rz} reasoning segments`)
  if (n.out_tok != null) parts.push(`${n.out_tok} tok out`)
  return parts.join(' · ')
}

function nodeTitle(n: MazeNode): string {
  if (n.sub) return `⤴ ${n.label || 'Subagent'}`
  return `S${n.step} · Turn ${n.turn}`
}

/** Defensive normalization: tolerate null arrays from JSON (Go nil slices)
 * so every iteration site can trust the shape. */
function normalizeMaze(d: MazeData): MazeData {
  const normNode = (n: MazeNode): MazeNode => (n.tools ? n : { ...n, tools: [] })
  return {
    ...d,
    lanes: (d.lanes ?? []).map((l) => ({
      ...l,
      main: (l.main ?? []).map(normNode),
      detours: (l.detours ?? []).map(normNode),
    })),
  }
}

export const MazeView = memo(function MazeView({
  data: rawData,
  compare = false,
  onLocateStep,
}: {
  data: MazeData
  compare?: boolean
  onLocateStep?: (node: MazeNode) => void
}) {
  const data = useMemo(() => normalizeMaze(rawData), [rawData])
  const wrapRef = useRef<HTMLDivElement>(null)
  // win/brush are updated by per-event pointer/wheel handlers: rAF-coalesced
  // so a gesture costs one SVG re-render per frame, not one per input event.
  const [win, setWin] = useRafState<[number, number] | null>(null) // display-domain window; null = whole map
  const [hover, setHover] = useState<HoverCard | null>(null)
  // Measured hover-card size: the render pass clamps the card into the
  // canvas using its REAL size (the old code hardcoded a 240px guess while
  // the card can grow to 320px — so it overflowed the window's right edge).
  const tipRef = useRef<HTMLDivElement>(null)
  const [tipSize, setTipSize] = useState<{ w: number; h: number } | null>(null)
  const [selected, setSelected] = useState<SelectedNode | null>(null)
  const selectedNode = useMemo(() => {
    if (!selected) return null
    const lane = data.lanes.find((l) => l.key === selected.laneKey)
    return (
      lane?.main.find((n) => n.step === selected.step) ??
      lane?.detours.find((n) => n.step === selected.step)
    )
  }, [data, selected])
  const [failOnly, setFailOnly] = useState(false)
  const [query, setQuery] = useState('')
  const [showAudit, setShowAudit] = useState(false)
  const dragRef = useRef<
    | { mode: 'pan'; x: number; win: [number, number] }
    | { mode: 'brush'; x0: number; active: boolean; win: [number, number] }
    | null
  >(null)
  // Brush selection in canvas-relative pixels; non-null while a range drag
  // is past the click threshold.
  const [brush, setBrush] = useRafState<{ x0: number; x1: number } | null>(null)
  // A completed brush suppresses the trailing click so it doesn't select
  // whatever node happens to sit under the mouse-up point.
  const suppressClickRef = useRef(false)
  const [panning, setPanning] = useState(false)

  // Re-measure whenever the hovered node changes (content → size).
  useLayoutEffect(() => {
    if (!hover) return
    const el = tipRef.current
    if (!el) return
    const w = el.offsetWidth
    const h = el.offsetHeight
    setTipSize((prev) => (prev && prev.w === w && prev.h === h ? prev : { w, h }))
  }, [hover])

  // Esc closes the detail panel first. Capture phase + stopPropagation so
  // the keypress never reaches outer overlays (the compare view closes
  // itself on Esc only when no panel is open).
  useEffect(() => {
    if (!selectedNode) return
    const onKey = (e: KeyboardEvent) => {
      if (e.key !== 'Escape') return
      e.stopPropagation()
      setSelected(null)
    }
    window.addEventListener('keydown', onKey, true)
    return () => window.removeEventListener('keydown', onKey, true)
  }, [selectedNode])
  // Canvas pixel width, tracked with a ResizeObserver: x coordinates are
  // absolute pixels (no viewBox), so a container resize must re-render.
  const [canvasW, setCanvasW] = useState(800)
  // Cached canvas rect: nav/brush math only consumes x-coordinates (left /
  // width), and ResizeObserver catches the cases that change them (sidebar /
  // panel toggles, window resize) — pointerdown refreshes as a backstop. This
  // keeps getBoundingClientRect (a forced-layout read) off the per-event
  // wheel/pointermove hot path.
  const rectRef = useRef<DOMRect | null>(null)
  const getRect = useCallback(() => {
    const el = wrapRef.current
    if (!el) return null
    const r = rectRef.current ?? el.getBoundingClientRect()
    rectRef.current = r
    return r
  }, [])
  useEffect(() => {
    const el = wrapRef.current
    if (!el) return
    setCanvasW(el.clientWidth)
    rectRef.current = el.getBoundingClientRect()
    const ro = new ResizeObserver(() => {
      setCanvasW(el.clientWidth)
      rectRef.current = el.getBoundingClientRect()
    })
    ro.observe(el)
    return () => ro.disconnect()
  }, [])

  // Folded axis: every lane's activity ranges merge into one construction
  // (lanes share the same timeline).
  const axis: FoldedAxis = useMemo(() => {
    const ranges: [number, number][] = []
    for (const lane of data.lanes) {
      for (const n of [...lane.main, ...lane.detours]) {
        ranges.push([n.s, n.e])
        for (const t of n.tools) {
          const end = toolEnd(t, n.e)
          if (end !== null) ranges.push([t.s, end])
        }
      }
    }
    return buildFoldedAxis(ranges, data.tmax)
  }, [data])

  // Search debounce: input echoes immediately, while filtering/hit counts lag 150ms — nodeMatches'
  // haystack joins full tool args and return text; per-keystroke recompute stalls a frame per char on long runs.
  const [debouncedQuery, setDebouncedQuery] = useState('')
  useEffect(() => {
    const t = setTimeout(() => setDebouncedQuery(query), 150)
    return () => clearTimeout(t)
  }, [query])

  const q = debouncedQuery.trim().toLowerCase()
  const filtering = failOnly || q !== ''

  // Layout: each lane's height budget (header + main row + parallel
  // sub-bar area + detour rows).
  const layout = useMemo(() => {
    const lanes = data.lanes.map((lane) => {
      const maxPar = lane.main.reduce((m, n) => Math.max(m, parRows(n)), 0)
      const rows = packDetourRows(lane.detours)
      const detourRows = rows.length ? Math.max(...rows) + 1 : 0
      const parH = maxPar * PAR_BAR_H
      const h = LANE_HEADER_H + MAIN_H + parH + detourRows * DETOUR_H + 8
      // step → main-node index: O(1) lookup of a detour's attachNode anchor (previously each detour
      // node linearly scanned lane.main.find on every render — recomputed wholesale per pan/zoom frame)
      const byStep = new Map<number, MazeNode>()
      for (const n of lane.main) byStep.set(n.step, n)
      return { lane, rows, parH, h, detourRows, byStep }
    })
    // Dedicated caption row for folded-seam labels, between the lanes and
    // the tick strip — the only band guaranteed free of capsules and sub
    // labels. Reserved only when gaps exist.
    const bandH = axis.gaps.length > 0 ? GAP_BAND_H : 0
    const totalH = lanes.reduce((s, l) => s + l.h, 0) + bandH + AXIS_H
    return { lanes, totalH }
  }, [data, axis.gaps.length])

  const total = Math.max(axis.total, 1)
  const [dStart, dEnd] = win ?? [0, total]

  const toX = useCallback(
    (d: number, w: number) =>
      PAD_X + ((d - dStart) / Math.max(dEnd - dStart, 1e-6)) * (w - PAD_X * 2),
    [dStart, dEnd],
  )

  // React registers wheel handlers as passive, so an onWheel prop cannot
  // preventDefault — the canvas would scroll vertically while zooming.
  // Register a native non-passive listener instead: vertical wheel zooms
  // around the cursor, dominant horizontal deltas (trackpad swipe) pan;
  // vertical page scroll stays available via the scrollbar (tall lanes).
  const navRef = useRef<(clientX: number, deltaX: number, deltaY: number) => void>(() => {})
  navRef.current = (clientX, deltaX, deltaY) => {
    const rect = getRect()
    if (!rect) return
    const span = dEnd - dStart
    if (Math.abs(deltaX) > Math.abs(deltaY)) {
      // pan: positive deltaX (swipe left) advances the window forward
      const dd = (deltaX / Math.max(rect.width - PAD_X * 2, 1)) * span
      let ns = dStart + dd
      let ne = dEnd + dd
      if (ns < 0) {
        ne -= ns
        ns = 0
      }
      if (ne > total) {
        ns -= ne - total
        ne = total
      }
      if (ns <= 0 && ne >= total) setWin(null)
      else setWin([ns, ne])
      return
    }
    const frac = Math.min(Math.max((clientX - rect.left - PAD_X) / (rect.width - PAD_X * 2), 0), 1)
    const center = dStart + frac * span
    const scale = deltaY > 0 ? 1.25 : 0.8
    let ns = center - (center - dStart) * scale
    let ne = center + (dEnd - center) * scale
    if (ne - ns < 0.5) return // finest zoom: 0.5 display seconds
    if (ne - ns >= total) {
      setWin(null)
      return
    }
    ns = Math.max(0, ns)
    ne = Math.min(total, ne)
    setWin([ns, ne])
  }
  useEffect(() => {
    const el = wrapRef.current
    if (!el) return
    const handler = (e: WheelEvent) => {
      e.preventDefault()
      navRef.current(e.clientX, e.deltaX, e.deltaY)
    }
    el.addEventListener('wheel', handler, { passive: false })
    return () => el.removeEventListener('wheel', handler)
  }, [])

  // Pointer-based navigation: one handler set covers mouse and touch.
  // Pointer capture on the canvas keeps the gesture ours even when the
  // pointer leaves the element mid-drag.
  const pointersRef = useRef(new Map<number, number>()) // pointerId → clientX
  const pinchRef = useRef<{ d: number; mid: number } | null>(null)

  // Capture must NOT happen on pointerdown: while captured, the trailing
  // click retargets to the canvas and node onClick handlers never fire.
  // Defer capture until the gesture proves to be a brush/pan/pinch.
  const capturePointer = (e: React.PointerEvent) => {
    try {
      e.currentTarget.setPointerCapture(e.pointerId)
    } catch {
      // Synthetic events in tests: capture is a best-effort robustness
      // aid, never worth breaking the gesture.
    }
  }

  const onPointerDown = useCallback(
    (e: React.PointerEvent) => {
      if (e.pointerType === 'mouse' && e.button !== 0) return
      suppressClickRef.current = false
      pointersRef.current.set(e.pointerId, e.clientX)
      if (pointersRef.current.size === 2) {
        // Second finger down: abandon any brush/pan, switch to pinch.
        // Unambiguous gesture intent — capture both fingers now.
        dragRef.current = null
        setBrush(null)
        setPanning(false)
        capturePointer(e)
        const firstId = [...pointersRef.current.keys()][0]
        if (firstId !== undefined && firstId !== e.pointerId) {
          try {
            e.currentTarget.setPointerCapture(firstId)
          } catch {
            /* best-effort, see capturePointer */
          }
        }
        const [a, b] = [...pointersRef.current.values()]
        pinchRef.current = { d: Math.abs(b - a), mid: (a + b) / 2 }
        return
      }
      if (e.pointerType === 'mouse' && e.shiftKey) {
        // Shift-drag pans: unambiguous drag intent, capture immediately.
        capturePointer(e)
        dragRef.current = { mode: 'pan', x: e.clientX, win: [dStart, dEnd] }
        setPanning(true)
        return
      }
      const rect = e.currentTarget.getBoundingClientRect()
      rectRef.current = rect // gesture start: refresh the cache, later reads go through getRect
      dragRef.current = {
        mode: 'brush',
        x0: e.clientX - rect.left,
        active: false,
        win: [dStart, dEnd],
      }
    },
    [dStart, dEnd],
  )
  const onPointerMove = useCallback(
    (e: React.PointerEvent) => {
      if (!pointersRef.current.has(e.pointerId)) return
      pointersRef.current.set(e.pointerId, e.clientX)
      // Pinch: iterative zoom (distance ratio) + pan (midpoint travel)
      // around the midpoint's domain point.
      if (pinchRef.current && pointersRef.current.size >= 2) {
        const rect = getRect()
        if (!rect) return
        const [a, b] = [...pointersRef.current.values()]
        const d = Math.abs(b - a)
        if (d < 1) return
        const mid = (a + b) / 2
        const prev = pinchRef.current
        pinchRef.current = { d, mid }
        const w = Math.max(rect.width - PAD_X * 2, 1)
        const span = dEnd - dStart
        let ns = dStart - ((mid - prev.mid) / w) * span
        let ne = dEnd - ((mid - prev.mid) / w) * span
        const scale = prev.d / d
        const frac = Math.min(Math.max((mid - rect.left - PAD_X) / w, 0), 1)
        const center = ns + frac * (ne - ns)
        ns = center - (center - ns) * scale
        ne = center + (ne - center) * scale
        if (ne - ns < 0.5) return
        if (ne - ns >= total) {
          setWin(null)
          return
        }
        setWin([Math.max(0, ns), Math.min(total, ne)])
        return
      }
      const drag = dragRef.current
      if (!drag) return
      if (drag.mode === 'pan') {
        const dd =
          ((e.clientX - drag.x) / Math.max(canvasW - PAD_X * 2, 1)) * (drag.win[1] - drag.win[0])
        let ns = drag.win[0] - dd
        let ne = drag.win[1] - dd
        if (ns < 0) {
          ne -= ns
          ns = 0
        }
        if (ne > total) {
          ns -= ne - total
          ne = total
        }
        if (ns <= 0 && ne >= total) setWin(null)
        else setWin([Math.max(0, ns), Math.min(total, ne)])
        return
      }
      // brush: a sub-threshold drag is still a click (node select)
      const rect = getRect()
      if (!rect) return
      const x1 = e.clientX - rect.left
      if (!drag.active && Math.abs(x1 - drag.x0) < 4) return
      if (!drag.active) {
        drag.active = true
        capturePointer(e) // drag proven: keep the gesture ours off-canvas
        setHover(null) // don't leave a tooltip stuck under the selection
      }
      setBrush({ x0: drag.x0, x1 })
    },
    [dStart, dEnd, total, canvasW],
  )
  const endDrag = useCallback((e: React.PointerEvent) => {
    pointersRef.current.delete(e.pointerId)
    if (pinchRef.current) {
      // A lifted finger ends the pinch; the remaining finger stays inert
      // until it lifts too (its drag was cancelled when the pinch began).
      if (pointersRef.current.size < 2) pinchRef.current = null
      return
    }
    const drag = dragRef.current
    dragRef.current = null
    setPanning(false)
    if (!drag || drag.mode !== 'brush') return
    setBrush(null)
    if (!drag.active) return // plain click: let node click handlers run
    suppressClickRef.current = true
    const rect = getRect()
    if (!rect) return
    const w = Math.max(rect.width - PAD_X * 2, 1)
    const span = drag.win[1] - drag.win[0]
    const toD = (px: number) => drag.win[0] + Math.min(Math.max((px - PAD_X) / w, 0), 1) * span
    const lo = toD(Math.min(drag.x0, e.clientX - rect.left))
    const hi = toD(Math.max(drag.x0, e.clientX - rect.left))
    if (hi - lo < 0.5) return // accidental micro-drag: keep the window
    setWin([lo, hi])
  }, [])

  // Time span covered by the in-progress brush, shown on the selection.
  const brushLabel = useMemo(() => {
    if (!brush) return ''
    const rect = getRect()
    if (!rect) return ''
    const w = Math.max(rect.width - PAD_X * 2, 1)
    const span = dEnd - dStart
    const toD = (px: number) => dStart + Math.min(Math.max((px - PAD_X) / w, 0), 1) * span
    const lo = toD(Math.min(brush.x0, brush.x1))
    const hi = toD(Math.max(brush.x0, brush.x1))
    return formatDur(hi - lo)
  }, [brush, dStart, dEnd, getRect])

  const ticks = useMemo(
    () => axisTicks(axis, dStart, dEnd, 50, canvasW - PAD_X * 2),
    [axis, dStart, dEnd, canvasW],
  )

  // Turn-alignment lines (two lanes): turns present on both sides link
  // their closing main nodes.
  const alignments = useMemo(() => {
    if (!compare || data.lanes.length !== 2) return []
    const endByTurn = (lane: MazeLane) => {
      const m = new Map<number, MazeNode>()
      for (const n of lane.main) m.set(n.turn, n)
      return m
    }
    const a = endByTurn(data.lanes[0])
    const b = endByTurn(data.lanes[1])
    const detourCount = (lane: MazeLane, turn: number) =>
      lane.detours.filter((d) => d.turn === turn).length
    const out: { turn: number; e1: number; e2: number; d1: number; d2: number }[] = []
    for (const [turn, n1] of a) {
      const n2 = b.get(turn)
      if (!n2) continue
      out.push({
        turn,
        e1: n1.e,
        e2: n2.e,
        d1: detourCount(data.lanes[0], turn),
        d2: detourCount(data.lanes[1], turn),
      })
    }
    return out.sort((x, y) => x.turn - y.turn)
  }, [compare, data.lanes])

  // Precomputed matches: while a filter is active, decide every node's hit/miss in one pass
  // (key: lane:step), leaving the render hot path a plain Set lookup; previously each node re-ran
  // nodeMatches' haystack join on every render (each pan/zoom frame). hitCount derives from the same pass.
  const { dimSet, hitCount } = useMemo(() => {
    if (!filtering) return { dimSet: null, hitCount: -1 }
    let hits = 0
    const dim = new Set<string>()
    for (const lane of data.lanes) {
      for (const node of [...lane.main, ...lane.detours]) {
        if (nodeMatches(node, q, failOnly)) hits++
        else dim.add(lane.key + ':' + node.step)
      }
    }
    return { dimSet: dim, hitCount: hits }
  }, [data, q, failOnly, filtering])
  const isDim = (laneKey: string, step: number) => dimSet?.has(laneKey + ':' + step) ?? false

  const svgW = canvasW

  // Folded-seam labels: one per visible gap, x-clamped into the canvas and
  // thinned against each other so dense idle periods don't paint a row of
  // overlapping text. The seam rect always carries a <title> tooltip as
  // the fallback for skipped labels.
  const gapMarks = useMemo(() => {
    const GAP_LABEL_MIN_SPACING = 12
    let lastRight = -Infinity
    return axis.gaps.map((g) => {
      const x1 = toX(g.dStart, svgW)
      const x2 = toX(g.dEnd, svgW)
      const label = `⏸ ${formatDur(g.skipped)} skipped`
      if (x2 < 0 || x1 > svgW) return { x1, x2, label, cx: 0, show: false }
      const w = estTextWidth(label)
      const lo = PAD_X + w / 2
      const hi = svgW - PAD_X - w / 2
      const cx = lo <= hi ? Math.min(Math.max((x1 + x2) / 2, lo), hi) : svgW / 2
      const show = cx - w / 2 >= lastRight + GAP_LABEL_MIN_SPACING
      if (show) lastRight = cx + w / 2
      return { x1, x2, label, cx, show }
    })
  }, [axis, toX, svgW])

  let laneY = 0

  return (
    <div className="maze-wrap">
      <div className="maze-toolbar">
        <span className="maze-legend">
          <i className="lg v-ok" /> Main path
          <i className="lg v-answer" /> Answer
          <i className="lg v-error" /> Error
          <i className="lg v-deadend" /> Dead end
          <i className="lg v-retry" /> Retry
          <i className="lg v-sub" /> Subagent
        </span>
        <span className="maze-toolbar-right">
          <label className={'maze-filter' + (failOnly ? ' is-on' : '')}>
            <input
              type="checkbox"
              checked={failOnly}
              onChange={(e) => setFailOnly(e.target.checked)}
            />
            Errors/retries only
          </label>
          <input
            className="maze-search"
            type="search"
            placeholder="Search commands/results…"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
          />
          {hitCount >= 0 && <span className="maze-hits">{hitCount} hits</span>}
          {compare && (
            <button
              type="button"
              className={'maze-btn' + (showAudit ? ' is-on' : '')}
              title="Per-turn audit of branch differences between the two lanes"
              onClick={() => setShowAudit((v) => !v)}
            >
              Branch audit
            </button>
          )}
          <button
            type="button"
            className="maze-btn"
            title="Reset zoom"
            onClick={() => setWin(null)}
          >
            ⤢ Full view
          </button>
        </span>
      </div>

      <div className="maze-body">
        <div
          ref={wrapRef}
          className={'maze-canvas' + (panning ? ' is-panning' : '')}
          onPointerDown={onPointerDown}
          onPointerMove={onPointerMove}
          onPointerUp={endDrag}
          onPointerCancel={endDrag}
          onClickCapture={(e) => {
            if (!suppressClickRef.current) return
            suppressClickRef.current = false
            e.stopPropagation()
            e.preventDefault()
          }}
          onMouseLeave={() => setHover(null)}
          onDoubleClick={(e) => {
            if (e.target === e.currentTarget || (e.target as Element).tagName === 'svg')
              setWin(null)
          }}
        >
          <svg width="100%" height={layout.totalH} className="maze-svg">
            {/* folded seams: the label lives in the dedicated caption row
                above the tick strip (reserved via GAP_BAND_H), so it can
                never collide with lane headers, capsules or sub labels */}
            {gapMarks.map((g, i) =>
              g.x2 < 0 || g.x1 > svgW ? null : (
                <g key={'gap' + i} className="maze-gap">
                  <rect
                    x={g.x1}
                    y={0}
                    width={Math.max(g.x2 - g.x1, 2)}
                    height={layout.totalH - AXIS_H}
                  >
                    <title>{g.label}</title>
                  </rect>
                  {g.show && (
                    <text x={g.cx} y={layout.totalH - AXIS_H - GAP_BAND_H + 12} textAnchor="middle">
                      {g.label}
                    </text>
                  )}
                </g>
              ),
            )}
            {/* ticks */}
            {ticks.map((tk, i) => {
              const tx = toX(tk.d, svgW)
              // Labels are centered on their tick: clamp the text (not the
              // tick line) into the canvas so the first/last label isn't
              // clipped by the SVG edge.
              const hw = estTextWidth(tk.label) / 2
              const lo = PAD_X + hw
              const hi = svgW - PAD_X - hw
              const cx = lo <= hi ? Math.min(Math.max(tx, lo), hi) : svgW / 2
              return (
                <g key={'tk' + i} className="maze-tick">
                  <line
                    x1={tx}
                    y1={layout.totalH - AXIS_H}
                    x2={tx}
                    y2={layout.totalH - AXIS_H + 6}
                  />
                  <text x={cx} y={layout.totalH - 8} textAnchor="middle">
                    {tk.label}
                  </text>
                </g>
              )
            })}
            {/* lanes */}
            {layout.lanes.map(({ lane, rows, parH, h, byStep }, li) => {
              const top = laneY
              laneY += h
              const mainY = top + LANE_HEADER_H + MAIN_H / 2
              const detourTop = top + LANE_HEADER_H + MAIN_H + parH + 4
              const st = lane.stats
              return (
                <g key={lane.key}>
                  {/* lane identity: the dot color ties the lane back to its
                      session picker in the compare header */}
                  {compare && (
                    <circle
                      cx={PAD_X + 4}
                      cy={top + 12}
                      r={4}
                      className={`maze-lane-dot lane-${li + 1}`}
                    />
                  )}
                  <text x={compare ? PAD_X + 14 : PAD_X} y={top + 16} className="maze-lane-title">
                    {lane.model || 'session'}
                    {lane.title ? ` · ${lane.title}` : ''}
                  </text>
                  <text x={svgW - PAD_X} y={top + 16} textAnchor="end" className="maze-lane-stats">
                    {st.steps} steps · {st.tools} tools · {st.detours} branches · {formatDur(st.t)}
                    {st.out_tok > 0 ? ` · ${st.in_tok + st.out_tok} tok` : ''}
                    {st.rz_ms ? ` · reasoning ${fmtDuration(st.rz_ms)}` : ''}
                  </text>
                  {/* main line */}
                  <line
                    x1={PAD_X}
                    y1={mainY}
                    x2={svgW - PAD_X}
                    y2={mainY}
                    className={`maze-mainline${compare ? ` lane-${li + 1}` : ''}`}
                  />
                  {/* main nodes (culled to the visible window + CULL_MARGIN) */}
                  {lane.main.map((n) => {
                    if (
                      toX(axis.map(n.s), svgW) > svgW + CULL_MARGIN ||
                      toX(axis.map(n.e), svgW) < -CULL_MARGIN
                    )
                      return null
                    // eslint-disable-next-line react/jsx-key -- key is set on the element below
                    return (
                      <MainNode
                        key={n.step}
                        n={n}
                        laneKey={lane.key}
                        y={mainY}
                        parH={parH}
                        axis={axis}
                        toX={toX}
                        svgW={svgW}
                        dim={isDim(lane.key, n.step)}
                        selected={selected?.laneKey === lane.key && selected.step === n.step}
                        onHover={setHover}
                        onSelect={setSelected}
                      />
                    )
                  })}
                  {/* detours (same culling as the main nodes) */}
                  {lane.detours.map((d, di) => {
                    if (
                      toX(axis.map(d.s), svgW) > svgW + CULL_MARGIN ||
                      toX(axis.map(d.e), svgW) < -CULL_MARGIN
                    )
                      return null
                    // eslint-disable-next-line react/jsx-key -- key is set on the element below
                    return (
                      <DetourNode
                        key={d.step}
                        n={d}
                        laneKey={lane.key}
                        row={rows[di]}
                        mainY={mainY}
                        detourTop={detourTop}
                        // attach may be missing (no mount step found: same semantics as the previous find miss)
                        attachNode={d.attach != null ? byStep.get(d.attach) : undefined}
                        axis={axis}
                        toX={toX}
                        svgW={svgW}
                        dim={isDim(lane.key, d.step)}
                        selected={selected?.laneKey === lane.key && selected.step === d.step}
                        onHover={setHover}
                        onSelect={setSelected}
                      />
                    )
                  })}
                  {/* turn-alignment lines (two lanes) */}
                  {compare &&
                    li === 0 &&
                    alignments.map((al) => {
                      // laneY already advanced to the second lane's top above.
                      const y1 = mainY
                      const y2 = laneY + LANE_HEADER_H + MAIN_H / 2
                      const x1 = toX(axis.map(al.e1), svgW)
                      const x2 = toX(axis.map(al.e2), svgW)
                      const dt = Math.abs(al.e2 - al.e1)
                      return (
                        <g key={'al' + al.turn} className="maze-align">
                          <line x1={x1} y1={y1} x2={x2} y2={y2} />
                          <text x={(x1 + x2) / 2} y={(y1 + y2) / 2 - 4} textAnchor="middle">
                            Turn {al.turn} · Δ{formatDur(dt)} · branches {al.d1}↔{al.d2}
                          </text>
                        </g>
                      )
                    })}
                </g>
              )
            })}
          </svg>
          {brush && (
            <div
              className="maze-brush"
              style={{
                left: Math.min(brush.x0, brush.x1),
                width: Math.abs(brush.x1 - brush.x0),
                top: wrapRef.current?.scrollTop ?? 0,
                height: wrapRef.current?.clientHeight ?? 0,
              }}
            >
              <span className="maze-brush-label">{brushLabel}</span>
            </div>
          )}
          {hover &&
            (() => {
              const wrap = wrapRef.current
              const cw = wrap?.clientWidth ?? canvasW
              const ch = wrap?.clientHeight ?? 0
              const tw = tipSize?.w ?? 0
              const th = tipSize?.h ?? 0
              // Clamp into the canvas: hug the left edge on overflow, flip
              // above the cursor near the bottom. hover.y is in canvas
              // CONTENT coordinates (scrollTop already folded in), so the
              // visible band is [scrollTop, scrollTop + clientHeight].
              const left = tw ? Math.max(4, Math.min(hover.x, cw - tw - 8)) : hover.x
              let top = hover.y
              if (th > 0 && ch > 0 && top + th > wrap!.scrollTop + ch - 8) {
                top = Math.max(wrap!.scrollTop + 4, hover.y - th - 24)
              }
              return (
                <div ref={tipRef} className="maze-tip" style={{ left, top }}>
                  <div className="maze-tip-title">{hover.title}</div>
                  {hover.lines.map((l, i) => (
                    <div key={i} className="maze-tip-line">
                      {l}
                    </div>
                  ))}
                </div>
              )
            })()}
        </div>

        {selectedNode && (
          <DetailPanel
            node={selectedNode}
            onClose={() => setSelected(null)}
            onLocateStep={onLocateStep}
          />
        )}
      </div>

      {compare && showAudit && (
        <DetourAudit lanes={data.lanes} onZoom={(s, e) => setWin([axis.map(s), axis.map(e)])} />
      )}
    </div>
  )
})

// --- main nodes ---

function barProps(
  n: MazeNode,
  axis: FoldedAxis,
  toX: (d: number, w: number) => number,
  svgW: number,
): { x: number; w: number } {
  const x1 = toX(axis.map(n.s), svgW)
  const x2 = toX(axis.map(n.e), svgW)
  return { x: x1, w: Math.max(x2 - x1, MIN_BAR_W) }
}

const MainNode = memo(function MainNode({
  n,
  laneKey,
  y,
  parH,
  axis,
  toX,
  svgW,
  dim,
  selected,
  onHover,
  onSelect,
}: {
  n: MazeNode
  laneKey: string
  y: number
  parH: number
  axis: FoldedAxis
  toX: (d: number, w: number) => number
  svgW: number
  dim: boolean
  selected: boolean
  onHover: (h: HoverCard | null) => void
  onSelect: (s: SelectedNode | null) => void
}) {
  const meta = VERDICT_META[n.v] ?? VERDICT_META.ok
  const { x, w } = barProps(n, axis, toX, svgW)
  if (x > svgW || x + w < 0) return null
  // Answer steps are duration capsules like any other main-path step —
  // they used to render as a fixed-size dot, which dropped the step's
  // wall-clock length entirely (a pure-chat session became a row of
  // identical dots). The verdict color (green) still sets them apart.
  // Fit the longest label first, fall back to the step id, then nothing —
  // estimated at ~6px/char (ASCII) plus 8px capsule padding.
  const full = `S${n.step}·${n.turn} ${formatDur(n.e - n.s)}`
  const short = `S${n.step}`
  const label = w >= full.length * 6 + 8 ? full : w >= short.length * 6 + 8 ? short : ''
  return (
    <g
      className={`maze-node main ${meta.cls}${n.live ? ' is-live' : ''}${dim ? ' is-dim' : ''}${selected ? ' is-selected' : ''}`}
      onMouseEnter={(e) => {
        if (!CAN_HOVER) return // touch: tap opens the detail panel instead
        // Tooltip is absolutely positioned in the scrolling canvas: account
        // for scrollTop or it lands above the cursor after scrolling.
        const canvas = e.currentTarget.closest('.maze-canvas') as HTMLElement | null
        if (!canvas) return
        const rect = canvas.getBoundingClientRect()
        onHover({
          // Raw cursor position + offset; the render pass clamps the card
          // into the canvas using its measured size.
          x: e.clientX - rect.left + 10,
          y: e.clientY - rect.top + 12 + canvas.scrollTop,
          title: `${nodeTitle(n)} · ${meta.label}`,
          lines: [
            `Took ${formatDur(n.e - n.s)}${n.retries ? ` · retry waits ×${n.retries}` : ''}`,
            tokLabel(n),
            n.tools.length > 0 ? `${n.tools.length} tool calls` : 'No tool calls (answer)',
            n.why || '',
          ].filter(Boolean),
        })
      }}
      onMouseLeave={() => onHover(null)}
      onClick={() => onSelect({ laneKey, step: n.step })}
    >
      <rect x={x} y={y - 9} width={w} height={18} rx={9} />
      {label && (
        <text x={x + w / 2} y={y + 3.5} textAnchor="middle" className="maze-node-label">
          {label}
        </text>
      )}
      {/* parallel tool sub-bars: with ≥2 calls, each sits at its real
          span below the capsule */}
      {n.tools.length > 1 &&
        n.tools.map((t, i) => {
          const end = toolEnd(t, n.e)
          if (end === null) return null
          const tx1 = toX(axis.map(t.s), svgW)
          const tx2 = toX(axis.map(end), svgW)
          const tm = VERDICT_META[t.v] ?? VERDICT_META.ok
          return (
            <rect
              key={t.call_id || i}
              className={`maze-parbar ${tm.cls}`}
              x={tx1}
              y={y + 12 + i * PAR_BAR_H}
              width={Math.max(tx2 - tx1, 3)}
              height={5}
              rx={2.5}
            />
          )
        })}
      {/* base tick marking that this step carries parallel sub-bars */}
      {parH > 0 && <rect className="maze-parbase" x={x} y={y + 10} width={w} height={2} />}
    </g>
  )
})

// --- detour nodes (dashed arc + return path) ---

const DetourNode = memo(function DetourNode({
  n,
  laneKey,
  row,
  mainY,
  detourTop,
  attachNode,
  axis,
  toX,
  svgW,
  dim,
  selected,
  onHover,
  onSelect,
}: {
  n: MazeNode
  laneKey: string
  row: number
  mainY: number
  detourTop: number
  attachNode?: MazeNode
  axis: FoldedAxis
  toX: (d: number, w: number) => number
  svgW: number
  dim: boolean
  selected: boolean
  onHover: (h: HoverCard | null) => void
  onSelect: (s: SelectedNode | null) => void
}) {
  const meta = VERDICT_META[n.v] ?? VERDICT_META.ok
  const { x, w } = barProps(n, axis, toX, svgW)
  if (x > svgW || x + w < 0) return null
  const y = detourTop + row * DETOUR_H + DETOUR_H / 2
  // Dashed arc: from the attach step's bottom edge curving down to the
  // detour's left edge; a return path bends back once the detour ends.
  const ax = attachNode ? toX(axis.map(attachNode.e), svgW) : PAD_X
  const ay = mainY + 10
  const path = `M ${ax} ${ay} C ${ax} ${y - 14}, ${x - 8} ${y - 14}, ${x} ${y}`
  const returnPath = `M ${x + w} ${y} C ${x + w + 6} ${y + 12}, ${ax + 6} ${y + 12}, ${ax} ${ay + 2}`
  const glyph = n.v === 'error' ? '✗' : n.v === 'deadend' ? '·' : n.v === 'retry' ? '↻' : ''
  const labelText = n.sub ? `⤴ ${n.label ?? ''}` : `S${n.step} ${glyph}`
  const estTextW = estTextWidth(labelText) + 8 // +8 capsule padding
  return (
    <g
      className={`maze-node detour ${meta.cls}${n.sub ? ' is-sub' : ''}${n.live ? ' is-live' : ''}${dim ? ' is-dim' : ''}${selected ? ' is-selected' : ''}`}
      onMouseEnter={(e) => {
        if (!CAN_HOVER) return // touch: tap opens the detail panel instead
        const canvas = e.currentTarget.closest('.maze-canvas') as HTMLElement | null
        if (!canvas) return
        const rect = canvas.getBoundingClientRect()
        onHover({
          // Raw cursor position + offset; the render pass clamps the card
          // into the canvas using its measured size.
          x: e.clientX - rect.left + 10,
          y: e.clientY - rect.top + 12 + canvas.scrollTop,
          title: `${nodeTitle(n)} · ${meta.label}`,
          lines: [
            n.sub
              ? `Subagent branch · ${n.tools.length} tool calls · ${formatDur(n.e - n.s)}`
              : `Took ${formatDur(n.e - n.s)}`,
            tokLabel(n),
            n.why || '',
          ].filter(Boolean),
        })
      }}
      onMouseLeave={() => onHover(null)}
      onClick={() => onSelect({ laneKey, step: n.step })}
    >
      <path d={path} className="maze-arc" />
      {!n.live && n.v !== 'ok' && <path d={returnPath} className="maze-arc return" />}
      <rect x={x} y={y - 8} width={w} height={16} rx={8} />
      {n.sub ? (
        // Sub-agent titles are far wider than any capsule: annotate beside
        // the bar — right side, flipping left near the canvas edge, and
        // ellipsizing when neither side fits.
        <SubLabel x={x} w={w} y={y} text={labelText} estW={estTextW} svgW={svgW} />
      ) : (
        w >= estTextW && (
          <text x={x + w / 2} y={y + 3.5} textAnchor="middle" className="maze-node-label">
            {labelText}
          </text>
        )
      )}
      {/* sub-agent node sub-bars: all of the child's judged tool calls */}
      {n.sub &&
        n.tools.slice(0, 24).map((t, i) => {
          const end = toolEnd(t, n.e)
          if (end === null) return null
          const tx1 = toX(axis.map(t.s), svgW)
          const tx2 = toX(axis.map(end), svgW)
          const tm = VERDICT_META[t.v] ?? VERDICT_META.ok
          return (
            <rect
              key={t.call_id || i}
              className={`maze-parbar ${tm.cls}`}
              x={tx1}
              y={y + 10 + (i % 3) * 6}
              width={Math.max(tx2 - tx1, 3)}
              height={4}
              rx={2}
            />
          )
        })}
    </g>
  )
})

// SubLabel renders a sub-agent title beside its bar: right side preferred,
// flipping left near the canvas edge, ellipsized when neither side fits.
const SubLabel = memo(function SubLabel({
  x,
  w,
  y,
  text,
  estW,
  svgW,
}: {
  x: number
  w: number
  y: number
  text: string
  estW: number
  svgW: number
}) {
  const spaceRight = svgW - PAD_X - (x + w + 6)
  const spaceLeft = x - 6 - PAD_X
  if (estW <= spaceRight) {
    return (
      <text x={x + w + 6} y={y + 3.5} className="maze-sub-label">
        {text}
      </text>
    )
  }
  if (estW <= spaceLeft) {
    return (
      <text x={x - 6} y={y + 3.5} textAnchor="end" className="maze-sub-label">
        {text}
      </text>
    )
  }
  // Neither side fits whole: take the wider side and ellipsize into it.
  if (spaceRight >= spaceLeft) {
    return (
      <text x={x + w + 6} y={y + 3.5} className="maze-sub-label">
        {fitLabel(text, Math.max(spaceRight, 0))}
      </text>
    )
  }
  return (
    <text x={x - 6} y={y + 3.5} textAnchor="end" className="maze-sub-label">
      {fitLabel(text, Math.max(spaceLeft, 0))}
    </text>
  )
})

// --- detail panel ---

const DetailPanel = memo(function DetailPanel({
  node,
  onClose,
  onLocateStep,
}: {
  node: MazeNode
  onClose: () => void
  onLocateStep?: (node: MazeNode) => void
}) {
  const meta = VERDICT_META[node.v] ?? VERDICT_META.ok
  return (
    <aside className="maze-detail">
      <div className="maze-detail-head">
        <span className={`maze-badge ${meta.cls}`}>{meta.label}</span>
        <span className="maze-detail-title">{nodeTitle(node)}</span>
        <span className="spacer" />
        <button type="button" className="icon-btn" title="Close" onClick={onClose}>
          <Icon name="xmark" />
        </button>
      </div>
      <div className="maze-detail-meta">
        <span>Took {formatDur(node.e - node.s)}</span>
        {node.retries ? <span>Model retries ×{node.retries}</span> : null}
        {tokLabel(node) && <span>{tokLabel(node)}</span>}
        {node.in_tok != null && <span>{node.in_tok} tok in</span>}
      </div>
      {node.why && <div className="maze-detail-why">{node.why}</div>}
      {onLocateStep &&
        !node.sub &&
        ((node.msg_seq != null && node.msg_seq > 0) || node.tools.length > 0) && (
          <button type="button" className="maze-btn maze-jump" onClick={() => onLocateStep(node)}>
            <Icon name="turn-down" /> Locate this step in the trace
          </button>
        )}
      {node.rz_txt && (
        <details className="maze-detail-rz">
          <summary>
            Reasoning summary ({node.rz} segments{node.rz_ms ? ` · ${fmtDuration(node.rz_ms)}` : ''}
            )
          </summary>
          <p>{node.rz_txt}</p>
        </details>
      )}
      <div className="maze-detail-tools">
        {node.tools.length === 0 && <div className="maze-detail-empty">No tool calls</div>}
        {node.tools.map((t, i) => (
          <ToolCard key={t.call_id || i} t={t} />
        ))}
      </div>
    </aside>
  )
})

const ToolCard = memo(function ToolCard({ t }: { t: MazeTool }) {
  const meta = VERDICT_META[t.v] ?? VERDICT_META.ok
  return (
    <div className={`maze-tool ${meta.cls}`}>
      <div className="maze-tool-head">
        <span className="maze-tool-name mono">{t.name}</span>
        {t.e != null && <span className="maze-tool-dur">{formatDur(t.dur)}</span>}
        <span className={`maze-badge sm ${meta.cls}`}>
          {(t.phase && TOOL_PHASE_LABEL[t.phase]) || meta.label}
        </span>
      </div>
      {t.args_full && (
        <div className="maze-tool-block">
          <div className="maze-tool-block-head">
            <span>Args</span>
            <button
              type="button"
              className="icon-btn sm"
              title="Copy args"
              onClick={() => void copyText(t.args_full!)}
            >
              <Icon name="copy" />
            </button>
          </div>
          <pre className="mono">{t.args_full}</pre>
        </div>
      )}
      {(t.res_full || t.res) && (
        <div className="maze-tool-block">
          <div className="maze-tool-block-head">
            <span>Result</span>
            <button
              type="button"
              className="icon-btn sm"
              title="Copy result"
              onClick={() => void copyText(t.res_full || t.res)}
            >
              <Icon name="copy" />
            </button>
          </div>
          <pre className="mono">{t.res_full || t.res}</pre>
        </div>
      )}
      {t.why && <div className="maze-detail-why">{t.why}</div>}
      {t.child_id && <div className="maze-tool-child mono">⤴ Child session {t.child_id}</div>}
    </div>
  )
})

// --- per-turn detour audit (two-lane compare) ---

const DetourAudit = memo(function DetourAudit({
  lanes,
  onZoom,
}: {
  lanes: MazeLane[]
  onZoom: (s: number, e: number) => void
}) {
  if (lanes.length !== 2) return null
  const byTurn = (lane: MazeLane) => {
    const m = new Map<
      number,
      { n: number; t: number; by: Record<string, number>; s: number; e: number }
    >()
    for (const d of lane.detours) {
      const g = m.get(d.turn) ?? { n: 0, t: 0, by: {}, s: d.s, e: d.e }
      g.n++
      g.t += Math.max(0, d.e - d.s)
      g.by[d.v] = (g.by[d.v] ?? 0) + 1
      g.s = Math.min(g.s, d.s)
      g.e = Math.max(g.e, d.e)
      m.set(d.turn, g)
    }
    return m
  }
  const a = byTurn(lanes[0])
  const b = byTurn(lanes[1])
  const turns = [...new Set([...a.keys(), ...b.keys()])].sort((x, y) => x - y)
  const fmt = (g?: { n: number; t: number; by: Record<string, number> }) => {
    if (!g) return '—'
    const parts = [
      g.by.error ? `✗${g.by.error}` : '',
      g.by.retry ? `↻${g.by.retry}` : '',
      g.by.deadend ? `·${g.by.deadend}` : '',
    ].filter(Boolean)
    return `${g.n} branches ${formatDur(g.t)}${parts.length ? ` (${parts.join(' ')})` : ''}`
  }
  return (
    <div className="maze-audit">
      <div className="maze-audit-head">
        Per-turn branch audit (click a row to zoom into that turn)
      </div>
      <table>
        <thead>
          <tr>
            <th>Turn</th>
            <th>
              <i className="lane-dot lane-1" /> {lanes[0].model || 'Session 1'}
            </th>
            <th>
              <i className="lane-dot lane-2" /> {lanes[1].model || 'Session 2'}
            </th>
            <th>Δ</th>
          </tr>
        </thead>
        <tbody>
          {turns.map((turn) => {
            const ga = a.get(turn)
            const gb = b.get(turn)
            const dt = (gb?.t ?? 0) - (ga?.t ?? 0)
            const verdict =
              ga && gb
                ? dt > 0.5
                  ? `Session 2 took ${formatDur(dt)} longer`
                  : dt < -0.5
                    ? `Session 1 took ${formatDur(-dt)} longer`
                    : 'Even'
                : '— (absence is itself a signal)'
            const zs = Math.min(ga?.s ?? Infinity, gb?.s ?? Infinity)
            const ze = Math.max(ga?.e ?? 0, gb?.e ?? 0)
            return (
              <tr
                key={turn}
                onClick={() => Number.isFinite(zs) && onZoom(Math.max(0, zs - 5), ze + 5)}
              >
                <td>Turn {turn}</td>
                <td>{fmt(ga)}</td>
                <td>{fmt(gb)}</td>
                <td>{verdict}</td>
              </tr>
            )
          })}
        </tbody>
      </table>
    </div>
  )
})
