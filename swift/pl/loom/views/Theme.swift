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

/// Loom's Everforest Dark Hard and Light Medium palettes, matching the WebUI's base tokens.
/// AppKit drawing and SwiftUI use the same text and syntax colors.
enum Theme {
    static let bg0 = adaptive(dark: bg0Hex.dark, light: bg0Hex.light)
    static let bg1 = adaptive(dark: 0x272E33, light: 0xF4F0D9)
    static let bg2 = adaptive(dark: bg2Hex.dark, light: bg2Hex.light)
    static let bg3 = adaptive(dark: 0x3D484D, light: 0xE2DCC4)
    static let cardSurface = bg1
    static let bubbleUser = adaptive(dark: 0x3A4148, light: 0xE6E2CC)
    static let selection = adaptive(
        dark: mixHex(bg2Hex.dark, primaryHex.dark, by: 0.14),
        light: mixHex(bg2Hex.light, primaryHex.light, by: 0.10),
    )
    static let line = bg3
    static let lineSoft = bg2
    static let inlineCodeBackground = bg3.opacity(0.26)

    static let fg = Color(nsColor: AppKit.fg)
    static let muted = Color(nsColor: AppKit.muted)
    static let heading = adaptive(dark: 0xE4D9C0, light: 0x37464C)
    static let hint = adaptive(
        dark: mixHex(mutedHex.dark, fgHex.dark, by: 0.2),
        light: mixHex(mutedHex.light, fgHex.light, by: 0.2),
    )

    static let primary = adaptive(dark: primaryHex.dark, light: primaryHex.light)
    static let primaryText = Color(nsColor: AppKit.primary)
    static let primaryHover = adaptive(
        dark: mixHex(primaryHex.dark, bg0Hex.dark, by: 0.12),
        light: primaryTextLightHex,
    )
    static let onAccent = bg0
    static let ring = primary.opacity(0.35)

    static let success = adaptive(dark: 0xA7C080, light: 0x8DA101)
    static let info = adaptive(dark: 0x83C092, light: 0x35A77C)
    static let warning = adaptive(dark: 0xDBBC7F, light: 0xDFA000)
    static let error = adaptive(dark: 0xE67E80, light: 0xF85552)
    static let highlight = adaptive(dark: 0xE69875, light: 0xF57D26)
    static let purple = adaptive(dark: 0xD699B6, light: 0xDF69BA)

    static let successText = Color(nsColor: AppKit.success)
    static let infoText = Color(nsColor: AppKit.info)
    static let warningText = Color(nsColor: AppKit.warning)
    static let errorText = Color(nsColor: AppKit.error)
    static let highlightText = Color(nsColor: AppKit.highlight)
    static let purpleText = Color(nsColor: AppKit.purple)

    // System UI faces preserve the platform's CJK fallback. Monospace is for code and data.
    static let textXs: CGFloat = 11.5
    static let textSm: CGFloat = 12.5
    static let textMd: CGFloat = 13
    static let textLg: CGFloat = 15

    static let monoSm = Font.system(size: textSm, design: .monospaced)
    static let monoXs = Font.system(size: textXs, design: .monospaced)
    static let monoMd = Font.system(size: textMd, design: .monospaced)

    // Radii (tokens.css --radius-*)
    static let radiusSm: CGFloat = 6
    static let radiusMd: CGFloat = 8
    static let radiusLg: CGFloat = 12
    static let radiusXl: CGFloat = 16

    static let windowToolbarHeight: CGFloat = 36
    static let windowToolbarControlHeight: CGFloat = 28
    static let windowToolbarIconSize: CGFloat = 12
    static let paneToolbarHeight: CGFloat = 34
    static let contentWidth: CGFloat = 784
    static let proseWidth: CGFloat = 640
    static let userMessageWidth: CGFloat = 560
    static let minConversationWidth: CGFloat = 500
    static let conversationGutter: CGFloat = 32
    static let compactConversationGutter: CGFloat = 20
    static let sidebarWidth: CGFloat = 248
    static let sidebarMinWidth: CGFloat = 216
    static let sidebarMaxWidth: CGFloat = 392
    static let explorerWidth: CGFloat = 304
    static let explorerMinWidth: CGFloat = 248
    static let explorerMaxWidth: CGFloat = 480
}

extension View {
    /// Align the transcript, composer, and inline activity as the side panels resize.
    func conversationColumn(gutter: CGFloat) -> some View {
        frame(minWidth: 0, maxWidth: Theme.contentWidth)
            .padding(.horizontal, gutter)
            .frame(maxWidth: .infinity)
    }
}

enum LoomAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    static let storageKey = "loom.theme"
    static let defaultAppearance = Self.dark

    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

