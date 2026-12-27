// Copyright (c) 2026 The Authors. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import AppKit
import SwiftUI

// MARK: - Maze: server-judged execution path with attached detours

//
// Port of the WebUI's execution-trace maze (webui/src/components/maze/
// MazeView.tsx + styles/maze.css): the session paints as a timeline of
// main-path duration capsules with dashed detour arcs hanging off them,
// an idle-folded time axis (gaps > 20s collapse into ⏸ seams), a tick
// strip, a drag-to-zoom brush, Shift-drag/trackpad pan, wheel zoom
// around the cursor, hover cards, and a right-side detail panel.
// Single-lane only — the WebUI's compare mode (two lanes, alignment
// lines, branch audit) has no desktop peer.

/// maze.css layout constants (MazeView.tsx).
private enum MazeMetrics {
    static let laneHeaderH: CGFloat = 34
    static let mainH: CGFloat = 30
    static let parBarH: CGFloat = 8
    static let detourH: CGFloat = 30
    static let axisH: CGFloat = 26
    static let gapBandH: CGFloat = 16
    static let padX: CGFloat = 12
    static let minBarW: CGFloat = 5
    /// Viewport culling margin (MazeView.tsx CULL_MARGIN).
    static let cullMargin: CGFloat = 320
    static let detailWidth: CGFloat = 340
}

extension MazeVerdict {
    /// maze.css verdict → token color (capsules, sub-bars, legend dots).
    var color: Color {
        switch self {
        case .ok: Theme.primary
        case .answer: Theme.info
        case .error: Theme.error
        case .deadend: Theme.muted
        case .retry: Theme.warning
        case .pending: Theme.pendingPlotFill
        }
    }

    var title: String {
        switch self {
        case .ok: "已完成"
        case .answer: "回复"
        case .error: "错误"
        case .deadend: "无结果"
        case .retry: "无效重试"
        case .pending: "待定"
        }
    }

    /// Text tints for neutral pills, separate from high-chroma plot fills.
    var badgeForeground: Color {
        switch self {
        case .ok: Theme.primaryText
        case .answer: Theme.infoText
        case .error: Theme.errorText
        case .deadend: Theme.muted
        case .retry: Theme.warningText
        case .pending: Theme.fg
        }
    }

    var plotLabelForeground: Color {
        switch self {
        case .answer, .error, .retry, .pending: Theme.onBrightFill
        case .ok: Theme.onAccent
        case .deadend: Theme.bg0
        }
    }
}

// MARK: - Scene layout

private struct MazeLaneLayout {
    let lane: MazeLane
    let top: CGFloat
    let height: CGFloat
    /// Max parallel tool sub-bar rows any main step occupies.
    let maxPar: Int
    /// Greedy row assignment for the lane's detours (never overlap).
    let detourRows: [Int]
    /// step → main-node lookup for a detour's attach anchor.
    let byStep: [Int: MazeNode]

    var mainY: CGFloat {
        top + MazeMetrics.laneHeaderH + MazeMetrics.mainH / 2
    }

    var detourTop: CGFloat {
        top + MazeMetrics.laneHeaderH + MazeMetrics.mainH + CGFloat(maxPar) * MazeMetrics.parBarH + 4
    }
}

/// Everything the canvas and the gesture handlers need, computed once
/// per (data, width, window) triple — mirroring MazeView.tsx's memos.
private struct MazeScene {
    let axis: MazeAxis
    let lanes: [MazeLaneLayout]
    let totalH: CGFloat
    let width: CGFloat
    let dStart: Double
    let dEnd: Double
    /// Wall-clock seconds elapsed since the data was fetched: live nodes'
    /// capsules keep growing between refetches (the desktop "now line") —
    /// the web only advances them on its 1s backstop refetch.
    let liveElapsed: Double

    init(data: MazeData, width: CGFloat, window: ClosedRange<Double>?, liveElapsed: Double = 0) {
        self.liveElapsed = max(0, liveElapsed)
        var ranges: [(Double, Double)] = []
        var tmax = data.tmax
        for lane in data.lanes {
            for node in lane.main + lane.detours {
                // Inline effectiveEnd: instance methods can't run until
                // every stored property is initialized.
                let e = node.live == true ? node.e + self.liveElapsed : node.e
                ranges.append((node.s, e))
                tmax = max(tmax, e)
                for tool in node.tools {
                    if let span = tool.executionSpan(asOf: e) {
                        ranges.append((span.lowerBound, span.upperBound))
                        tmax = max(tmax, span.upperBound)
                    }
                }
            }
        }
        axis = MazeAxis(ranges: ranges, tmax: tmax)

        let total = max(axis.total, 1)
        let clamped = window.map {
            max(0, min($0.lowerBound, total)) ... max(0, min($0.upperBound, total))
        }
        dStart = clamped?.lowerBound ?? 0
        dEnd = clamped?.upperBound ?? total
        self.width = width

        var top: CGFloat = 0
        var layouts: [MazeLaneLayout] = []
        for lane in data.lanes {
            let maxPar = lane.main.reduce(0) { max($0, $1.tools.count > 1 ? $1.tools.count : 0) }
            let rows = mazePackRows(lane.detours.map { (s: $0.s, e: $0.e) })
            let detourRowCount = (rows.max() ?? -1) + 1
            let height = MazeMetrics.laneHeaderH + MazeMetrics.mainH
                + CGFloat(maxPar) * MazeMetrics.parBarH
                + CGFloat(detourRowCount) * MazeMetrics.detourH + 8
            var byStep: [Int: MazeNode] = [:]
            for node in lane.main {
                byStep[node.step] = node
            }
            layouts.append(MazeLaneLayout(
                lane: lane, top: top, height: height, maxPar: maxPar,
                detourRows: rows, byStep: byStep,
            ))
            top += height
        }
        lanes = layouts
        let bandH: CGFloat = axis.gaps.isEmpty ? 0 : MazeMetrics.gapBandH
        totalH = top + bandH + MazeMetrics.axisH
    }

    /// Display-domain → canvas x (MazeView.tsx toX).
    func toX(_ d: Double) -> CGFloat {
        MazeMetrics.padX + CGFloat((d - dStart) / max(dEnd - dStart, 1e-6))
            * (width - MazeMetrics.padX * 2)
    }

    /// Canvas x → display-domain (brush/label math).
    func domain(atX x: CGFloat) -> Double {
        let w = max(width - MazeMetrics.padX * 2, 1)
        let frac = Double(min(max((x - MazeMetrics.padX) / w, 0), 1))
        return dStart + frac * (dEnd - dStart)
    }

    /// A node's effective end: live capsules grow with the wall clock
    /// between refetches.
    func effectiveEnd(_ node: MazeNode) -> Double {
        node.live == true ? node.e + liveElapsed : node.e
    }

    /// Duration-capsule rect for a node (MazeView.tsx barProps).
    func barProps(_ node: MazeNode) -> (x: CGFloat, w: CGFloat) {
        let x1 = toX(axis.map(node.s))
        let x2 = toX(axis.map(effectiveEnd(node)))
        return (x1, max(x2 - x1, MazeMetrics.minBarW))
    }
}

/// Hit target for click/hover: a node's capsule rect in canvas coordinates.
private struct MazeHitFrame {
    let node: MazeNode
    let rect: CGRect
}

private struct MazeHoverCard {
    let title: String
    let lines: [String]
}

