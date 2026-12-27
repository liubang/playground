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

/// Everforest Dark Hard and Loom's Everforest Light Medium, shared by SwiftUI and AppKit.
enum Theme {
    // Canvas → rails and cards → user messages and control surfaces. bg3 defines edges and tracks.
    static let bg0 = Everforest.canvas.swiftUI
    static let bg1 = Everforest.raised.swiftUI
    static let bg2 = Everforest.control.swiftUI
    static let bg3 = Everforest.edge.swiftUI
    static let panelSurface = bg1
    static let cardSurface = bg1
    static let bubbleUser = bg2
    static let userBubbleSurface = Everforest.control.mixed(toward: Everforest.accent, by: 0.06).swiftUI
    static let fieldSurface = bg0
    static let codeSurface = Everforest.code.swiftUI
    /// Dedicated well for code blocks and diffs: identical in dark mode, slightly
    /// deeper warm stone in light mode so code clearly separates from card surfaces.
    static let codeWellSurface = Everforest.codeWell.swiftUI
    static let inlineCodeBackground = bg2
    static let diffAdded = Everforest.code.mixed(toward: Everforest.greenInk, by: 0.09).swiftUI
    static let diffRemoved = Everforest.code.mixed(toward: Everforest.redInk, by: 0.09).swiftUI
    static let draftingLine = Everforest.canvas.mixed(toward: Everforest.edge, by: 0.26).swiftUI
    static let selection = Everforest.raised.mixed(toward: Everforest.accent, by: 0.12).swiftUI
    static let controlHighlight = Everforest.control.mixed(toward: Everforest.edge, by: 0.12).swiftUI
    static let borderSubtle = Everforest.control.mixed(toward: Everforest.edge, by: 0.35).swiftUI
    static let borderStrong = bg3
    /// Interactive control outline: keeps Everforest dark edge while adding
    /// contrast in light mode so fields, buttons, and cards separate cleanly from bg0.
    static let controlBorder = Everforest.controlBorder.swiftUI

    static let fg = Color(nsColor: AppKit.fg)
    static let muted = Color(nsColor: AppKit.muted)
    static let heading = Everforest.heading.swiftUI
    static let hint = Everforest.muted.mixed(toward: Everforest.foreground, by: 0.2).swiftUI

    static let primary = Everforest.accent.swiftUI
    static let primaryHover = Everforest.accent.mixed(toward: Everforest.darkInk, by: 0.12).swiftUI
    static let errorHover = Everforest.redInk.mixed(toward: Everforest.darkInk, by: 0.12).swiftUI
    static let primaryText = Color(nsColor: AppKit.primary)
    static let onAccent = bg0
    static let focusRing = primaryText
    static let onDanger = bg0

    /// Opaque plot fills keep their labels readable before filtering or live fades are applied.
    static let pendingPlotFill = Everforest.canvas.mixed(toward: Everforest.accent, by: 0.76).swiftUI
    static let onBrightFill = Everforest.darkInk.swiftUI

    static let success = Everforest.green.swiftUI
    static let info = Everforest.aqua.swiftUI
    static let warning = Everforest.yellow.swiftUI
    static let error = Everforest.red.swiftUI
    static let highlight = Everforest.orange.swiftUI
    static let purple = Everforest.pink.swiftUI

    static let successText = Color(nsColor: AppKit.success)
    static let infoText = Color(nsColor: AppKit.info)
    static let warningText = Color(nsColor: AppKit.warning)
    static let errorText = Color(nsColor: AppKit.error)
    static let highlightText = Color(nsColor: AppKit.highlight)
    static let purpleText = Color(nsColor: AppKit.purple)

    // System UI faces preserve the platform's CJK fallback. Monospace is for code and data.
    static let textXs: CGFloat = 12
    static let textSm: CGFloat = 13
    static let textMd: CGFloat = 14
    static let proseSize: CGFloat = 14.5
    static let textLg: CGFloat = 15.5
    static let displaySize: CGFloat = 40
    static let displayTracking: CGFloat = -1.2
    static let brandSize: CGFloat = 26

    static let proseFont = Font.system(size: proseSize)
    static let springSnappy = Animation.spring(response: 0.24, dampingFraction: 0.88)
    static let navigationTitleFont = Font.system(size: textMd, weight: .medium)
    static let sectionTitleFont = Font.system(size: 16, weight: .medium)
    static let sectionLabelFont = Font.system(size: textXs, weight: .medium)
    static let monoSm = Font.system(size: textSm, design: .monospaced)
    static let monoXs = Font.system(size: textXs, design: .monospaced)
    static let monoMd = Font.system(size: textMd, design: .monospaced)

    static let radiusSm: CGFloat = 6
    static let radiusMd: CGFloat = 8
    static let radiusLg: CGFloat = 14
    static let radiusXl: CGFloat = 18