private let bg0Hex = (dark: UInt32(0x1E2326), light: UInt32(0xFDF6E3))
private let bg2Hex = (dark: UInt32(0x2E383C), light: UInt32(0xEFEBD4))
private let fgHex = (dark: UInt32(0xD3C6AA), light: UInt32(0x4F5B63))
private let mutedHex = (dark: UInt32(0x9DA9A0), light: UInt32(0x576B59))
private let primaryHex = (dark: UInt32(0x7FBBB3), light: UInt32(0x2273A8))
private let primaryTextLightHex: UInt32 = 0x1D6594

/// Mix in sRGB before creating appearance-adaptive colors.
private func mixHex(_ base: UInt32, _ tint: UInt32, by fraction: Double) -> UInt32 {
    func channel(_ shift: UInt32) -> UInt32 {
        let from = Double((base >> shift) & 0xFF)
        let to = Double((tint >> shift) & 0xFF)
        return UInt32((from * (1 - fraction) + to * fraction).rounded())
    }
    return (channel(16) << 16) | (channel(8) << 8) | channel(0)
}

/// Resolve tokens from the hosting view's effective appearance.
private func adaptive(dark: UInt32, light: UInt32) -> Color {
    Color(nsColor: adaptiveNS(dark: dark, light: light))
}

/// The NSColor twin of `adaptive(dark:light:)`, for the AppKit-side
/// drawing SwiftUI Color can't reach (the composer editor's caret,
/// selection, and placeholder — see ComposerTextView).
private func adaptiveNS(dark: UInt32, light: UInt32, alpha: CGFloat = 1) -> NSColor {
    NSColor(name: nil) { appearance in
        let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        return NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha,
        )
    }
}

extension Theme {
    enum AppKit {
        static let fg = adaptiveNS(dark: fgHex.dark, light: fgHex.light)
        static let muted = adaptiveNS(dark: mutedHex.dark, light: mutedHex.light)
        static let fgSelection = adaptiveNS(dark: primaryHex.dark, light: primaryHex.light, alpha: 0.22)
        static let primary = adaptiveNS(dark: primaryHex.dark, light: primaryTextLightHex)
        // The darker light-mode variants keep syntax and status text readable on paper surfaces.
        static let success = adaptiveNS(dark: 0xA7C080, light: 0x5C7501)
        static let info = adaptiveNS(dark: 0x83C092, light: 0x257A58)
        static let warning = adaptiveNS(dark: 0xDBBC7F, light: 0x8A6100)
        static let error = adaptiveNS(dark: 0xE67E80, light: 0xC7281F)
        static let highlight = adaptiveNS(dark: 0xE69875, light: 0xB8510A)
        static let purple = adaptiveNS(dark: 0xD699B6, light: 0x9B357A)
    }
}

struct LoomMark: View {
    var size: CGFloat = 24

    var body: some View {
        Image(systemName: "square.stack.3d.up")
            .font(.system(size: size * 0.49, weight: .semibold))
            .foregroundStyle(Theme.primaryText)
            .frame(width: size, height: size)
            .background(Theme.selection, in: .rect(cornerRadius: size * 0.28))
            .accessibilityHidden(true)
    }
}

/// Centers the welcome content when it fits, without clipping controls above a tall composer.
struct LoomWelcomeViewport<Content: View>: View {
    let gutter: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        ViewThatFits(in: .vertical) {
            panel.fixedSize(horizontal: false, vertical: true)
            ScrollView { panel }
                .scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var panel: some View {
        content
            .padding(.vertical, 22)
            .conversationColumn(gutter: gutter)
    }
}

struct LoomWelcomeHeading: View {
    let title: String
    let message: String
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize: CGFloat = 32
    @ScaledMetric(relativeTo: .body) private var messageSize: CGFloat = Theme.textLg