/// Isolated observable holder for hover card state so per-pixel pointer
/// movement only re-renders `MazeHoverOverlay` instead of rebuilding
/// `MazeScene`, `dimSet`, and the canvas in `SessionMazeView.body`.
@MainActor
@Observable
private final class MazeHoverState {
    var current: (point: CGPoint, card: MazeHoverCard)?
}

/// Exact rendered width of a maze label, for the overflow-critical
/// fits (lane header, sub-agent title, hover card) where mazeEstTextWidth's
/// guess is not safe.
private func mazeMeasure(_ s: String, size: CGFloat,
                         weight: NSFont.Weight = .regular) -> CGFloat
{
    let font = NSFont.systemFont(ofSize: size, weight: weight)
    return ceil((s as NSString).size(withAttributes: [.font: font]).width)
}

/// Longest prefix of `s` (plus "…") whose MEASURED width fits the
/// budget; returns `s` untouched when it already fits.
private func mazeFitText(_ s: String, budget: CGFloat, size: CGFloat,
                         weight: NSFont.Weight = .regular) -> String
{
    if budget <= 0 {
        return ""
    }
    if mazeMeasure(s, size: size, weight: weight) <= budget {
        return s
    }
    let ellW = mazeMeasure("…", size: size, weight: weight)
    guard ellW <= budget else { return "" }
    var lo = 0
    var hi = s.count
    while lo < hi {
        let mid = (lo + hi + 1) / 2
        let prefix = String(s.prefix(mid))
        if mazeMeasure(prefix, size: size, weight: weight) + ellW <= budget {
            lo = mid
        } else {
            hi = mid - 1
        }
    }
    return String(s.prefix(lo)) + "…"
}

/// Throttles live hit-frame recomputation to match the 15fps TimelineView
/// so onContinuousHover stays accurate with growing live capsules without
/// rebuilding MazeScene on every 60-120 Hz pointer-move pixel.
@MainActor
private final class LiveMazeHitCache {
    private var lastBuiltAt: Date = .distantPast
    private var lastWidth: CGFloat = 0
    private var lastWindow: ClosedRange<Double>?
    private var lastFetchedAt: Date?
    private var cached: (frames: [MazeHitFrame], liveElapsed: Double) = ([], 0)

    func resolve(
        width: CGFloat,
        window: ClosedRange<Double>?,
        fetchedAt: Date?,
        build: () -> ([MazeHitFrame], Double),
    ) -> (frames: [MazeHitFrame], liveElapsed: Double) {
        let now = Date()
        let inputsChanged = width != lastWidth || window != lastWindow || fetchedAt != lastFetchedAt
        if inputsChanged || now.timeIntervalSince(lastBuiltAt) >= 1.0 / 15.0 {
            cached = build()
            lastBuiltAt = now
            lastWidth = width
            lastWindow = window
            lastFetchedAt = fetchedAt
        }
        return cached
    }
}

// MARK: - SessionMazeView

@MainActor
struct SessionMazeView: View {
    let store: SessionStore
    let mazeStore: MazeStore
    let isActive: Bool
    let locateInTrace: (TraceTarget) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selected: MazeNode?
    @State private var failOnly = false
    @State private var query = ""
    @State private var debouncedQuery = ""
    /// Display-domain zoom window; nil = whole map.
    @State private var window: ClosedRange<Double>?
    @State private var brush: (x0: CGFloat, x1: CGFloat)?
    @State private var dragState: DragState?
    @State private var pinchLast: CGFloat = 1
    @State private var hoverState = MazeHoverState()
    @State private var liveHitCache = LiveMazeHitCache()
    /// Vertical scroll offset of the maze content (wheel-driven; the
    /// content is taller than the viewport only on dense maps).
    @State private var scrollY: CGFloat = 0
    /// First-seen timestamp per "lane:step" — drives the ~150ms fade-in
    /// of freshly materialized nodes while the pulse ticker runs.
    @State private var firstSeen: [String: Date] = [:]
    @FocusState private var searchFocused: Bool

    private enum DragMode { case brush, pan }

    private struct DragState {
        let mode: DragMode
        let startX: CGFloat
        let window: ClosedRange<Double>
    }

    var body: some View {
        Group {
            if isActive {
                activeContent
            }
        }
        .task(id: query) {
            // Filtering joins full tool args/results, so debounce per-keystroke scans.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            debouncedQuery = query
        }
        .onChange(of: isActive) { _, active in
            if !active {
                searchFocused = false
                hoverState.current = nil
                brush = nil
                dragState = nil
                pinchLast = 1
            }
        }
        .onChange(of: mazeStore.fetchedAt) { _, _ in applySnapshot() }
    }