    static let gridStep: CGFloat = 24
    static let moduleInset: CGFloat = 18
    static let moduleGap: CGFloat = 12
    static let sectionGap: CGFloat = 28
    static let chromeInset: CGFloat = 12
    static let windowToolbarHeight: CGFloat = 40
    static let paneToolbarHeight: CGFloat = 36
    static let landingWidth: CGFloat = 510
    static let contentWidth: CGFloat = 784
    static let proseWidth: CGFloat = 650
    static let userMessageWidth: CGFloat = 560
    static let requestCardWidth: CGFloat = 720
    static let minConversationWidth: CGFloat = 500
    static let conversationGutter: CGFloat = 36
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

    /// Passive surface chrome; spacing and sizing belong to the content.
    func outlinedSurface(
        _ fill: Color = Theme.cardSurface,
        radius: CGFloat = Theme.radiusMd,
        border: Color = Theme.borderSubtle,
        clipped: Bool = false,
    ) -> some View {
        outlinedSurface(fill, in: .rect(cornerRadius: radius), border: border, clipped: clipped)
    }

    @ViewBuilder
    func outlinedSurface(
        _ fill: Color = Theme.cardSurface,
        in shape: some InsettableShape,
        border: Color = Theme.borderSubtle,
        clipped: Bool = false,
    ) -> some View {
        if clipped {
            background(fill)
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(border).allowsHitTesting(false)
                }
        } else {
            background(fill, in: shape).overlay {
                shape.strokeBorder(border).allowsHitTesting(false)
            }
        }
    }

    /// Keeps keyboard focus distinct from selection and never intercepts input.
    func controlOutline(
        in shape: some InsettableShape,
        focused: Bool,
        border: Color? = nil,
        focusTint: Color = Theme.focusRing,
    ) -> some View {
        modifier(ControlOutline(shape: shape, focused: focused, border: border, focusTint: focusTint))
    }
}

private struct ControlOutline<Outline: InsettableShape>: ViewModifier {
    let shape: Outline
    let focused: Bool
    let border: Color?
    let focusTint: Color
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        let showsFocus = focused && isEnabled
        let resolvedBorder: Color? = if let border {
            // Lift subtle light-mode control borders without altering Everforest base tokens.
            colorScheme == .light && border == Theme.borderStrong ? Theme.controlBorder : border
        } else {
            nil
        }
        return content.overlay {
            if let color = showsFocus ? focusTint : resolvedBorder {
                shape.strokeBorder(color, lineWidth: showsFocus && contrast == .increased ? 2 : 1)
                    .allowsHitTesting(false)
            }
        }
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

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// One set of sRGB seeds. The dark base matches Pandora; the light base follows Loom's WebUI.
private enum Everforest {
    static let canvas = PaletteColor(0x1E2326, 0xFDF6E3)
    static let raised = PaletteColor(0x272E33, 0xF4F0D9)
    static let control = PaletteColor(0x2E383C, 0xEFEBD4)
    static let edge = PaletteColor(0x3D484D, 0xE2DCC4)
    static let controlBorder = PaletteColor(0x3D484D, 0xABA48D)
    static let code = PaletteColor(0x141B1E, raised.light)
    static let codeWell = PaletteColor(0x141B1E, 0xEBE5CB)

    static let foreground = PaletteColor(0xD3C6AA, 0x4F5B63)
    static let heading = PaletteColor(0xE4D9C0, 0x3F4E53)
    static let grey = PaletteColor(0x859289, 0x576B59)
    // The original grey works in the code well, but not for small text on raised or selected rows.
    static let muted = grey.mixed(toward: foreground, by: 0.42)
    static let darkInk = PaletteColor(canvas.dark, canvas.dark)

    static let accent = PaletteColor(0x7FBBB3, 0x2273A8)
    static let green = PaletteColor(0xA7C080, 0x8DA101)
    static let aqua = PaletteColor(0x83C092, 0x35A77C)
    static let yellow = PaletteColor(0xDBBC7F, 0xDFA000)
    static let red = PaletteColor(0xE67E80, 0xF85552)
    static let orange = PaletteColor(0xE69875, 0xF57D26)
    static let pink = PaletteColor(0xD699B6, 0xDF69BA)

    // Status pills and code use readable ink variants rather than the lighter plot fills.
    static let accentInk = PaletteColor(accent.dark, 0x1D6594)
    static let greenInk = PaletteColor(green.dark, 0x546900)
    static let aquaInk = PaletteColor(aqua.dark, 0x206E4C)
    static let yellowInk = PaletteColor(yellow.dark, 0x805800)
    static let redInk = PaletteColor(red.mixed(toward: foreground, by: 0.26).dark, 0xB62522)
    static let orangeInk = PaletteColor(orange.dark, 0xA0440B)
    static let pinkInk = PaletteColor(pink.dark, 0x943374)
}

private struct PaletteColor {
    let dark: UInt32
    let light: UInt32