    var body: some View {
        VStack(spacing: 8) {
            LoomMark(size: 46)
                .padding(.bottom, 5)
            Text(title)
                .font(.system(size: titleSize, weight: .semibold))
                .foregroundStyle(Theme.heading)
                .accessibilityAddTraits(.isHeader)
            Text(message)
                .font(.system(size: messageSize))
                .foregroundStyle(Theme.muted)
                .lineSpacing(3)
                .frame(maxWidth: 410)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Wording shared by multiple Loom surfaces. Wire values and user content stay separate.
enum LoomCopy {
    static let defaultWorkspace = "默认工作区"
    static let newSession = "新建会话"
    static let creatingSession = "正在创建会话…"
    static let loadingSessions = "正在加载会话…"
    static let noSessions = "暂无会话"
    static let noExecution = "暂无执行记录"
    static let executionProcess = "执行过程"
    static let revealProcess = "展开执行过程"
    static let collapseProcess = "收起执行过程"
    static let expanded = "已展开"
    static let collapsed = "已折叠"
    static let running = "运行中"
    static let stopping = "正在停止…"
    static let connecting = "正在连接…"
    static let awaitingApproval = "等待审批"
    static let awaitingAnswer = "等待回答"
    static let submitting = "正在提交…"
    static let generatingReply = "正在生成回复…"
    static let reasoning = "推理"
    static let reasoningInProgress = "正在推理…"
    static let copy = "复制"
    static let copied = "已复制"
    static let compactingContext = "正在压缩上下文…"
    static let responseInterrupted = "回复已中断"
    static let reasoningRedacted = "推理内容未公开"
    static let toolArguments = "参数"
    static let toolResult = "结果"
    static let noToolCalls = "未调用工具"
    static let approvalAllowed = "已允许"
    static let approvalDenied = "已拒绝"
    static let unknown = "未知"
    static let messageInput = "消息输入框"
    static let contextUsage = "上下文占用"
    static let updatingApprovalMode = "正在切换审批模式…"
    static let autoReview = "自动审批"
    static let errorDetails = "错误详情"

    static func matchCount(_ count: Int) -> String {
        "\(count) 项匹配"
    }

    static func toolCallCount(_ count: Int) -> String {
        "调用工具 \(count) 次"
    }

    static func newSessionHint(in workspace: String?) -> String {
        "在\(workspace.map { "「\($0)」" } ?? defaultWorkspace)新建会话（⌘N）"
    }

    static func reasoningEffort(_ value: String) -> String {
        switch value {
        case "", "default": "默认"
        case "auto": "自动"
        case "off": "关闭"
        case "low": "低"
        case "medium": "中"
        case "high": "高"
        default: value
        }
    }
}

/// Compact Chinese relative timestamps for the sidebar metadata.
func relativeTime(_ date: Date?) -> String {
    guard let date else { return "" }
    let seconds = Int(-date.timeIntervalSinceNow)
    if seconds < 60 {
        return "刚刚"
    }
    if seconds < 3600 {
        return "\(seconds / 60) 分钟前"
    }
    if seconds < 86400 {
        return "\(seconds / 3600) 小时前"
    }
    if seconds < 7 * 86400 {
        return "\(seconds / 86400) 天前"
    }
    if seconds < 30 * 86400 {
        return "\(seconds / (7 * 86400)) 周前"
    }
    return "\(seconds / (30 * 86400)) 个月前"
}

func formatTokenCount(_ value: Int64?) -> String {
    guard let value else { return "0" }
    if value >= 1_000_000 {
        return String(format: "%.1fM", Double(value) / 1_000_000)
    }
    if value >= 1000 {
        return String(format: "%.1fk", Double(value) / 1000)
    }
    return "\(value)"
}

func formatDuration(_ ms: Int64) -> String {
    formatElapsedTime(Double(ms) / 1000)
}

/// Elapsed time for UI text; the graph axis keeps compact technical units.
func formatElapsedTime(_ seconds: TimeInterval) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "—" }
    if seconds < 1 {
        let milliseconds = Int((seconds * 1000).rounded())
        return milliseconds < 1000 ? "\(milliseconds) 毫秒" : "1 秒"
    }
    if seconds < 60 {
        let tenths = Int((seconds * 10).rounded())
        if tenths < 600 {
            return tenths % 10 == 0 ? "\(tenths / 10) 秒" : "\(tenths / 10).\(tenths % 10) 秒"
        }
    }
    guard let totalSeconds = Int64(exactly: seconds.rounded()) else { return "—" }
    let hours = totalSeconds / 3600
    let minutes = totalSeconds / 60 % 60
    let remainder = String(format: "%02lld", totalSeconds % 60)
    let minuteSecond = "\(minutes) 分 \(remainder) 秒"
    return hours > 0 ? "\(hours) 小时 \(minuteSecond)" : minuteSecond
}

/// Message-row timestamp: "10月3日 21:50" — the shell's message
/// chrome speaks Chinese, matching the settings panel.
/// The formatter is created once — DateFormatter allocation is
/// surprisingly expensive and this runs per visible message row.
private let messageTimeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "M月d日 HH:mm"
    return formatter
}()

func formatMessageTime(_ date: Date?) -> String {
    guard let date else { return "" }
    return messageTimeFormatter.string(from: date)
}

// MARK: - WebUI signature micro-animations

/// The WebUI's pulsing status dot (pulse 1.6s ease-in-out, 0.4…1.0).
/// Honors Reduce Motion: renders as a steady dot.
struct PulsingDot: View {
    let color: Color
    var size: CGFloat = 7
    var delay: Double = 0
    var period: Double = 1.6

    @State private var on = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .opacity(on && !reduceMotion ? 0.4 : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(
                    .easeInOut(duration: period)
                        .repeatForever(autoreverses: true)
                        .delay(delay),
                ) { on = true }
            }
    }
}

/// The 1px separators the WebUI draws in --bg2 (shell hairlines).
struct Hairline: View {
    enum Axis { case horizontal, vertical }
    let axis: Axis