    private var activeContent: some View {
        VStack(spacing: 0) {
            if mazeStore.data == nil, let error = mazeStore.error {
                ContentUnavailableView("无法加载执行图", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
                    .overlay(alignment: .bottom) {
                        Button("重试") { refresh() }.padding(20)
                    }
            } else if let data = mazeStore.data {
                if data.lanes.isEmpty || data.lanes.allSatisfy({ $0.stats.steps == 0 }) {
                    ContentUnavailableView(
                        store.isBusy ? "正在生成执行图…" : LoomCopy.noExecution,
                        systemImage: "point.topleft.down.curvedto.point.bottomright.up",
                        description: Text(store.isBusy
                            ? "新步骤会随执行进度显示在这里。"
                            : "发送消息后，执行步骤会显示在图中。"),
                    )
                } else {
                    toolbar(data)
                    if let error = mazeStore.error {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(Theme.warningText)
                            Text("刷新执行图失败：\(error)")
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button("重试", action: refresh)
                                .buttonStyle(.link)
                        }
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Theme.warning.opacity(0.08))
                    }
                    Hairline(axis: .horizontal)
                    mazeBody(data)
                }
            } else {
                ProgressView("正在加载执行图…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg0)
        .onAppear { applySnapshot() }
    }

    private func refresh() {
        mazeStore.requestRefresh()
    }

    private func applySnapshot() {
        guard let fresh = mazeStore.data, let fetchedAt = mazeStore.fetchedAt else { return }
        for lane in fresh.lanes {
            for node in lane.main + lane.detours {
                let key = "\(lane.key):\(node.step)"
                if firstSeen[key] == nil {
                    firstSeen[key] = fetchedAt
                }
            }
        }
        if let selected {
            self.selected = fresh.lanes.first?.main.first { $0.step == selected.step }
                ?? fresh.lanes.first?.detours.first { $0.step == selected.step }
        }
    }

    // MARK: Toolbar (maze.css .maze-toolbar)

    private func toolbar(_ data: MazeData) -> some View {
        // CRITICAL: this row must never report a width beyond the
        // proposal. When its children can't compress (fixedSize / fixed
        // frames), the HStack reports their overflowing ideal width
        // upward (a .frame(maxWidth:) does NOT stop it — frames grow
        // with an oversized child): the VStack, and with it the
        // canvas's GeometryReader, then lays out WIDER than the window,
        // and every right-anchored canvas element (lane stats,
        // sub-agent titles, hover-card clamps) computes against the
        // inflated scene.width and spills past the window's right edge.
        // So the legend/toggle text TRUNCATES (.lineLimit(1), never
        // wraps mid-word or grows the row taller) while the functional
        // controls keep their full size via layoutPriority.
        ExecutionToolbar {
            legend
            Spacer(minLength: 8)
            Toggle("仅看异常", isOn: $failOnly)
                .help("突出显示错误、无结果和无效重试的步骤")
                .toggleStyle(.checkbox)
                .font(.system(size: Theme.textXs))
                .foregroundStyle(failOnly ? Theme.primaryText : Theme.muted)
                .layoutPriority(1)
            MiniSearchField(placeholder: "搜索命令或结果…", text: $query,
                            externalFocus: $searchFocused)
                .onExitCommand {
                    if !query.isEmpty {
                        query = ""
                    }
                    searchFocused = false
                }
                .layoutPriority(1)
            if filtering {
                let hits = hitCount(data)
                if hits >= 0 {
                    Text(LoomCopy.matchCount(hits))
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.primaryText)
                        .layoutPriority(1)
                }
            }
            GhostButton(.compact, action: refresh) {
                Image(systemName: "arrow.clockwise")
            }
            .help("刷新执行图")
            .accessibilityLabel("刷新执行图")
            .layoutPriority(1)
            CompactActionButton(
                title: "显示全图",
                systemImage: "arrow.up.left.and.arrow.down.right",
                help: "重置缩放，显示全图（⌘0）",
            ) { window = nil }
                .layoutPriority(1)
        }
    }

    private var legend: some View {
        HStack(spacing: 14) {
            legendItem(Theme.primary, "主路径")
            legendItem(MazeVerdict.answer.color, MazeVerdict.answer.title)
            legendItem(MazeVerdict.error.color, MazeVerdict.error.title)
            legendItem(MazeVerdict.deadend.color, MazeVerdict.deadend.title)
            legendItem(MazeVerdict.retry.color, MazeVerdict.retry.title)
            legendItem(Theme.purple, "子代理")
        }
        .font(.system(size: Theme.textXs))
        .foregroundStyle(Theme.muted)
    }

    private func legendItem(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 5).fill(color).frame(width: 10, height: 10)
            Text(label)
        }
        .help(label)
    }

    // MARK: Filtering (MazeView.tsx nodeMatches / dimSet)

    private var trimmedQuery: String {
        debouncedQuery.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private var filtering: Bool {
        failOnly || !trimmedQuery.isEmpty
    }

    private func nodeMatches(_ node: MazeNode) -> Bool {
        if failOnly, node.v != .error, node.v != .retry, node.v != .deadend {
            return false
        }
        let q = trimmedQuery
        if q.isEmpty {
            return true
        }
        var hay = [node.label ?? "", node.rzTxt ?? "", node.why ?? ""]
        for tool in node.tools {
            hay += [tool.name, tool.args, tool.argsFull ?? "", tool.res, tool.resFull ?? ""]
        }
        return hay.joined(separator: "\n").lowercased().contains(q)
    }

    /// Steps to dim while filtering ("lane:step"); nil when no filter is
    /// active. Mirrors MazeView.tsx's precomputed dimSet.
    private func dimSet(_ data: MazeData) -> Set<String>? {
        guard filtering else { return nil }
        var dim = Set<String>()
        for lane in data.lanes {
            for node in lane.main + lane.detours where !nodeMatches(node) {
                dim.insert("\(lane.key):\(node.step)")
            }
        }
        return dim
    }

    private func hitCount(_ data: MazeData) -> Int {
        guard filtering else { return -1 }
        var hits = 0
        for lane in data.lanes {
            for node in lane.main + lane.detours where nodeMatches(node) {
                hits += 1
            }
        }
        return hits
    }

    // MARK: Canvas

    private func currentScene(data: MazeData, width: CGFloat, hasLive: Bool, fallback: MazeScene) -> MazeScene {
        guard hasLive else { return fallback }
        let elapsed = mazeStore.fetchedAt.map { Date().timeIntervalSince($0) } ?? 0
        return MazeScene(data: data, width: width, window: window, liveElapsed: elapsed)
    }

    private func mazeBody(_ data: MazeData) -> some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 80)
            let scene = MazeScene(data: data, width: width, window: window)
            let frames = hitFrames(scene)
            let dimmed = dimSet(data)
            let hasLive = data.lanes.contains { ($0.main + $0.detours).contains { $0.live == true } }
            let resolveScene = { currentScene(data: data, width: width, hasLive: hasLive, fallback: scene) }
            let overflow = max(0, scene.totalH - geo.size.height)
            let offsetY = min(max(scrollY, 0), overflow)
            ZStack(alignment: .topLeading) {
                // Vertical scrolling is state-driven (scrollY + offset)
                // rather than a ScrollView: one WheelCapture layer then
                // owns EVERY scroll event and picks the desktop-natural
                // meaning — vertical scrolls when the map overflows,
                // ⌘+wheel always zooms, pinch zooms, dominant-
                // horizontal pans — with no NSScrollView fighting back.
                ZStack(alignment: .topLeading) {
                    canvasLayer(data: data, scene: scene, dimmed: dimmed, hasLive: hasLive)
                    if let brush {
                        brushView(brush, scene: resolveScene())
                    }
                    MazeHoverOverlay(
                        hoverState: hoverState,
                        sceneWidth: scene.width - (selected != nil ? 340 : 0),
                        viewportH: geo.size.height,
                        offsetY: offsetY,
                    )
                }
                .frame(width: scene.width, height: max(scene.totalH, geo.size.height),
                       alignment: .topLeading)
                .contentShape(Rectangle())
                .gesture(dragGesture(resolveScene: resolveScene))
                .gesture(magnifyGesture(resolveScene: resolveScene))
                .onTapGesture(count: 2) { window = nil }
                .onTapGesture(count: 1) { point in
                    let activeFrames = hasLive ? hitFrames(resolveScene()) : frames
                    handleTap(point, frames: activeFrames)
                }
                .onContinuousHover(coordinateSpace: .local) { phase in
                    if hasLive {
                        let cached = liveHitCache.resolve(
                            width: width,
                            window: window,
                            fetchedAt: mazeStore.fetchedAt,
                            build: {
                                let liveScene = resolveScene()
                                return (hitFrames(liveScene), liveScene.liveElapsed)
                            },
                        )
                        handleHover(phase, frames: cached.frames, liveElapsed: cached.liveElapsed)
                    } else {
                        handleHover(phase, frames: frames, liveElapsed: 0)
                    }
                }
                .offset(y: -offsetY)
                .onChange(of: overflow) { _, nextOverflow in
                    if scrollY > nextOverflow {
                        scrollY = max(0, nextOverflow)
                    }
                }

                WheelCaptureView { event, point in
                    handleWheel(event, at: point, scene: resolveScene(), viewportH: geo.size.height)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if overflow > 0 {
                    scrollIndicator(totalH: scene.totalH, viewportH: geo.size.height,
                                    offsetY: offsetY)
                }

                if let selected {
                    detailPanel(selected)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .clipped()
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: selected?.step)
            .background {
                // ⌘0 reset zoom / ⌘+ & ⌘- zoom / ⌘F focus search (browser conventions).
                Button("显示全图") { window = nil }
                    .keyboardShortcut("0", modifiers: .command)
                    .opacity(0)
                    .frame(width: 0, height: 0)
                Button("放大执行图") {
                    let s = resolveScene()
                    zoomWindow(scene: s, scale: 0.75, centerX: s.width / 2)
                }
                .keyboardShortcut("=", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                Button("缩小执行图") {
                    let s = resolveScene()
                    zoomWindow(scene: s, scale: 1.33, centerX: s.width / 2)
                }
                .keyboardShortcut("-", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
            }
            .onReceive(NotificationCenter.default.publisher(for: .loomActivePaneFind)) { _ in
                guard isActive, ConfirmCenter.shared.current == nil else { return }
                searchFocused = true
            }
        }
    }

    /// Minimal overlay scrollbar (only while the map overflows).
    private func scrollIndicator(totalH: CGFloat, viewportH: CGFloat, offsetY: CGFloat) -> some View {
        let trackH = viewportH - 8
        let thumbH = max(24, trackH * viewportH / totalH)
        let travel = max(trackH - thumbH, 0)
        let fraction = totalH - viewportH > 0 ? offsetY / (totalH - viewportH) : 0
        return RoundedRectangle(cornerRadius: 3)
            .fill(Theme.bg3)
            .frame(width: 6, height: thumbH)
            .offset(y: 4 + travel * fraction)
            .padding(.trailing, 2)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private func canvasLayer(data: MazeData, scene: MazeScene, dimmed: Set<String>?,
                             hasLive: Bool) -> some View
    {
        if hasLive {
            TimelineView(.periodic(from: .now, by: 1.0 / 15)) { context in
                // Between refetches the live capsules keep growing with
                // the wall clock (the axis grows to match) instead of
                // freezing until the next server projection.
                let liveScene = MazeScene(
                    data: data, width: scene.width, window: window,
                    liveElapsed: mazeStore.fetchedAt.map { context.date.timeIntervalSince($0) } ?? 0,
                )
                mazeCanvas(scene: liveScene, dimmed: dimmed,
                           pulse: pulseValue(at: context.date), fadeNow: context.date)
            }
        } else {
            mazeCanvas(scene: scene, dimmed: dimmed, pulse: 1, fadeNow: nil)
        }
    }

    /// ~150ms opacity ramp for a freshly materialized node (web mounts
    /// nodes with a CSS transition). Only applied while the pulse
    /// ticker runs; settled maps render fully opaque.
    private func fade(lane: String, step: Int, now: Date?) -> Double {
        guard let now, let t0 = firstSeen["\(lane):\(step)"] else { return 1 }
        return min(1, max(0.05, now.timeIntervalSince(t0) / 0.15))
    }

    /// .maze-node.is-live pulse (1.6s ease-in-out, opacity 0.4…1.0).
    private func pulseValue(at date: Date) -> Double {
        let phase = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
        return 0.4 + 0.6 * (0.5 + 0.5 * sin(phase * 2 * .pi - .pi / 2))
    }

    private func mazeCanvas(scene: MazeScene, dimmed: Set<String>?, pulse: Double,
                            fadeNow: Date?) -> some View
    {
        Canvas { ctx, _ in
            drawGapSeams(ctx: ctx, scene: scene)
            drawTicks(ctx: ctx, scene: scene)
            for layout in scene.lanes {
                drawLaneHeader(ctx: ctx, layout: layout, scene: scene)
                drawMainline(ctx: ctx, layout: layout, scene: scene)
                for node in layout.lane.main {
                    drawMainNode(
                        ctx: ctx, node: node, layout: layout, scene: scene,
                        dim: dimmed?.contains("\(layout.lane.key):\(node.step)") ?? false,
                        pulse: pulse, fadeNow: fadeNow,
                    )
                }
                for (index, detour) in layout.lane.detours.enumerated() {
                    drawDetourNode(
                        ctx: ctx, node: detour, row: layout.detourRows[index],
                        layout: layout, scene: scene,
                        dim: dimmed?.contains("\(layout.lane.key):\(detour.step)") ?? false,
                        pulse: pulse, fadeNow: fadeNow,
                    )
                }
            }
        }
    }

    private func hitFrames(_ scene: MazeScene) -> [MazeHitFrame] {
        var frames: [MazeHitFrame] = []
        for layout in scene.lanes {
            for node in layout.lane.main {
                let (x, w) = scene.barProps(node)
                frames.append(MazeHitFrame(
                    node: node,
                    rect: CGRect(x: x, y: layout.mainY - 9, width: w, height: 18),
                ))
            }
            for (index, detour) in layout.lane.detours.enumerated() {
                let (x, w) = scene.barProps(detour)
                let y = layout.detourTop + CGFloat(layout.detourRows[index]) * MazeMetrics.detourH
                    + MazeMetrics.detourH / 2
                frames.append(MazeHitFrame(
                    node: detour,
                    rect: CGRect(x: x, y: y - 8, width: w, height: 16),
                ))
            }
        }
        return frames
    }

    // MARK: Canvas drawing — seams and ticks

    private func drawGapSeams(ctx: GraphicsContext, scene: MazeScene) {
        // One label per visible seam, x-clamped into the canvas and
        // thinned against each other (MazeView.tsx gapMarks).
        let minSpacing: CGFloat = 12
        var lastRight = -CGFloat.infinity
        for gap in scene.axis.gaps {
            let x1 = scene.toX(gap.dStart)
            let x2 = scene.toX(gap.dEnd)
            if x2 < 0 || x1 > scene.width {
                continue
            }
            var seam = ctx
            seam.opacity = 0.6
            seam.fill(
                Path(CGRect(x: x1, y: 0, width: max(x2 - x1, 2), height: scene.totalH - MazeMetrics.axisH)),
                with: .color(Theme.bg1),
            )
            let label = "⏸ 跳过空闲 \(formatElapsedTime(gap.skipped))"
            let w = mazeMeasure(label, size: 10)
            let lo = MazeMetrics.padX + w / 2
            let hi = scene.width - MazeMetrics.padX - w / 2
            let cx = lo <= hi ? min(max((x1 + x2) / 2, lo), hi) : scene.width / 2
            guard cx - w / 2 >= lastRight + minSpacing else { continue }
            lastRight = cx + w / 2
            ctx.draw(
                Text(label).font(.system(size: 10)).foregroundStyle(Theme.muted),
                at: CGPoint(x: cx, y: scene.totalH - MazeMetrics.axisH - MazeMetrics.gapBandH + 8),
                anchor: .center,
            )
        }
    }

    private func drawTicks(ctx: GraphicsContext, scene: MazeScene) {
        let ticks = scene.axis.ticks(
            dStart: scene.dStart, dEnd: scene.dEnd,
            pxWidth: Double(scene.width - MazeMetrics.padX * 2),
        )
        var lastLabelRight: CGFloat = -.greatestFiniteMagnitude
        for tick in ticks {
            let tx = scene.toX(tick.d)
            var line = Path()
            line.move(to: CGPoint(x: tx, y: scene.totalH - MazeMetrics.axisH))
            line.addLine(to: CGPoint(x: tx, y: scene.totalH - MazeMetrics.axisH + 6))
            ctx.stroke(line, with: .color(Theme.bg2), lineWidth: 1)
            // Labels are centered on their tick: clamp the text (not the
            // tick line) into the canvas so edge labels aren't clipped, and
            // skip labels that collide across folded idle seams.
            let hw = CGFloat(mazeEstTextWidth(tick.label)) / 2
            let lo = MazeMetrics.padX + hw
            let hi = scene.width - MazeMetrics.padX - hw
            let cx = lo <= hi ? min(max(tx, lo), hi) : scene.width / 2
            let left = cx - hw
            if left < lastLabelRight + 8 {
                continue
            }
            lastLabelRight = cx + hw
            ctx.draw(
                Text(tick.label).font(.system(size: 10)).foregroundStyle(Theme.muted),
                at: CGPoint(x: cx, y: scene.totalH - 12),
                anchor: .center,
            )
        }
    }

    // MARK: Canvas drawing — lanes

    private func drawLaneHeader(ctx: GraphicsContext, layout: MazeLaneLayout, scene: MazeScene) {
        let lane = layout.lane
        var title = lane.model ?? "会话"
        if let laneTitle = lane.title, !laneTitle.isEmpty {
            title += " · \(laneTitle)"
        }
        let st = lane.stats
        var stats = "\(st.steps) 步 · \(LoomCopy.toolCallCount(st.tools)) · \(st.detours) 个分支 · \(formatElapsedTime(st.t))"
        if st.outTok > 0 {
            stats += " · \(st.inTok + st.outTok) Token"
        }
        if let rzMs = st.rzMs, rzMs > 0 {
            stats += " · 推理 \(formatDuration(rzMs))"
        }
        // The title used to paint unbounded from the leading edge and,
        // on narrow canvases, straight over the trailing stats (the two
        // strings rendered on top of each other). Give the stats its
        // measured width on the right and ellipsize the title into what
        // remains; the stats itself ellipsizes as a last resort.
        let rowW = scene.width - MazeMetrics.padX * 2
        var statsW = mazeMeasure(stats, size: Theme.textXs)
        var fittedStats = stats
        if statsW > rowW {
            fittedStats = mazeFitText(stats, budget: rowW, size: Theme.textXs)
            statsW = mazeMeasure(fittedStats, size: Theme.textXs)
        }
        ctx.draw(
            Text(fittedStats).font(.system(size: Theme.textXs)).foregroundStyle(Theme.muted),
            at: CGPoint(x: scene.width - MazeMetrics.padX, y: layout.top + 12),
            anchor: .trailing,
        )
        let titleBudget = rowW - statsW - 16
        guard titleBudget > 32 else { return }
        let fittedTitle = mazeFitText(title, budget: titleBudget,
                                      size: Theme.textSm, weight: .semibold)
        ctx.draw(
            Text(fittedTitle)
                .font(.system(size: Theme.textSm, weight: .semibold))
                .foregroundStyle(Theme.fg),
            at: CGPoint(x: MazeMetrics.padX, y: layout.top + 12),
            anchor: .leading,
        )
    }

    private func drawMainline(ctx: GraphicsContext, layout: MazeLaneLayout, scene: MazeScene) {
        var line = Path()
        line.move(to: CGPoint(x: MazeMetrics.padX, y: layout.mainY))
        line.addLine(to: CGPoint(x: scene.width - MazeMetrics.padX, y: layout.mainY))
        ctx.stroke(line, with: .color(Theme.bg2), lineWidth: 2)
    }

    private func drawMainNode(
        ctx: GraphicsContext, node: MazeNode, layout: MazeLaneLayout,
        scene: MazeScene, dim: Bool, pulse: Double, fadeNow: Date?,
    ) {
        let (x, w) = scene.barProps(node)
        if x > scene.width + MazeMetrics.cullMargin || x + w < -MazeMetrics.cullMargin {
            return
        }
        let y = layout.mainY
        var c = ctx
        c.opacity = (dim ? 0.15 : 1) * (node.live == true ? pulse : 1)
            * fade(lane: layout.lane.key, step: node.step, now: fadeNow)
        let rect = CGRect(x: x, y: y - 9, width: w, height: 18)
        c.fill(Path(roundedRect: rect, cornerRadius: 9), with: .color(node.v.color))
        if selected?.step == node.step {
            c.stroke(Path(roundedRect: rect, cornerRadius: 9), with: .color(Theme.fg), lineWidth: 1.5)
        }
        // Fit the longest label first, fall back to the step id, then
        // nothing (MazeView.tsx MainNode).
        let duration = scene.effectiveEnd(node) - node.s
        let full = "S\(node.step)·\(node.turn) \(formatElapsedTime(duration))"
        let short = "S\(node.step)"
        let label = w >= CGFloat(mazeEstTextWidth(full)) + 8 ? full : (w >= CGFloat(mazeEstTextWidth(short)) + 8 ? short : "")
        if !label.isEmpty {
            c.draw(
                Text(label).font(.system(size: 10)).foregroundStyle(node.v.plotLabelForeground),
                at: CGPoint(x: x + w / 2, y: y),
                anchor: .center,
            )
        }
        // Reserve a row per call, but draw its bar only once it has run.
        if node.tools.count > 1 {
            for (i, tool) in node.tools.enumerated() {
                guard let span = tool.executionSpan(asOf: scene.effectiveEnd(node)) else { continue }
                let tx1 = scene.toX(scene.axis.map(span.lowerBound))
                let tx2 = scene.toX(scene.axis.map(span.upperBound))
                let bar = CGRect(
                    x: tx1, y: y + 12 + CGFloat(i) * MazeMetrics.parBarH,
                    width: max(tx2 - tx1, 3), height: 5,
                )
                c.fill(Path(roundedRect: bar, cornerRadius: 2.5), with: .color(tool.v.color))
            }
        }
        // Base tick marking that this lane carries parallel sub-bars.
        if layout.maxPar > 0 {
            c.fill(Path(CGRect(x: x, y: y + 10, width: w, height: 2)), with: .color(Theme.bg2))
        }
    }

    private func drawDetourNode(
        ctx: GraphicsContext, node: MazeNode, row: Int, layout: MazeLaneLayout,
        scene: MazeScene, dim: Bool, pulse: Double, fadeNow: Date?,
    ) {
        let (x, w) = scene.barProps(node)
        if x > scene.width + MazeMetrics.cullMargin || x + w < -MazeMetrics.cullMargin {
            return
        }
        let y = layout.detourTop + CGFloat(row) * MazeMetrics.detourH + MazeMetrics.detourH / 2
        // Dashed arc: from the attach step's bottom edge curving down to
        // the detour's left edge; a return path bends back once it ends.
        let attachNode = node.attach.flatMap { layout.byStep[$0] }
        let ax = attachNode.map { scene.toX(scene.axis.map(scene.effectiveEnd($0))) }
            ?? MazeMetrics.padX
        let ay = layout.mainY + 10
        let baseOpacity = (dim ? 0.15 : 1) * (node.live == true ? pulse : 1)
            * fade(lane: layout.lane.key, step: node.step, now: fadeNow)

        var arc = Path()
        arc.move(to: CGPoint(x: ax, y: ay))
        arc.addCurve(
            to: CGPoint(x: x, y: y),
            control1: CGPoint(x: ax, y: y - 14),
            control2: CGPoint(x: x - 8, y: y - 14),
        )
        var arcCtx = ctx
        arcCtx.opacity = baseOpacity * 0.8
        arcCtx.stroke(arc, with: .color(Theme.muted), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
        if node.live != true, node.v != .ok {
            var ret = Path()
            ret.move(to: CGPoint(x: x + w, y: y))
            ret.addCurve(
                to: CGPoint(x: ax, y: ay + 2),
                control1: CGPoint(x: x + w + 6, y: y + 12),
                control2: CGPoint(x: ax + 6, y: y + 12),
            )
            var retCtx = ctx
            retCtx.opacity = baseOpacity * 0.4
            retCtx.stroke(ret, with: .color(Theme.muted), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
        }

        let isSub = node.sub == true
        var c = ctx
        c.opacity = baseOpacity
        let rect = CGRect(x: x, y: y - 8, width: w, height: 16)
        c.fill(Path(roundedRect: rect, cornerRadius: 8),
               with: .color(isSub ? Theme.purple : node.v.color))
        if selected?.step == node.step {
            c.stroke(Path(roundedRect: rect, cornerRadius: 8), with: .color(Theme.fg), lineWidth: 1.5)
        }
        let glyph = node.v == .error ? "✗" : node.v == .deadend ? "·" : node.v == .retry ? "↻" : ""
        let labelText = isSub ? "⤴ \(node.label ?? "")" : "S\(node.step) \(glyph)"
        let estW = CGFloat(mazeEstTextWidth(labelText)) + 8 // +8 capsule padding
        if isSub {
            drawSubLabel(ctx: c, x: x, w: w, y: y, text: labelText, scene: scene)
        } else if w >= estW {
            c.draw(
                Text(labelText).font(.system(size: 10)).foregroundStyle(node.v.plotLabelForeground),
                at: CGPoint(x: x + w / 2, y: y),
                anchor: .center,
            )
        }
        // Sub-agent node sub-bars: all of the child's judged tool calls.
        if isSub {
            for (i, tool) in node.tools.prefix(24).enumerated() {
                guard let span = tool.executionSpan(asOf: scene.effectiveEnd(node)) else { continue }
                let tx1 = scene.toX(scene.axis.map(span.lowerBound))
                let tx2 = scene.toX(scene.axis.map(span.upperBound))
                let bar = CGRect(
                    x: tx1, y: y + 10 + CGFloat(i % 3) * 6,
                    width: max(tx2 - tx1, 3), height: 4,
                )
                c.fill(Path(roundedRect: bar, cornerRadius: 2), with: .color(tool.v.color))
            }
        }
    }

    /// Sub-agent titles annotate beside the bar: right side preferred,
    /// flipping left near the canvas edge, ellipsized when neither side
    /// fits (MazeView.tsx SubLabel). Widths are MEASURED, not estimated:
    /// mazeEstTextWidth's 6px/10px per-glyph guess underestimates wide
    /// glyph mixes (caps, emoji), and a "fits" verdict then drew the
    /// title past the canvas edge where the window clipped it.
    private func drawSubLabel(
        ctx: GraphicsContext, x: CGFloat, w: CGFloat, y: CGFloat,
        text: String, scene: MazeScene,
    ) {
        let spaceRight = scene.width - MazeMetrics.padX - (x + w + 6)
        let spaceLeft = x - 6 - MazeMetrics.padX
        let fullW = mazeMeasure(text, size: 10)
        let style = Text(text).font(.system(size: 10)).foregroundStyle(Theme.fg)
        if fullW <= spaceRight {
            ctx.draw(style, at: CGPoint(x: x + w + 6, y: y), anchor: .leading)
        } else if fullW <= spaceLeft {
            ctx.draw(style, at: CGPoint(x: x - 6, y: y), anchor: .trailing)
        } else if spaceRight >= spaceLeft {
            ctx.draw(
                Text(mazeFitText(text, budget: max(spaceRight, 0), size: 10))
                    .font(.system(size: 10)).foregroundStyle(Theme.fg),
                at: CGPoint(x: x + w + 6, y: y),
                anchor: .leading,
            )
        } else {
            ctx.draw(
                Text(mazeFitText(text, budget: max(spaceLeft, 0), size: 10))
                    .font(.system(size: 10)).foregroundStyle(Theme.fg),
                at: CGPoint(x: x - 6, y: y),
                anchor: .trailing,
            )
        }
    }

    // MARK: Gestures — brush zoom / Shift-drag pan / wheel / pinch

    private func dragGesture(resolveScene: @escaping () -> MazeScene) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .local)
            .onChanged { value in
                let scene = resolveScene()
                if dragState == nil {
                    let panning = NSEvent.modifierFlags.contains(.shift)
                    dragState = DragState(
                        mode: panning ? .pan : .brush,
                        startX: value.startLocation.x,
                        window: scene.dStart ... scene.dEnd,
                    )
                    hoverState.current = nil
                }
                guard let dragState else { return }
                switch dragState.mode {
                case .brush:
                    brush = (x0: dragState.startX, x1: value.location.x)
                case .pan:
                    // Content follows the pointer (web: ns = win0 - dd).
                    let span = dragState.window.upperBound - dragState.window.lowerBound
                    let w = max(scene.width - MazeMetrics.padX * 2, 1)
                    let dd = Double(value.location.x - dragState.startX) / Double(w) * span
                    panWindow(start: dragState.window, delta: dd, total: max(scene.axis.total, 1))
                }
            }
            .onEnded { value in
                let drag = dragState
                dragState = nil
                brush = nil
                guard let drag, drag.mode == .brush else { return }
                let lo = min(drag.startX, value.location.x)
                let hi = max(drag.startX, value.location.x)
                guard hi - lo >= 4 else { return } // micro-drag: keep the window
                let scene = resolveScene()
                let dLo = scene.domain(atX: lo)
                let dHi = scene.domain(atX: hi)
                guard dHi - dLo >= 0.5 else { return }
                window = dLo ... dHi
            }
    }

    private func magnifyGesture(resolveScene: @escaping () -> MazeScene) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                hoverState.current = nil
                let delta = value.magnification / pinchLast
                pinchLast = value.magnification
                guard delta != 1 else { return }
                let scene = resolveScene()
                zoomWindow(scene: scene, scale: 1 / delta, centerX: scene.width / 2)
            }
            .onEnded { _ in pinchLast = 1 }
    }

    private func handleWheel(_ event: NSEvent, at point: CGPoint, scene: MazeScene,
                             viewportH: CGFloat)
    {
        hoverState.current = nil
        let precise = event.hasPreciseScrollingDeltas
        let rawX = precise ? event.scrollingDeltaX : event.deltaX * 16
        let rawY = precise ? event.scrollingDeltaY : event.deltaY * 16
        // AppKit's scrollingDeltaX/Y already incorporate the OS Natural Scrolling
        // preference (scrolling down yields negative deltaY in both modes), so
        // converting to positive-down/positive-right scroll offsets unconditionally negates.
        let dx = -rawX
        let dy = -rawY
        // ⌘+wheel always zooms — the browser/editor convention.
        if event.modifierFlags.contains(.command) {
            guard dy != 0 else { return }
            zoomWindow(scene: scene, scale: pow(1.01, Double(dy)), centerX: point.x)
            return
        }
        if abs(dx) > abs(dy) {
            // Pan: positive deltaX (swipe left) advances the window forward.
            let span = scene.dEnd - scene.dStart
            let w = max(scene.width - MazeMetrics.padX * 2, 1)
            panWindow(start: scene.dStart ... scene.dEnd, delta: -Double(dx / w) * span,
                      total: max(scene.axis.total, 1))
            return
        }
        guard dy != 0 else { return }
        let overflow = scene.totalH - viewportH
        if overflow > 0 {
            // Dense maps overflow: vertical wheel scrolls (dy > 0 = down).
            scrollY = min(max(scrollY + dy, 0), overflow)
        } else {
            // The map fits: vertical wheel zooms around the cursor
            // (dy > 0 zooms out — web parity).
            zoomWindow(scene: scene, scale: pow(1.01, Double(dy)), centerX: point.x)
        }
    }

    private func panWindow(start: ClosedRange<Double>, delta: Double, total: Double) {
        var ns = start.lowerBound - delta
        var ne = start.upperBound - delta
        if ns < 0 {
            ne -= ns; ns = 0
        }
        if ne > total {
            ns -= ne - total; ne = total
        }
        ns = max(0, ns)
        ne = min(total, ne)
        if ns <= 0, ne >= total {
            window = nil
        } else {
            window = ns ... ne
        }
    }

    private func zoomWindow(scene: MazeScene, scale: Double, centerX: CGFloat) {
        let total = max(scene.axis.total, 1)
        let w = max(scene.width - MazeMetrics.padX * 2, 1)
        let frac = Double(min(max((centerX - MazeMetrics.padX) / w, 0), 1))
        let span = scene.dEnd - scene.dStart
        let center = scene.dStart + frac * span
        var ns = center - (center - scene.dStart) * scale
        var ne = center + (scene.dEnd - center) * scale
        if ne - ns < 0.5 {
            return
        } // finest zoom: 0.5 display seconds
        if ne - ns >= total {
            window = nil
            return
        }
        ns = max(0, ns)
        ne = min(total, ne)
        window = ns ... ne
    }

    private func handleTap(_ point: CGPoint, frames: [MazeHitFrame]) {
        // Later frames win: detours are appended after main nodes.
        if let hit = frames.last(where: { $0.rect.insetBy(dx: -3, dy: -3).contains(point) }) {
            selected = hit.node
        } else {
            selected = nil
        }
    }

    private func handleHover(_ phase: HoverPhase, frames: [MazeHitFrame], liveElapsed: Double = 0) {
        switch phase {
        case let .active(point):
            guard brush == nil else { return } // no tooltip stuck under the selection
            if let hit = frames.last(where: { $0.rect.insetBy(dx: -3, dy: -3).contains(point) }) {
                hoverState.current = (point: point, card: hoverCard(for: hit.node, liveElapsed: liveElapsed))
            } else if hoverState.current != nil {
                hoverState.current = nil
            }
        case .ended:
            if hoverState.current != nil {
                hoverState.current = nil
            }
        }
    }

    // MARK: Hover card (.maze-tip)

    private func hoverCard(for node: MazeNode, liveElapsed: Double = 0) -> MazeHoverCard {
        let elapsed = (node.live == true ? node.e + liveElapsed : node.e) - node.s
        var lines: [String] = []
        if node.sub == true {
            lines.append("子代理分支 · \(LoomCopy.toolCallCount(node.tools.count)) · \(formatElapsedTime(elapsed))")
        } else {
            var took = "用时 \(formatElapsedTime(elapsed))"
            if let retries = node.retries, retries > 0 {
                took += " · 等待重试 \(retries) 次"
            }
            lines.append(took)
        }
        let tok = tokLabel(node)
        if !tok.isEmpty {
            lines.append(tok)
        }
        if node.sub != true {
            lines.append(node.tools.isEmpty ? LoomCopy.noToolCalls : LoomCopy.toolCallCount(node.tools.count))
        }
        if let why = node.why, !why.isEmpty {
            lines.append(why)
        }
        return MazeHoverCard(title: "\(nodeTitle(node)) · \(node.v.title)", lines: lines)
    }

    // MARK: Brush (.maze-brush)

    private func brushView(_ brush: (x0: CGFloat, x1: CGFloat), scene: MazeScene) -> some View {
        let lo = min(brush.x0, brush.x1)
        let hi = max(brush.x0, brush.x1)
        let label = formatElapsedTime(scene.domain(atX: hi) - scene.domain(atX: lo))
        return ZStack(alignment: .top) {
            Rectangle().fill(Theme.highlight.opacity(0.16))
            Rectangle().fill(Theme.highlight).frame(width: 1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Rectangle().fill(Theme.highlight).frame(width: 1)
                .frame(maxWidth: .infinity, alignment: .trailing)
            Text(label)
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.highlightText)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .outlinedSurface(Theme.bg2, radius: Theme.radiusSm, border: Theme.bg0)
                .padding(.top, 4)
        }
        .frame(width: max(hi - lo, 1))
        .offset(x: lo)
        .allowsHitTesting(false)
    }

    // MARK: Detail panel (.maze-detail)

    private func detailPanel(_ node: MazeNode) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    StatusPill(title: node.v.title, foreground: node.v.badgeForeground)
                    Text(nodeTitle(node))
                        .font(.system(size: Theme.textMd, weight: .semibold))
                        .foregroundStyle(Theme.fg)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    GhostButton { selected = nil } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("关闭步骤详情")
                }
                detailMeta(node)
                if let why = node.why, !why.isEmpty {
                    MazeWhyBlock(text: why)
                }
                if node.sub != true, (node.msgSeq ?? 0) > 0 || !node.tools.isEmpty {
                    CompactActionButton(
                        title: "在时间线中定位",
                        systemImage: "arrow.turn.down.right",
                        help: "跳转到对应的工具调用或模型回复",
                    ) {
                        locateInTrace(TraceTarget(turn: node.turn, messageSequence: node.msgSeq, callIds: node.tools.map(\.callId)))
                    }
                }
                if let rzTxt = node.rzTxt, !rzTxt.isEmpty {
                    reasoningBlock(node, text: rzTxt)
                }
                if node.tools.isEmpty {
                    Text(LoomCopy.noToolCalls)
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                }
                ForEach(node.tools) { tool in
                    MazeToolCard(tool: tool, locateInTrace: node.sub == true || tool.callId.isEmpty ? nil : {
                        locateInTrace(TraceTarget(turn: node.turn, messageSequence: node.msgSeq, callIds: [tool.callId]))
                    })
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: MazeMetrics.detailWidth)
        .background(Theme.bg1)
        .overlay(alignment: .leading) { Hairline(axis: .vertical) }
        .shadow(color: .black.opacity(0.3), radius: 12, x: -2)
        // Esc closes the panel first (MazeView.tsx capture-phase handler).
        .background(
            Button("") { selected = nil }
                .keyboardShortcut(.escape, modifiers: [])
                .opacity(0)
                .frame(width: 0, height: 0),
        )
    }

    private func detailMeta(_ node: MazeNode) -> some View {
        var parts = ["用时 \(formatElapsedTime(node.e - node.s))"]
        if let retries = node.retries, retries > 0 {
            parts.append("模型重试 \(retries) 次")
        }
        let tok = tokLabel(node)
        if !tok.isEmpty {
            parts.append(tok)
        }
        if let inTok = node.inTok {
            parts.append("输入 \(inTok) Token")
        }
        return Text(parts.joined(separator: "  ·  "))
            .font(.system(size: Theme.textXs))
            .foregroundStyle(Theme.muted)
    }

    private func reasoningBlock(_ node: MazeNode, text: String) -> some View {
        var summary = "推理摘要（\(node.rz) 段"
        if let rzMs = node.rzMs, rzMs > 0 {
            summary += " · \(formatDuration(rzMs))"
        }
        summary += "）"
        return DisclosureGroup {
            let content = Text(text)
                .font(Theme.monoXs)
                .foregroundStyle(Theme.muted)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            ViewThatFits(in: .vertical) {
                content.fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    content.fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxHeight: 180)
        } label: {
            Text(summary)
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.primaryText)
        }
        .font(.system(size: Theme.textXs))
        .foregroundStyle(Theme.muted)
    }

    // MARK: Shared labels

    private func nodeTitle(_ node: MazeNode) -> String {
        if node.sub == true {
            let label = node.label ?? ""
            return "⤴ \(label.isEmpty ? "子代理" : label)"
        }
        return "步骤 \(node.step) · 第 \(node.turn) 轮"
    }

    private func tokLabel(_ node: MazeNode) -> String {
        var parts: [String] = []
        if let rzMs = node.rzMs, rzMs > 0 {
            parts.append("推理用时 \(formatDuration(rzMs))")
        }
        if let rzTok = node.rzTok {
            parts.append("推理 \(rzTok) Token")
        } else if node.rz > 0 {
            parts.append("\(node.rz) 段推理")
        }
        if let outTok = node.outTok {
            parts.append("输出 \(outTok) Token")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Isolated hover card overlay

private struct MazeHoverOverlay: View {
    let hoverState: MazeHoverState
    let sceneWidth: CGFloat
    let viewportH: CGFloat
    let offsetY: CGFloat

    @State private var cardSize: CGSize = .zero

    var body: some View {
        if let hover = hoverState.current {
            // Clamp into the canvas using the card's measured size: hug the
            // left edge on horizontal overflow, flip above the cursor when
            // the card would cross the visible bottom. hover.point is in
            // CONTENT coordinates, so the visible band is
            // [offsetY, offsetY + viewportH].
            // Before the first measurement lands (cardSize == .zero)
            // clamp against the card's max possible width — an unclamped
            // point.x + 10 flashed the card past the right edge for a frame.
            let cardW = cardSize.width > 0 ? cardSize.width : 320
            let maxX = max(4, sceneWidth - cardW - 8)
            let x = min(hover.point.x + 10, maxX)
            let bottomLimit = offsetY + viewportH - 8
            let rawY = hover.point.y + 12
            let y = (cardSize.height > 0 && rawY + cardSize.height > bottomLimit)
                ? max(offsetY + 4, hover.point.y - cardSize.height - 8)
                : rawY
            // .fixedSize() measures the IDEAL height with every Text on a
            // single line; a title/line that then wraps inside its 300pt
            // cap renders one line TALLER than the measured card, and the
            // last line spills past the card's bottom edge (verified with
            // an offscreen NSHostingView render). When any line must wrap,
            // pin the card to the 320pt cap so the wrapped height is
            // computed in a real layout pass; otherwise fixedSize hugs the
            // single-line content as before.
            // 298, not 300: bias toward the fixed-width branch — a false
            // trigger only widens the card slightly, a miss re-opens the
            // bottom spill.
            let needsWrap = mazeMeasure(hover.card.title, size: Theme.textXs, weight: .semibold) > 298
                || hover.card.lines.contains { mazeMeasure($0, size: Theme.textXs) > 298 }
            let card = VStack(alignment: .leading, spacing: 2) {
                Text(hover.card.title)
                    .font(.system(size: Theme.textXs, weight: .semibold))
                    .foregroundStyle(Theme.fg)
                    // Same cap as the body lines: long sub-agent titles used
                    // to size the card unboundedly (no clamp could save it).
                    .frame(maxWidth: 300, alignment: .leading)
                ForEach(Array(hover.card.lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                        .frame(maxWidth: 300, alignment: .leading)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .outlinedSurface(Theme.bg2, border: Theme.bg0)
            .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
            Group {
                if needsWrap {
                    card.frame(width: 320)
                } else {
                    card.fixedSize()
                }
            }
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { cardSize = proxy.size }
                        .onChange(of: proxy.size) { _, size in cardSize = size }
                        .onDisappear { cardSize = .zero }
                },
            )
            .offset(x: x, y: y)
            .allowsHitTesting(false)
        }
    }
}

// MARK: - Wheel capture (non-passive wheel listener equivalent)

/// Transparent overlay that claims ONLY scroll-wheel events — every other
/// event falls through to the SwiftUI content beneath (clicks, drags,
/// hover). The WebUI registers a native non-passive wheel listener for
/// the same reason: SwiftUI's ScrollView would otherwise scroll
/// vertically while zooming.
private struct WheelCaptureView: NSViewRepresentable {
    let onScroll: (NSEvent, CGPoint) -> Void

    func makeNSView(context _: Context) -> WheelCaptureNSView {
        let view = WheelCaptureNSView()
        view.onScroll = onScroll
        return view
    }

    func updateNSView(_ nsView: WheelCaptureNSView, context _: Context) {
        nsView.onScroll = onScroll
    }
}

private final class WheelCaptureNSView: NSView {
    var onScroll: ((NSEvent, CGPoint) -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard super.hitTest(point) != nil else { return nil }
        return NSApp.currentEvent?.type == .scrollWheel ? self : nil
    }

    override func scrollWheel(with event: NSEvent) {
        onScroll?(event, convert(event.locationInWindow, from: nil))
    }
}

// MARK: - Small components (maze.css)

/// .maze-detail-why: warning text on bg0.
private struct MazeWhyBlock: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: Theme.textXs))
            .foregroundStyle(Theme.warningText)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.bg0, in: RoundedRectangle(cornerRadius: Theme.radiusSm))
            .textSelection(.enabled)
    }
}