    init(_ dark: UInt32, _ light: UInt32) {
        self.dark = dark
        self.light = light
    }

    var swiftUI: Color {
        Color(nsColor: appKit)
    }

    var appKit: NSColor {
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1,
            )
        }
    }

    /// Blend each scheme in sRGB before resolution, so appearance switches keep the same roles.
    func mixed(toward tint: Self, by fraction: Double) -> Self {
        func blend(_ base: UInt32, _ target: UInt32) -> UInt32 {
            func channel(_ shift: UInt32) -> UInt32 {
                let from = Double((base >> shift) & 0xFF)
                let to = Double((target >> shift) & 0xFF)
                return UInt32((from + (to - from) * fraction).rounded()) << shift
            }
            return channel(16) | channel(8) | channel(0)
        }
        return Self(blend(dark, tint.dark), blend(light, tint.light))
    }
}

extension Theme {
    enum AppKit {
        static let fg = Everforest.foreground.appKit
        static let muted = Everforest.muted.appKit
        static let textSelection = Everforest.raised.mixed(toward: Everforest.accentInk, by: 0.18).appKit
        static let codeComment = Everforest.grey.appKit
        static let primary = Everforest.accentInk.appKit
        static let success = Everforest.greenInk.appKit
        static let info = Everforest.aquaInk.appKit
        static let warning = Everforest.yellowInk.appKit
        static let error = Everforest.redInk.appKit
        static let highlight = Everforest.orangeInk.appKit
        static let purple = Everforest.pinkInk.appKit
    }
}

/// Brand emblem matching `AppIcon.icns` (Direction A: Woven Diamond):
/// two interlocking Everforest sage-green and aqua ribbons rotated ±45° with
/// true alternating over-under crossings over a dark pine-slate continuous squircle.
struct LoomMark: View {
    var size: CGFloat = 24

    private static func srgb(_ hex: Int) -> Color {
        Color(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: 1,
        )
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous)
        Canvas(opaque: false, rendersAsynchronously: false) { context, canvasSize in
            let s = min(canvasSize.width, canvasSize.height)
            let center = CGPoint(x: canvasSize.width * 0.5, y: canvasSize.height * 0.5)

            let longAxis = s * 0.62
            let shortAxis = s * 0.38
            let cornerRadius = s * 0.062
            let strokeWidth = max(1.5, s * 0.088)
            let strokeStyle = StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round)

            let baseRect = CGRect(x: -longAxis * 0.5, y: -shortAxis * 0.5, width: longAxis, height: shortAxis)
            let basePath = Path(roundedRect: baseRect, cornerRadius: cornerRadius, style: .circular)

            let greenTransform = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: -.pi / 4)
            let aquaTransform = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: .pi / 4)
            let greenPath = basePath.applying(greenTransform)
            let aquaPath = basePath.applying(aquaTransform)

            let gradStart = CGPoint(x: center.x - s * 0.3, y: center.y - s * 0.34)
            let gradEnd = CGPoint(x: center.x + s * 0.3, y: center.y + s * 0.34)
            let greenShading = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [Self.srgb(0xC2D99A), Self.srgb(0xA7C080), Self.srgb(0x769454)]),
                startPoint: gradStart,
                endPoint: gradEnd,
            )
            let aquaShading = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [Self.srgb(0xA6DFD5), Self.srgb(0x7FBBB3), Self.srgb(0x528983)]),
                startPoint: gradStart,
                endPoint: gradEnd,
            )

            let crossDist = shortAxis * 0.5 * sqrt(2.0)
            let crossRadius = strokeWidth * 1.05
            let eastCross = CGPoint(x: center.x + crossDist, y: center.y)
            let westCross = CGPoint(x: center.x - crossDist, y: center.y)
            let northCross = CGPoint(x: center.x, y: center.y - crossDist)
            let southCross = CGPoint(x: center.x, y: center.y + crossDist)

            // Pass 1: Full sage-green ribbon.
            context.stroke(greenPath, with: greenShading, style: strokeStyle)

            // Pass 2: Subtle dark separation under North & South crossings (aqua over green), then full aqua ribbon.
            let shadowStyle = StrokeStyle(lineWidth: strokeWidth * 1.24, lineCap: .round, lineJoin: .round)
            for pt in [northCross, southCross] {
                context.drawLayer { layer in
                    let clipRect = CGRect(x: pt.x - crossRadius, y: pt.y - crossRadius, width: crossRadius * 2, height: crossRadius * 2)
                    layer.clip(to: Path(ellipseIn: clipRect))
                    layer.stroke(aquaPath, with: .color(.black.opacity(0.32)), style: shadowStyle)
                }
            }
            context.stroke(aquaPath, with: aquaShading, style: strokeStyle)

            // Pass 3: Over-under weave at East & West crossings (green over aqua).
            for pt in [eastCross, westCross] {
                context.drawLayer { layer in
                    let clipRect = CGRect(x: pt.x - crossRadius, y: pt.y - crossRadius, width: crossRadius * 2, height: crossRadius * 2)
                    layer.clip(to: Path(ellipseIn: clipRect))
                    layer.stroke(greenPath, with: .color(.black.opacity(0.32)), style: shadowStyle)
                    layer.stroke(greenPath, with: greenShading, style: strokeStyle)
                }
            }
        }
        .frame(width: size, height: size)
        .background(
            LinearGradient(
                colors: [Self.srgb(0x2E383E), Self.srgb(0x1A2023)],
                startPoint: .top,
                endPoint: .bottom,
            ),
            in: shape,
        )
        .overlay(
            shape.strokeBorder(
                LinearGradient(
                    colors: [Color.white.opacity(0.18), Color.white.opacity(0.04)],
                    startPoint: .top,
                    endPoint: .bottom,
                ),
                lineWidth: 0.75,
            ),
        )
        .shadow(color: Color.black.opacity(0.18), radius: size * 0.08, y: size * 0.04)
        .accessibilityHidden(true)
    }
}