    var body: some View {
        switch axis {
        case .horizontal:
            Rectangle().fill(Theme.lineSoft).frame(height: 1).frame(maxWidth: .infinity)
        case .vertical:
            Rectangle().fill(Theme.lineSoft).frame(width: 1).frame(maxHeight: .infinity)
        }
    }
}

/// A horizontal ScrollView whose trailing edge fades out ONLY while
/// content hides past it (code blocks, tables, diffs). TranscriptView
/// uses the same edge treatment vertically; without it, cut-off
/// horizontal content is undiscoverable — these views deliberately
/// hide their scrollbars for the WebUI's clean look.
struct HScrollFade<Content: View>: View {
    /// The surface color beneath the scroll content; the fade blends
    /// toward it (bg1 for cards, bg0 for content on the transcript).
    let color: Color
    @ViewBuilder let content: () -> Content

    @State private var cutOff = false
    /// Mutable scratchpad stored outside @State tracking so per-pixel
    /// scroll geometry callbacks do not re-evaluate `body` unless
    /// `cutOff` actually flips.
    private final class BoundsBox {
        var contentMaxX: CGFloat = 0
        var containerWidth: CGFloat = .greatestFiniteMagnitude
    }

    @State private var bounds = BoundsBox()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            content()
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .named("HScrollFade"))
                } action: { frame in
                    bounds.contentMaxX = frame.maxX
                    updateCutOff()
                }
        }
        .coordinateSpace(name: "HScrollFade")
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            bounds.containerWidth = width
            updateCutOff()
        }
        .overlay(alignment: .trailing) {
            if cutOff {
                LinearGradient(
                    colors: [color.opacity(0), color],
                    startPoint: .leading,
                    endPoint: .trailing,
                )
                .frame(width: 28)
                .allowsHitTesting(false)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: cutOff)
    }

    /// The content's right edge in the scroll view's own coordinate
    /// space slides left as the user scrolls; past the container's
    /// right edge (+1pt tolerance for fractional layouts) means more
    /// content is hidden, so the fade shows.
    private func updateCutOff() {
        let next = bounds.contentMaxX > bounds.containerWidth + 1
        if next != cutOff {
            cutOff = next
        }
    }
}

/// Waiting-for-model indicator: the WebUI's three-dot traveling wave
/// (.block-thinking / think-wave 1.4s — opacity 0.3↔1 with a -2px rise
/// at the midpoint, staggered 0.2s per dot). Honors Reduce Motion.
struct ThinkingDots: View {
    var body: some View {
        HStack(spacing: 6) {
            WaveDot(delay: 0)
            WaveDot(delay: 0.2)
            WaveDot(delay: 0.4)
        }
        .padding(.vertical, 6)
        .accessibilityLabel(LoomCopy.running)
    }

    private struct WaveDot: View {
        var delay: Double
        @State private var crest = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            Circle()
                .fill(Theme.muted)
                .frame(width: 7, height: 7)
                .opacity(reduceMotion ? 0.75 : (crest ? 1 : 0.3))
                .offset(y: reduceMotion ? 0 : (crest ? -2 : 0))
                .onAppear {
                    guard !reduceMotion else { return }
                    withAnimation(
                        .easeInOut(duration: 0.7)
                            .repeatForever(autoreverses: true)
                            .delay(delay),
                    ) { crest = true }
                }
        }
    }
}

// MARK: - Buttons (ui.css .btn variants)

/// maze.css .maze-btn: bordered bg1 button, primary border/text on hover.
/// Shared by the maze toolbar/detail panel and the trace view.
struct MazeButton: View {
    let title: String
    var systemImage: String?
    var help: String?
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 10))
                }
                Text(title)
            }
            .font(.system(size: Theme.textXs))
            .foregroundStyle(hovered ? Theme.primary : Theme.fg)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(Theme.bg1, in: RoundedRectangle(cornerRadius: Theme.radiusSm))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusSm)
                .strokeBorder(hovered ? Theme.primary : Theme.bg2, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(help ?? "")
    }
}

/// maze.css .maze-search: bg1 box with a bg2 border that flips primary
/// on focus. Shared by the maze and trace toolbars.
struct MiniSearchField: View {
    let placeholder: String
    @Binding var text: String
    /// Fixed cap for toolbars (the 180 default); nil = fill the
    /// container (the sidebar filter).
    var width: CGFloat? = 180
    /// The sidebar filter has a larger hit target than the dense execution toolbars.
    var prominent = false
    /// A trailing shortcut hint ("⌘F"), shown muted at the right edge.
    var trailingHint: String?
    /// Hosts that drive focus themselves (e.g. a keyboard shortcut)
    /// pass their own FocusState binding; otherwise the field uses an
    /// internal one.
    var externalFocus: FocusState<Bool>.Binding?
    @FocusState private var focused: Bool

    private var isFocused: Bool {
        externalFocus?.wrappedValue ?? focused
    }