/// .maze-tool: a judged tool call — 3px verdict-colored left border,
/// mono args/result blocks with copy buttons.
private struct MazeToolCard: View {
    let tool: MazeTool
    var locateInTrace: (() -> Void)?

    private var statusTitle: String {
        switch tool.phase {
        case .pending: "待执行"
        case .awaitingApproval: LoomCopy.awaitingApproval
        case .autoReviewing: LoomCopy.autoReviewInProgress
        case .queued: "排队中"
        case .running: LoomCopy.running
        case .awaitingResult: "待回写"
        case nil: tool.v.title
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(tool.name)
                    .font(Theme.monoSm)
                    .foregroundStyle(Theme.fg)
                Spacer(minLength: 4)
                if tool.e != nil {
                    Text(formatElapsedTime(tool.dur))
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                }
                StatusPill(title: statusTitle, foreground: tool.v.badgeForeground)
                if let locateInTrace {
                    GhostButton(.compact, action: locateInTrace) {
                        Image(systemName: "scope")
                    }
                    .help("在时间线中定位此调用")
                    .accessibilityLabel("在时间线中定位 \(tool.name)")
                }
            }
            if let args = tool.argsFull, !args.isEmpty {
                MazeToolBlock(title: LoomCopy.toolArguments, text: args)
            }
            let result = tool.resFull ?? tool.res
            if !result.isEmpty {
                MazeToolBlock(title: LoomCopy.toolResult, text: result)
            }
            if let why = tool.why, !why.isEmpty {
                MazeWhyBlock(text: why)
            }
            if let child = tool.childId, !child.isEmpty {
                Text("⤴ 子代理会话 \(child)")
                    .font(Theme.monoXs)
                    .foregroundStyle(Theme.purpleText)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            Rectangle().fill(tool.v.color).frame(width: 3).allowsHitTesting(false)
        }
        .outlinedSurface(Theme.bg0, radius: Theme.radiusSm, clipped: true)
    }
}

/// .maze-tool-block: header (label + copy) over a mono pre block.
private struct MazeToolBlock: View {
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.muted)
                Spacer()
                GhostButton(.compact, action: copy) { Image(systemName: "doc.on.doc") }
                    .help("复制\(title)")
                    .accessibilityLabel("复制\(title)")
            }
            let content = Text(text)
                .font(Theme.monoXs)
                .foregroundStyle(Theme.fg)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            ViewThatFits(in: .vertical) {
                content.fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    content.fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxHeight: 200)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Theme.bg1, in: RoundedRectangle(cornerRadius: Theme.radiusSm))
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