/// The grid belongs to empty work surfaces, never behind transcript text or inside modules.
struct DraftingGrid: View {
    var body: some View {
        Canvas { context, size in
            let step = Theme.gridStep
            let grid = Path { path in
                for x in stride(from: step, to: size.width, by: step) {
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                }
                for y in stride(from: step, to: size.height, by: step) {
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                }
            }
            context.stroke(grid, with: .color(Theme.draftingLine), lineWidth: 0.5)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct ShortcutKey: View {
    let keys: String

    init(_ keys: String) {
        self.keys = keys
    }

    var body: some View {
        Text(keys)
            .font(Theme.monoXs)
            .foregroundStyle(Theme.muted)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 4)
            .frame(minHeight: 18)
            .outlinedSurface(Theme.bg2, radius: 4)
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
        .background { DraftingGrid() }
    }

    private var panel: some View {
        content
            .frame(minWidth: 0, maxWidth: Theme.landingWidth, alignment: .leading)
            .padding(.vertical, Theme.gridStep)
            .conversationColumn(gutter: gutter)
    }
}

struct LoomWelcomeHeading: View {
    let title: String
    let message: String
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize: CGFloat = Theme.displaySize
    @ScaledMetric(relativeTo: .title2) private var brandSize: CGFloat = Theme.brandSize
    @ScaledMetric(relativeTo: .body) private var messageSize: CGFloat = Theme.textLg

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                LoomMark(size: 30)
                Text("Loom")
                    .font(.system(size: brandSize, design: .serif).italic())
                    .tracking(-0.9)
                    .foregroundStyle(Theme.heading)
            }
            .padding(.bottom, 4)
            Text(title)
                .font(.system(size: titleSize, weight: .light))
                .tracking(Theme.displayTracking)
                .foregroundStyle(Theme.heading)
                .accessibilityAddTraits(.isHeader)
            Text(message)
                .font(.system(size: messageSize))
                .foregroundStyle(Theme.muted)
                .lineSpacing(5)
        }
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
    static let awaitingApproval = "等待人工确认"
    static let reviewingPermissions = "正在审核权限…"
    static let autoReviewInProgress = "正在自动审核…"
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
    static let approvalNotExecuted = "审批拒绝 · 未执行"
    static let unknown = "未知"
    static let messageInput = "消息输入框"
    static let contextUsage = "上下文占用"
    static let updatingApprovalMode = "正在切换审批模式…"
    static let autoReview = "自动审批"
    static let errorDetails = "错误详情"