    var body: some View {
        HStack(spacing: prominent ? 7 : 4) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: prominent ? 12 : 10))
                .foregroundStyle(Theme.muted)
                .accessibilityHidden(true)
            TextField(placeholder, text: $text, prompt: Text(placeholder).foregroundStyle(Theme.muted))
                .textFieldStyle(.plain)
                .font(.system(size: prominent ? Theme.textSm : Theme.textXs))
                .foregroundStyle(Theme.fg)
                .focused(externalFocus ?? $focused)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: prominent ? 11 : 10))
                        .foregroundStyle(Theme.muted)
                }
                .buttonStyle(.plain)
                .help("清空搜索")
                .accessibilityLabel("清空搜索")
            } else if let trailingHint {
                Text(trailingHint)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.muted)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, prominent ? 10 : 8)
        .padding(.vertical, prominent ? 8 : 3)
        .frame(maxWidth: width ?? .infinity, alignment: .leading)
        .background(prominent ? Theme.bg2 : Theme.bg1, in: .rect(cornerRadius: Theme.radiusMd))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusMd)
                .strokeBorder(isFocused ? Theme.primary : Theme.lineSoft)
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Confirmation dialog

/// A destructive-confirmation request handed to ConfirmCenter.shared;
/// the topmost mounted ConfirmDialogHost renders it (ToastCenter
/// precedent), so a sheet's dialog covers the window-level one.
struct ConfirmRequest {
    let id = UUID()
    let title: String
    let message: String
    let confirmTitle: String
    var cancelTitle = "取消"
    var danger = true
    let action: @MainActor () -> Void
}

/// Singleton confirm-dialog state (ToastCenter precedent). Callers ask;
/// ConfirmDialogHost overlays render — but only the LAST registered,
/// i.e. topmost, host (window root + a sheet on top of it), otherwise
/// the dialog would show once per host.
@MainActor
@Observable
final class ConfirmCenter {
    static let shared = ConfirmCenter()

    private(set) var current: ConfirmRequest?

    /// Mounted hosts in appearance order; the last one wins.
    private var hostIds: [Int] = []
    private var nextHostId = 1

    /// The host that currently renders the dialog (nil = none mounted).
    var activeHostId: Int? {
        hostIds.last
    }

    func registerHost() -> Int {
        let id = nextHostId
        nextHostId += 1
        hostIds.append(id)
        return id
    }

    func unregisterHost(_ id: Int) {
        let wasActive = activeHostId == id
        hostIds.removeAll { $0 == id }
        if wasActive {
            // A host vanishing mid-dialog (its sheet closed) drops the
            // request — the context it belonged to is gone.
            current = nil
        }
    }

    func ask(_ request: ConfirmRequest) {
        current = request
    }

    func dismiss() {
        current = nil
    }
}

/// Mounts the singleton confirmation dialog; several hosts can coexist
/// (window root + a sheet on top of it) but only the topmost renders.
struct ConfirmDialogHost: View {
    var center = ConfirmCenter.shared

    @State private var hostId = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if center.activeHostId == hostId, let request = center.current {
                ConfirmDialogView(request: request) { center.dismiss() }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: center.current != nil)
        .onAppear { hostId = center.registerHost() }
        .onDisappear { center.unregisterHost(hostId) }
    }
}

/// In-app confirmation dialog replacing the system .confirmationDialog:
/// the system's material and typography clash with the app palette,
/// its dark-mode destructive button renders low-contrast red-on-maroon,
/// and everything was crammed into a single bold title line. Here the
/// title/body hierarchy matches the rest of the app, and the danger
/// button is solid Theme.errorText with onAccent text (≥4.5:1 — the
/// base error is only ~3:1 on the light canvas).
///
/// Cancel is the only keyboard-exposed action (Esc / backdrop click) —
/// destructive confirms stay pointer-only, matching macOS convention.
struct ConfirmDialogView: View {
    let request: ConfirmRequest
    let dismiss: () -> Void

    @State private var confirmHovered = false
    @State private var cancelHovered = false

    var body: some View {
        ZStack {
            // Backdrop: clicking it cancels (system behavior), and it
            // swallows every hit so the content below stays inert.
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { dismiss() }

            VStack(alignment: .leading, spacing: 0) {
                Text(request.title)
                    .font(.system(size: Theme.textMd, weight: .semibold))
                    .foregroundStyle(Theme.fg)
                    .fixedSize(horizontal: false, vertical: true)
                Text(request.message)
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 5)
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    Button { dismiss() } label: {
                        Text(request.cancelTitle)
                            .font(.system(size: Theme.textSm, weight: .medium))
                            .foregroundStyle(Theme.fg)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 5)
                            .background(
                                cancelHovered ? Theme.bg3 : Theme.bg2,
                                in: RoundedRectangle(cornerRadius: Theme.radiusSm),
                            )
                    }
                    .buttonStyle(.plain)
                    .onHover { cancelHovered = $0 }
                    Button {
                        let action = request.action
                        dismiss()
                        action()
                    } label: {
                        Text(request.confirmTitle)
                            .font(.system(size: Theme.textSm, weight: .semibold))
                            .foregroundStyle(Theme.onAccent)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 5)
                            .background(
                                (request.danger ? Theme.errorText : Theme.primary).opacity(confirmHovered ? 0.85 : 1),
                                in: RoundedRectangle(cornerRadius: Theme.radiusSm),
                            )
                    }
                    .buttonStyle(.plain)
                    .onHover { confirmHovered = $0 }
                }
                .padding(.top, 16)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .frame(width: 340)
            .background(Theme.bg1, in: RoundedRectangle(cornerRadius: Theme.radiusLg))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radiusLg)
                    .strokeBorder(Theme.bg2, lineWidth: 1),
            )
            .shadow(color: .black.opacity(0.4), radius: 16, y: 6)
            .background {
                // Esc cancels; the destructive action stays pointer-only.
                Button("取消") { dismiss() }
                    .keyboardShortcut(.escape, modifiers: [])
                    .opacity(0)
                    .frame(width: 0, height: 0)
            }
        }
        .transition(.opacity)
    }
}

/// The WebUI's .icon-btn as a VIEW: bare muted glyph, fg + bg2 wash on
/// hover. This used to be a ButtonStyle holding @State for the hover
/// flag — but SwiftUI does not guarantee stable state storage for
/// style instances, so hover highlighting could stick or leak across
/// buttons sharing the style. State lives safely in a View instead.
struct GhostButton<Label: View>: View {
    let action: () -> Void
    /// Glyph point size — 15 in toolbars, smaller in dense footers.
    var size: CGFloat = 15
    /// Hover tint — Theme.error for destructive (trash) affordances,
    /// so the danger is telegraphed before the click.
    var hoverColor: Color = Theme.fg
    var hoverBackground: Color = Theme.bg2
    var minWidth: CGFloat = 32
    var minHeight: CGFloat = 28
    @ViewBuilder let label: Label

    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false
    @FocusState private var focused: Bool

    init(
        size: CGFloat = 15,
        hoverColor: Color = Theme.fg,
        hoverBackground: Color = Theme.bg2,
        minWidth: CGFloat = 32,
        minHeight: CGFloat = 28,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label,
    ) {
        self.action = action
        self.size = size
        self.hoverColor = hoverColor
        self.hoverBackground = hoverBackground
        self.minWidth = minWidth
        self.minHeight = minHeight
        self.label = label()
    }

    var body: some View {
        Button(action: action) {
            label
                .font(.system(size: size))
                .foregroundStyle(
                    isEnabled ? (hovered || focused ? hoverColor : Theme.muted) : Theme.muted.opacity(0.4),
                )
                .padding(.horizontal, minWidth < 28 ? 3 : 6)
                .padding(.vertical, minHeight < 24 ? 2 : 4)
                .frame(minWidth: minWidth, minHeight: minHeight)
                .contentShape(Rectangle())
                .background(
                    isEnabled && (hovered || focused) ? hoverBackground : Color.clear,
                    in: RoundedRectangle(cornerRadius: Theme.radiusSm),
                )
                .overlay {
                    RoundedRectangle(cornerRadius: Theme.radiusSm)
                        .strokeBorder(isEnabled && focused ? Theme.primaryText : .clear)
                        .allowsHitTesting(false)
                }
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { hovered = $0 }
    }
}

/// .btn-primary: filled primary, on-accent label.
struct PrimaryButtonStyle: ButtonStyle {
    var tint: Color = Theme.primary
    var onTint: Color = Theme.onAccent
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: Theme.textMd, weight: .medium))
            .foregroundStyle(onTint)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(
                tint.opacity(configuration.isPressed ? 0.85 : 1),
                in: RoundedRectangle(cornerRadius: Theme.radiusSm),
            )
            .opacity(isEnabled ? 1 : 0.5)
    }
}

/// .btn-secondary / .btn-danger: transparent with a colored outline.
/// The border runs at 55% — a full-strength fg outline reads heavy
/// against the dark palette; half strength keeps the button crisp
/// without shouting.
struct OutlineButtonStyle: ButtonStyle {
    var color: Color = Theme.fg
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: Theme.textMd, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(
                color.opacity(configuration.isPressed ? 0.12 : 0),
                in: RoundedRectangle(cornerRadius: Theme.radiusSm),
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radiusSm)
                    .strokeBorder(color.opacity(0.55), lineWidth: 1),
            )
            .opacity(isEnabled ? 1 : 0.5)
    }
}

// MARK: - Toasts (ui/Toast.tsx + modal.css #toasts)