    static func approvalReceiptTitle(_ result: ApprovalResolvedPayload) -> String {
        if result.reviewer == .autoReview {
            return result.decision == "allow" ? "自动审核通过" : "自动审核拒绝 · 未执行"
        }
        return result.decision == "allow" ? approvalAllowed : approvalDenied
    }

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

/// Compact fixed-width-friendly timestamp for sidebar session rows:
/// - `< 60s`: `"刚刚"`
/// - Same day: `"HH:mm"` (e.g. `"18:20"`)
/// - Yesterday: `"昨天"`
/// - Same year: `"MM/dd"` (e.g. `"12/24"`)
/// - Other year: `"yy/MM"` (e.g. `"25/11"`)
func compactSessionDate(_ date: Date?, now: Date = .now, calendar: Calendar = .current) -> String? {
    guard let date else { return nil }
    let elapsed = now.timeIntervalSince(date)
    if elapsed > -60, elapsed < 60 {
        return "刚刚"
    }
    if calendar.isDate(date, inSameDayAs: now) {
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
    }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
       calendar.isDate(date, inSameDayAs: yesterday)
    {
        return "昨天"
    }
    let comps = calendar.dateComponents([.year, .month, .day], from: date)
    let nowYear = calendar.component(.year, from: now)
    if comps.year == nowYear {
        return String(format: "%02d/%02d", comps.month ?? 1, comps.day ?? 1)
    }
    let shortYear = abs(comps.year ?? 0) % 100
    return String(format: "%02d/%02d", shortYear, comps.month ?? 1)
}

/// Full local timestamp for sidebar session hover tooltips (`yyyy-MM-dd HH:mm`).
func fullSessionTimestamp(_ date: Date, calendar: Calendar = .current) -> String {
    let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
    return String(
        format: "%04d-%02d-%02d %02d:%02d",
        comps.year ?? 0, comps.month ?? 1, comps.day ?? 1, comps.hour ?? 0, comps.minute ?? 0,
    )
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
            .accessibilityHidden(true)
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

/// One-point dividers for panels and sections.
struct Hairline: View {
    enum Axis { case horizontal, vertical }
    let axis: Axis

    var body: some View {
        switch axis {
        case .horizontal:
            Rectangle().fill(Theme.borderSubtle).frame(height: 1).frame(maxWidth: .infinity)
        case .vertical:
            Rectangle().fill(Theme.borderSubtle).frame(width: 1).frame(maxHeight: .infinity)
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

/// Compact and inline controls fit dense content; window controls reserve more hit area.
enum ControlDensity {
    case compact, inline, toolbar

    var glyphSize: CGFloat {
        self == .compact ? 11 : 12
    }

    var minWidth: CGFloat {
        switch self {
        case .compact: 24
        case .inline: 28
        case .toolbar: 32
        }
    }

    var minHeight: CGFloat {
        switch self {
        case .compact: 24
        case .inline: 26
        case .toolbar: 28
        }
    }

    var insets: EdgeInsets {
        switch self {
        case .compact: EdgeInsets(top: 2, leading: 3, bottom: 2, trailing: 3)
        case .inline: EdgeInsets(top: 3, leading: 5, bottom: 3, trailing: 5)
        case .toolbar: EdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
        }
    }
}

/// A tab in the window chrome or a panel's local toolbar. A selected tab uses the
/// same tint and fill as other navigation, with an outline and accessibility trait.
struct NavigationTab<Label: View>: View {
    enum Placement { case window, pane }

    let selected: Bool
    var placement: Placement = .pane
    var selectionNamespace: Namespace.ID?
    var selectionKey = "nav-selection"
    let action: () -> Void
    @ViewBuilder let label: Label

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var hovered = false

    var body: some View {
        let inWindowToolbar = placement == .window
        let shape = RoundedRectangle(cornerRadius: Theme.radiusMd)
        Button(action: action) {
            label
                .font(.system(size: inWindowToolbar ? Theme.textXs : Theme.textSm, weight: selected ? .medium : .regular))
                .foregroundStyle(selected ? Theme.primaryText : Theme.muted)
                .padding(.horizontal, inWindowToolbar ? 9 : 10)
                .frame(height: inWindowToolbar ? 24 : ControlDensity.inline.minHeight)
                .background {
                    if selected {
                        if let selectionNamespace, !reduceMotion {
                            shape
                                .fill(Theme.selection)
                                .matchedGeometryEffect(id: selectionKey, in: selectionNamespace)
                        } else {
                            shape.fill(Theme.selection)
                        }
                    } else if hovered, isEnabled {
                        shape.fill(Theme.bg2)
                    }
                }
                .controlOutline(in: shape, focused: focused, border: selected ? Theme.borderStrong : nil)
                .frame(minHeight: ControlDensity.toolbar.minHeight)
                .contentShape(Rectangle())
                .opacity(isEnabled ? 1 : 0.5)
        }
        .buttonStyle(PressOpacityButtonStyle())
        .focused($focused)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A full-width row action, with hover and keyboard focus kept local to each row.
struct RowButton<Label: View>: View {
    var role: ButtonRole?
    var highlighted = false
    var hoverBackground = Theme.bg2
    let action: () -> Void
    @ViewBuilder let label: Label

    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var focused: Bool
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.radiusSm)
        Button(role: role, action: action) {
            label
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(hovered && isEnabled ? hoverBackground : .clear, in: shape)
                .controlOutline(in: shape, focused: focused, border: highlighted ? Theme.borderStrong : nil)
                .contentShape(Rectangle())
                .opacity(isEnabled ? 1 : 0.5)
        }
        .buttonStyle(PressOpacityButtonStyle())
        .focused($focused)
        .onHover { hovered = $0 }
    }
}

/// Shared chrome for the app and session overflow menus. The menu itself
/// stays native so keyboard navigation and menu actions are unchanged.
struct ToolbarOverflowMenu<Items: View>: View {
    let title: String
    @ViewBuilder let items: () -> Items

    @FocusState private var focused: Bool

    var body: some View {
        let density = ControlDensity.toolbar
        Menu(content: items) {
            Image(systemName: "ellipsis")
                .font(.system(size: density.glyphSize, weight: .semibold))
                .foregroundStyle(Theme.muted)
                .frame(width: density.minWidth, height: density.minHeight)
                .contentShape(Rectangle())
                .controlOutline(in: .rect(cornerRadius: Theme.radiusSm), focused: focused)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .focused($focused)
        .help(title)
        .accessibilityLabel(title)
    }
}

/// Secondary action for dense toolbars and detail panels.
struct CompactActionButton: View {
    let title: String
    let systemImage: String
    var help: String?
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var focused: Bool
    @State private var hovered = false

    var body: some View {
        let emphasized = isEnabled && (hovered || focused)
        let shape = RoundedRectangle(cornerRadius: Theme.radiusSm)
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: Theme.textXs))
                .foregroundStyle(emphasized ? Theme.primaryText : Theme.fg)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(minHeight: ControlDensity.compact.minHeight)
                .background(Theme.cardSurface, in: shape)
                .controlOutline(in: shape, focused: focused, border: emphasized ? Theme.primaryText : Theme.borderSubtle)
                .contentShape(Rectangle())
                .opacity(isEnabled ? 1 : 0.5)
        }
        .buttonStyle(PressOpacityButtonStyle())
        .focused($focused)
        .onHover { hovered = $0 }
        .help(help ?? title)
    }
}

/// Subtle pressed feedback for custom borderless buttons that manage their own hover/focus chrome.
struct PressOpacityButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}

/// Reactively tracks whether the key window's first responder is any AppKit text input
/// (TextField, SecureField, NSTextView, etc.) so window-wide shortcuts like Esc or ⌥⌫
/// never hijack IME composition, search inputs, or standard macOS word deletion.
@MainActor
@Observable
final class WindowTextInputTracker {
    static let shared = WindowTextInputTracker()

    private(set) var isTextInputFocused = false
    private weak var observedWindow: NSWindow?
    private var firstResponderObservation: NSKeyValueObservation?
    private var observers: [NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
                let window = note.object as? NSWindow
                Task { @MainActor [weak self] in
                    self?.attach(to: window)
                }
            },
        )
        observers.append(
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.attach(to: NSApp?.keyWindow)
                }
            },
        )
        attach(to: NSApp?.keyWindow)
    }

    private func attach(to window: NSWindow?) {
        if observedWindow !== window {
            firstResponderObservation?.invalidate()
            firstResponderObservation = nil
            observedWindow = window
            if let window {
                firstResponderObservation = window.observe(\.firstResponder, options: [.initial, .new]) { [weak self, weak window] _, _ in
                    DispatchQueue.main.async { [weak self, weak window] in
                        self?.refresh(for: window)
                    }
                }
            }
        }
        refresh(for: window)
    }

    private func refresh(for window: NSWindow?) {
        let focused = window?.firstResponder is NSText
        if isTextInputFocused != focused {
            isTextInputFocused = focused
        }
    }
}