/// One toast (WebUI ToastItem): error style by default, `info` mutes
/// the border; sticky toasts never auto-dismiss. `hostId` is the
/// host that was active when the toast was posted — the toast is
/// owned by that host's layer and dies with it (0 = posted before
/// any host mounted; the active host renders those).
struct ToastItem: Identifiable, Equatable, Sendable {
    let id: Int
    let msg: String
    let info: Bool
    let sticky: Bool
    let hostId: Int
}

/// Global toast bus (WebUI toastStore): post from anywhere; a
/// ToastHost overlay renders the stack. Over the 4-toast cap the
/// oldest drop; non-sticky toasts auto-dismiss after 5s.
///
/// Several hosts can be mounted (window root + a sheet on top of it).
/// A toast is OWNED by the host that was active when it was posted
/// and only that host renders it; when the host unmounts its pending
/// toasts go with it. Ownership is what keeps a settings-sheet toast
/// from migrating into the main window when the sheet closes (the
/// previous "last host wins" scheme handed the stack to whichever
/// host remained).
@MainActor
@Observable
final class ToastCenter {
    static let shared = ToastCenter()

    private(set) var items: [ToastItem] = []
    private var nextId = 1
    private static let maxToasts = 4

    /// Mounted hosts in appearance order; the last one is active.
    private var hostIds: [Int] = []
    private var nextHostId = 1

    /// The host that currently owns new toasts (nil = none mounted).
    var activeHostId: Int? {
        hostIds.last
    }

    func registerHost() -> Int {
        let id = nextHostId
        nextHostId += 1
        hostIds.append(id)
        return id
    }

    func unregisterHost(_ id: Int) {
        hostIds.removeAll { $0 == id }
        // The host's pending toasts die with it: a closed sheet's
        // toasts must not fall through to the window underneath.
        items.removeAll { $0.hostId == id }
    }

    func post(_ msg: String, info: Bool = false, sticky: Bool = false) {
        let id = nextId
        nextId += 1
        items.append(ToastItem(
            id: id, msg: msg, info: info, sticky: sticky,
            hostId: activeHostId ?? 0,
        ))
        if items.count > Self.maxToasts {
            items = Array(items.suffix(Self.maxToasts))
        }
        if !sticky {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                self?.dismiss(id)
            }
        }
    }

    func dismiss(_ id: Int) {
        items.removeAll { $0.id == id }
    }

    /// The subset a host renders: its own toasts, plus ownerless ones
    /// (posted before any host mounted) when it is the active host —
    /// the active-host gate keeps ownerless toasts from rendering
    /// once per mounted host.
    func items(for hostId: Int) -> [ToastItem] {
        items.filter { $0.hostId == hostId || ($0.hostId == 0 && activeHostId == hostId) }
    }
}

/// #toasts: top-right overlay stack — bg1 card with an error (default)
/// or muted (info) border, text-sm, max-width 380, manually closable,
/// fadein 0.15s. Mount one per window/sheet layer that should show
/// toasts; they all read the shared ToastCenter.
struct ToastHost: View {
    var center = ToastCenter.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hostId = 0

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            // Each host renders only the toasts it owns (see
            // ToastCenter): a sheet's toasts never leak into the
            // window underneath, and vice versa.
            ForEach(center.items(for: hostId)) { item in
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: item.info
                        ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(item.info ? Theme.success : Theme.error)
                        .padding(.top, 1)
                    Text(item.msg)
                        .font(.system(size: Theme.textSm))
                        .foregroundStyle(Theme.fg)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        center.dismiss(item.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.muted)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭通知")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: 380)
                // bg2, not the WebUI's bg1: the settings panel IS
                // bg1, so a bg1 toast melts into it — bg2 keeps the
                // elevation contrast the WebUI gets for free from
                // its bg0 backdrop.
                .background(Theme.bg2, in: RoundedRectangle(cornerRadius: Theme.radiusMd))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.radiusMd)
                        .strokeBorder(
                            item.info ? Theme.success.opacity(0.45) : Theme.error.opacity(0.6),
                            lineWidth: 1,
                        ),
                )
                .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: center.items)
        .onAppear { hostId = center.registerHost() }
        .onDisappear { center.unregisterHost(hostId) }
    }
}

// MARK: - Window toolbar

/// One row for window controls and the active session, aligned to the split below.
struct WindowToolbar<Content: View>: View {
    let isFullScreen: Bool
    /// The visible sidebar and its divider, or zero when collapsed.
    let sidebarColumnWidth: CGFloat
    let onToggleSidebar: () -> Void
    @ViewBuilder let content: Content
    @State private var trafficLights = TrafficLightPosition()