/// Keep dense execution controls on one row so their labels cannot expand the canvas.
struct ExecutionToolbar<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 14) { content }
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .frame(minHeight: Theme.paneToolbarHeight)
    }
}

/// Quiet status label: always pair a readable text tint with the neutral surface.
struct StatusPill: View {
    static let surface = Theme.bg2

    let title: String
    let foreground: Color

    var body: some View {
        Text(title)
            .font(.system(size: Theme.textXs, weight: .medium))
            .foregroundStyle(foreground)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Self.surface, in: Capsule())
    }
}

/// A readable loading state with a decorative spinner and a spoken status label.
struct InlineProgressLabel: View {
    let title: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: Theme.textSm))
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A compact toolbar search or a full-width sidebar filter with the same focus treatment.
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
                GhostButton(.compact) {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .help("清空搜索")
                .accessibilityLabel("清空搜索")
            } else if let trailingHint {
                ShortcutKey(trailingHint)
            }
        }
        .padding(.leading, prominent ? 9 : 8)
        .padding(.trailing, text.isEmpty ? 8 : 2)
        .frame(maxWidth: width ?? .infinity, minHeight: prominent ? 32 : 28, alignment: .leading)
        .background(Theme.fieldSurface, in: .rect(cornerRadius: Theme.radiusSm))
        .controlOutline(in: .rect(cornerRadius: Theme.radiusSm), focused: isFocused, border: Theme.borderStrong)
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
        .onAppear {
            guard hostId == 0 else { return }
            hostId = center.registerHost()
        }
        .onDisappear {
            if hostId != 0 {
                center.unregisterHost(hostId)
                hostId = 0
            }
        }
    }
}