    var body: some View {
        let centerY = isFullScreen ? Theme.windowToolbarHeight / 2 : trafficLights.centerY
        let controlHeight = Theme.windowToolbarControlHeight
        let height = max(Theme.windowToolbarHeight, ceil(centerY + controlHeight / 2 + 2))
        let leadingInset = isFullScreen ? 8 : trafficLights.trailing + 8
        let sidebarTitle = sidebarColumnWidth > 0 ? "隐藏侧栏" : "显示侧栏"

        HStack(spacing: 12) {
            GhostButton(size: Theme.windowToolbarIconSize, minHeight: controlHeight, action: onToggleSidebar) {
                Image(systemName: "sidebar.left")
            }
            .help("\(sidebarTitle)（⌃⌘S）")
            .accessibilityLabel(sidebarTitle)
            .padding(.leading, leadingInset)
            .frame(minWidth: sidebarColumnWidth, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
            .background {
                Color.clear
                    .contentShape(Rectangle())
                    .windowDragSurface()
                    .padding(.leading, leadingInset)
                    .accessibilityHidden(true)
            }

            HStack(spacing: 6) {
                content
            }
        }
        .padding(.trailing, 8)
        .frame(maxWidth: .infinity)
        .frame(height: controlHeight)
        .offset(y: centerY - controlHeight / 2)
        .frame(height: height, alignment: .top)
        .background(Theme.bg1)
        .background {
            if !isFullScreen {
                TrafficLightPositionReader(position: $trafficLights)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottom) { Hairline(axis: .horizontal).allowsHitTesting(false) }
    }
}

struct WindowToolbarTitle: View {
    let title: String
    var workspaceName: String?

    var body: some View {
        Text(title)
            .font(.system(size: Theme.textMd, weight: .medium))
            .foregroundStyle(Theme.heading)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
            .accessibilityHint(workspaceName.map { "工作区：\($0)" } ?? "")
            .help(workspaceName.map { "\(title)\n工作区：\($0)" } ?? title)
    }
}

private struct TrafficLightPosition: Equatable {
    var trailing: CGFloat = 72
    var centerY: CGFloat = 16
}

/// Use the real AppKit controls for both the reservation and the row's center line.
private struct TrafficLightPositionReader: NSViewRepresentable {
    @Binding var position: TrafficLightPosition

    func makeNSView(context _: Context) -> Probe {
        Probe(frame: .zero)
    }

    func updateNSView(_ view: Probe, context _: Context) {
        view.onPositionChange = { value in
            if position != value {
                position = value
            }
        }
        view.scheduleMeasurement()
    }

    final class Probe: NSView {
        var onPositionChange: ((TrafficLightPosition) -> Void)?
        private var measurementScheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notifications = NotificationCenter.default
            notifications.removeObserver(self, name: NSWindow.didExitFullScreenNotification, object: nil)
            if let window {
                notifications.addObserver(
                    self, selector: #selector(windowDidExitFullScreen(_:)),
                    name: NSWindow.didExitFullScreenNotification, object: window,
                )
            }
            scheduleMeasurement()
        }

        override func layout() {
            super.layout()
            scheduleMeasurement()
        }

        @objc private func windowDidExitFullScreen(_: Notification) {
            scheduleMeasurement()
        }

        func scheduleMeasurement() {
            guard window != nil, !measurementScheduled else { return }
            measurementScheduled = true
            // Wait for both AppKit's title bar and SwiftUI's header to finish layout.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                measurementScheduled = false
                guard let window, !bounds.isEmpty else { return }
                let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
                let frames = buttons.compactMap { type -> NSRect? in
                    guard let button = window.standardWindowButton(type),
                          !button.isHiddenOrHasHiddenAncestor, !button.bounds.isEmpty
                    else { return nil }
                    return self.convert(button.convert(button.bounds, to: nil), from: nil)
                }
                guard let first = frames.first, let trailing = frames.map(\.maxX).max() else { return }
                let centerY = isFlipped ? first.midY - bounds.minY : bounds.maxY - first.midY
                guard centerY >= 0 else { return }
                onPositionChange?(TrafficLightPosition(trailing: trailing - bounds.minX, centerY: centerY))
            }
        }
    }
}

// MARK: - Window drag surfaces (custom titlebar regions)

extension View {
    /// Marks an empty-chrome region (window toolbar, statusbar, landing
    /// states) as the surface that moves the window.
    ///
    /// The window is deliberately NOT movable by its background on
    /// macOS 15+: that global flag claims every mouseDown as a
    /// potential window drag, racing SwiftUI's own hit tracking — the
    /// header's sidebar/theme toggles intermittently "clicked but did
    /// nothing". With explicit drag surfaces, controls keep their
    /// clicks and only the marked empty areas drag the window. macOS
    /// 14 has no WindowDragGesture; the AppDelegate keeps the old
    /// movable-by-background behavior there as a fallback.
    func windowDragSurface() -> some View {
        modifier(WindowDragSurfaceModifier())
    }
}

private struct WindowDragSurfaceModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.gesture(WindowDragGesture())
        } else {
            content
        }
    }
}