/// In-app confirmation dialog replacing the system .confirmationDialog:
/// the system's material and typography clash with the app palette,
/// its dark-mode destructive button renders low-contrast red-on-maroon,
/// and everything was crammed into a single bold title line. Here the
/// title/body hierarchy matches the rest of the app, and the danger
/// button uses the contrast-safe error tint.
///
/// Escape and backdrop clicks cancel. Confirmation deliberately has no
/// default keyboard shortcut.
struct ConfirmDialogView: View {
    let request: ConfirmRequest
    let dismiss: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var dialogFocused: Bool

    var body: some View {
        ZStack {
            // Backdrop: clicking it cancels (system behavior), and it
            // swallows every hit so the content below stays inert.
            Color.black.opacity(colorScheme == .dark ? 0.38 : 0.22)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { dismiss() }

            VStack(alignment: .leading, spacing: 0) {
                Text(request.title)
                    .font(Theme.sectionTitleFont)
                    .foregroundStyle(Theme.heading)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(request.message)
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 5)
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    Button(request.cancelTitle, action: dismiss)
                        .buttonStyle(OutlineButtonStyle())
                    Button(request.confirmTitle, role: request.danger ? .destructive : nil) {
                        let action = request.action
                        dismiss()
                        action()
                    }
                    .buttonStyle(PrimaryButtonStyle(danger: request.danger))
                }
                .padding(.top, 16)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .frame(width: 340)
            .outlinedSurface(radius: Theme.radiusLg, border: Theme.borderStrong)
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.42 : 0.16), radius: 16, y: 6)
            .focusable()
            .focusEffectDisabled()
            .focused($dialogFocused)
            .onAppear { dialogFocused = true }
            .background {
                // Esc cancels without making confirmation the default action.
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
    let density: ControlDensity
    let font: Font
    let hoverColor: Color
    let hoverBackground: Color
    let minHeight: CGFloat
    @ViewBuilder let label: Label

    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false
    @FocusState private var focused: Bool

    init(
        _ density: ControlDensity = .toolbar,
        font: Font? = nil,
        hoverColor: Color = Theme.fg,
        hoverBackground: Color = Theme.bg2,
        minHeight: CGFloat? = nil,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label,
    ) {
        self.action = action
        self.density = density
        self.font = font ?? .system(size: density.glyphSize)
        self.hoverColor = hoverColor
        self.hoverBackground = hoverBackground
        self.minHeight = minHeight ?? density.minHeight
        self.label = label()
    }

    var body: some View {
        let emphasized = isEnabled && (hovered || focused)
        let shape = RoundedRectangle(cornerRadius: Theme.radiusSm)
        Button(action: action) {
            label
                .font(font)
                .foregroundStyle(isEnabled ? (emphasized ? hoverColor : Theme.muted) : Theme.muted.opacity(0.4))
                .padding(density.insets)
                .frame(minWidth: density.minWidth, minHeight: minHeight)
                .contentShape(Rectangle())
                .background(emphasized ? hoverBackground : .clear, in: shape)
                .controlOutline(in: shape, focused: focused)
        }
        .buttonStyle(PressOpacityButtonStyle())
        .focused($focused)
        .onHover { hovered = $0 }
    }
}

/// Filled primary action with an on-accent label.
struct PrimaryButtonStyle: ButtonStyle {
    var danger = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(ActionButtonChrome(
            foreground: danger ? Theme.onDanger : Theme.onAccent,
            fill: danger ? Theme.errorText : Theme.primary,
            hoverFill: danger ? Theme.errorHover : Theme.primaryHover,
            pressed: configuration.isPressed,
        ))
    }
}

/// Secondary or destructive action with a quieter, transparent surface.
struct OutlineButtonStyle: ButtonStyle {
    var color: Color = Theme.fg
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(ActionButtonChrome(foreground: color, compact: compact, pressed: configuration.isPressed))
    }
}

private struct ActionButtonChrome: ViewModifier {
    let foreground: Color
    var fill: Color?
    var hoverFill: Color?
    var compact = false
    let pressed: Bool

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @State private var hovered = false

    func body(content: Content) -> some View {
        Group {
            if compact {
                styled(content, in: .rect(cornerRadius: Theme.radiusMd))
            } else {
                styled(content, in: Capsule())
            }
        }
        // Keep solid fills opaque while pressed so label contrast does not drop.
        .opacity(isEnabled ? (fill == nil && pressed ? 0.84 : 1) : 0.5)
        .onHover { hovered = $0 }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled {
                hovered = false
            }
        }
    }

    private func styled(_ content: Content, in shape: some InsettableShape) -> some View {
        let emphasized = isEnabled && (hovered || pressed)
        // Keep solid fills opaque while pressed so label contrast does not drop.
        let border: Color? = if fill != nil {
            emphasized ? foreground.opacity(pressed ? 0.55 : 0.28) : nil
        } else {
            emphasized ? foreground.opacity(0.7) : Theme.borderStrong
        }
        let surface: Color = if let fill {
            emphasized ? (hoverFill ?? fill) : fill
        } else {
            foreground.opacity(emphasized ? (pressed ? 0.14 : 0.07) : 0)
        }
        return content
            .font(.system(size: compact ? Theme.textSm : Theme.textMd, weight: .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, compact ? 10 : 14)
            .padding(.vertical, compact ? 4 : 7)
            .frame(minHeight: compact ? ControlDensity.compact.minHeight : ControlDensity.toolbar.minHeight)
            .background(surface, in: shape)
            .controlOutline(in: shape, focused: isFocused, border: border, focusTint: fill == nil ? Theme.focusRing : foreground)
            .contentShape(shape)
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
        let ownerHost = activeHostId ?? 0
        items.append(ToastItem(
            id: id, msg: msg, info: info, sticky: sticky,
            hostId: ownerHost,
        ))
        // Enforce the cap per host so transient toasts in a modal sheet
        // never evict a sticky error toast belonging to the main window.
        let hostIndices = items.indices.filter { items[$0].hostId == ownerHost }
        if hostIndices.count > Self.maxToasts {
            let overflow = hostIndices.count - Self.maxToasts
            let nonSticky = hostIndices.filter { !items[$0].sticky }
            let toRemove = Set((nonSticky + hostIndices.filter { items[$0].sticky }).prefix(overflow))
            items = items.enumerated().compactMap { toRemove.contains($0.offset) ? nil : $0.element }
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
    @Environment(\.colorScheme) private var colorScheme
    @State private var hostId = 0

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            // Each host renders only the toasts it owns (see
            // ToastCenter): a sheet's toasts never leak into the
            // window underneath, and vice versa.
            ForEach(hostId == 0 ? [] : center.items(for: hostId)) { item in
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: item.info
                        ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(item.info ? Theme.successText : Theme.errorText)
                        .padding(.top, 1)
                    Text(item.msg)
                        .font(.system(size: Theme.textSm))
                        .foregroundStyle(Theme.fg)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    GhostButton(.compact, hoverBackground: Theme.controlHighlight) {
                        center.dismiss(item.id)
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("关闭通知")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: 380)
                // Elevate above both the settings sheet and the conversation canvas.
                .outlinedSurface(
                    Theme.bg2,
                    radius: Theme.radiusLg,
                    border: item.info ? Theme.borderStrong : Theme.errorText.opacity(0.6),
                )
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.36 : 0.14), radius: 12, y: 4)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: center.items)
        .onAppear {
            guard hostId == 0 else { return }
            hostId = center.registerHost()
        }
        .onDisappear {
            if hostId != 0 {
                center.unregisterHost(hostId)
                hostId = 0
            }
        }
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
        let controlHeight = ControlDensity.toolbar.minHeight
        let height = max(Theme.windowToolbarHeight, ceil(centerY + controlHeight / 2 + 2))
        let leadingInset = isFullScreen ? 8 : trafficLights.trailing + 8
        let sidebarTitle = sidebarColumnWidth > 0 ? "隐藏侧栏" : "显示侧栏"

        HStack(spacing: 12) {
            GhostButton(action: onToggleSidebar) {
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
        .background(alignment: .leading) {
            Rectangle().fill(Theme.panelSurface).frame(width: sidebarColumnWidth)
        }
        .background(Theme.bg0)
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
        HStack(spacing: 7) {
            if let workspaceName {
                Text(workspaceName)
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.muted)
                    .truncationMode(.middle)
                    .frame(maxWidth: 104)
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(Theme.muted)
                    .fixedSize()
            }
            Text(title)
                .font(Theme.navigationTitleFont)
                .foregroundStyle(Theme.heading)
                .layoutPriority(1)
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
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

extension Notification.Name {
    /// Broadcast by RootView when ⌘F is pressed and no modal blocks the active pane.
    static let loomActivePaneFind = Notification.Name("loom.activePaneFind")
    /// Broadcast by RootView when ⌘F is pressed while the settings sheet is active.
    static let loomSettingsFind = Notification.Name("loom.settingsFind")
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
