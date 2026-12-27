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

// MARK: - Message rows

/// Renders one precomputed TranscriptModel.MessageRowModel. All
/// derivation (tool call/result pairing, diff computation, the
/// action-row turn gate) happened in TranscriptModel.build — body
/// evaluation here is pure layout, so streaming frames stay cheap.
struct MessageRow: View {
    let row: TranscriptModel.MessageRowModel
    /// Authenticated artifact loader (SessionStore.artifactData);
    /// artifact parts fall back to a plain label when absent.
    var artifactLoader: ((ContentPart.Artifact) async -> (data: Data, mediaType: String?)?)?
    var hidesInterruptedStatus = false
    var isLastRow = false
    /// True for intermediate process rows inside an expanded run (not final answer prose).
    var isProcessMessage = false
    /// Suppresses the left timeline rail when a standalone approval surfaces while its run is folded.
    var showsTimelineRail = true
    var toolRevealRequest: ToolRevealRequest?
    var approvalActions: ToolApprovalActions?
    var onOpenFileDiff: ((String) -> Void)?
    var onOpenWorkspaceFile: ((String) -> Void)?

    private var message: Message {
        row.message
    }

    var body: some View {
        switch message.role {
        case .user:
            userRow
        case .assistant:
            assistantRow
        case .system, .unknown:
            systemRow
        }
    }

    // MARK: User

    private var userRow: some View {
        VStack(alignment: .trailing, spacing: 3) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(message.parts.enumerated()), id: \.offset) { _, part in
                    switch part {
                    case let .text(text) where !text.isEmpty:
                        Text(text)
                            .font(Theme.proseFont)
                            .lineSpacing(5.5)
                            .foregroundStyle(Theme.fg)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    case let .image(image):
                        InlineImageView(mediaType: image.mediaType, data: image.data, maxDim: 320)
                    case let .artifact(artifact) where !artifact.modelOnly:
                        if let artifactLoader {
                            ArtifactBlockView(artifact: artifact, loader: artifactLoader)
                        } else {
                            Label("图片附件", systemImage: "photo")
                                .font(.system(size: Theme.textXs))
                                .foregroundStyle(Theme.muted)
                        }
                    default:
                        EmptyView()
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Theme.userBubbleSurface, in: .rect(
                topLeadingRadius: Theme.radiusXl, bottomLeadingRadius: Theme.radiusXl,
                bottomTrailingRadius: Theme.radiusSm, topTrailingRadius: Theme.radiusXl,
            ))
            .overlay {
                UnevenRoundedRectangle(
                    topLeadingRadius: Theme.radiusXl, bottomLeadingRadius: Theme.radiusXl,
                    bottomTrailingRadius: Theme.radiusSm, topTrailingRadius: Theme.radiusXl,
                )
                .strokeBorder(Theme.borderSubtle)
                .allowsHitTesting(false)
            }

            MessageActionsView(text: message.copyText, createdAt: message.createdAt, timeOnLeft: true, quiet: !isLastRow)
                .padding(.trailing, 3)
        }
        .frame(maxWidth: Theme.userMessageWidth, alignment: .trailing)
        .padding(.leading, 32)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    // MARK: Assistant

    private var assistantRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(row.items.enumerated()), id: \.offset) { _, item in
                switch item {
                case let .markdown(text):
                    if isProcessMessage {
                        ProcessTimelineItem(nodeColor: Theme.muted.opacity(0.55), dotTopOffset: 8) {
                            MarkdownText(source: text)
                                .opacity(0.88)
                        }
                    } else {
                        MarkdownText(source: text)
                    }
                case let .answerMarkdown(blocks):
                    MarkdownText(answerBlocks: blocks, artifactLoader: artifactLoader)
                case let .reasoning(reasoning):
                    ProcessTimelineItem(nodeColor: Theme.muted.opacity(0.6), dotTopOffset: 9) {
                        ReasoningBlock(
                            text: reasoning.redacted == true ? "" : (reasoning.text ?? ""),
                            durationMs: reasoning.durationMs,
                            live: false,
                        )
                    }
                case let .tool(model):
                    let callId = model.callId ?? message.id
                    let block = ToolBlock(
                        model: model, artifactLoader: artifactLoader, approvalActions: approvalActions,
                        toolRevealRequest: toolRevealRequest?.callId == callId ? toolRevealRequest : nil,
                        onOpenFileDiff: onOpenFileDiff,
                        onOpenWorkspaceFile: onOpenWorkspaceFile,
                    )
                    Group {
                        if showsTimelineRail {
                            ProcessTimelineItem(
                                nodeColor: toolTimelineNodeColor(model),
                                pulsing: model.displayStatus == .running,
                                dotTopOffset: model.isCompactReadOnly ? 9 : 13,
                            ) {
                                block
                            }
                        } else {
                            block
                        }
                    }
                    .id(ToolRevealRequest.scrollId(callId: callId, rowId: message.id))
                case let .toolDelivery(model):
                    ToolDeliveryMedia(tool: model, artifactLoader: artifactLoader)
                case let .toolGroup(group):
                    ProcessTimelineItem(nodeColor: Theme.infoText.opacity(0.8), dotTopOffset: 9) {
                        ToolGroupView(
                            group: group, rowId: message.id, artifactLoader: artifactLoader,
                            toolRevealRequest: toolRevealRequest,
                            onOpenWorkspaceFile: onOpenWorkspaceFile,
                        )
                    }
                    .id(group.id)
                case let .image(image):
                    InlineImageView(mediaType: image.mediaType, data: image.data, maxDim: 360)
                case let .artifact(artifact):
                    if let artifactLoader {
                        ArtifactBlockView(artifact: artifact, loader: artifactLoader)
                    } else {
                        Label(
                            "附件 \(artifact.id)（\(formatTokenCount(artifact.size)) B）",
                            systemImage: "paperclip",
                        )
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                    }
                }
            }

            if message.status == .interrupted, !hidesInterruptedStatus {
                Label(LoomCopy.responseInterrupted, systemImage: "exclamationmark.circle")
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.muted)
            }

            // Attach metadata only at the precomputed turn boundary.
            if row.showActions, !message.copyText.isEmpty {
                MessageActionsView(
                    text: message.copyText,
                    createdAt: message.createdAt,
                    timeOnLeft: false,
                    quiet: !isLastRow,
                )
            }
        }
    }

    // MARK: System

    private var systemRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(message.parts.enumerated()), id: \.offset) { _, part in
                if case let .text(text) = part {
                    Label {
                        Text(text).textSelection(.enabled)
                    } icon: {
                        Image(systemName: "info.circle").accessibilityHidden(true)
                    }
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.muted)
                }
            }
        }
        .frame(maxWidth: Theme.proseWidth, alignment: .leading)
    }
}

extension MessageRow: Equatable {
    /// The body depends only on the precomputed render model: the
    /// artifact loader is a stable behavior closure (SessionStore's
    /// artifactData) whose closure IDENTITY changes on every ChatView
    /// rebuild — comparing it would defeat the memoization. With
    /// `.equatable()` SwiftUI skips body evaluation for history rows
    /// untouched by a streaming frame (previously every 40ms delta
    /// flush re-evaluated every row in the transcript).
    static func == (lhs: MessageRow, rhs: MessageRow) -> Bool {
        lhs.row == rhs.row && lhs.hidesInterruptedStatus == rhs.hidesInterruptedStatus
            && lhs.isLastRow == rhs.isLastRow
            && lhs.isProcessMessage == rhs.isProcessMessage
            && lhs.showsTimelineRail == rhs.showsTimelineRail
            && lhs.toolRevealRequest == rhs.toolRevealRequest
            && lhs.approvalActions?.shortcutsEnabled == rhs.approvalActions?.shortcutsEnabled
            && lhs.approvalActions?.resolvingIds == rhs.approvalActions?.resolvingIds
    }
}

/// Collapsed result projection. Never invoke ToolBlock: its header, status,
/// output and inline diff belong exclusively to the source process.
struct DeliveryRow: View {
    let row: TranscriptModel.DeliveryRowModel
    var artifactLoader: ((ContentPart.Artifact) async -> (data: Data, mediaType: String?)?)?
    let onShowProcess: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(row.items.enumerated()), id: \.offset) { _, item in
                switch item {
                case let .image(image):
                    InlineImageView(mediaType: image.mediaType, data: image.data, maxDim: 360)
                case let .artifact(artifact):
                    artifactView(artifact)
                case let .tool(tool):
                    toolDelivery(tool)
                case let .toolGroup(group):
                    ForEach(group.tools.indices, id: \.self) { index in
                        toolDelivery(group.tools[index])
                    }
                default:
                    EmptyView()
                }
            }
        }
    }

    @ViewBuilder private func artifactView(_ artifact: ContentPart.Artifact) -> some View {
        if let artifactLoader {
            ArtifactBlockView(artifact: artifact, loader: artifactLoader)
        } else {
            Label("附件 \(artifact.id)（\(formatTokenCount(artifact.size)) B）", systemImage: "paperclip")
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
        }
    }

    @ViewBuilder private func toolDelivery(_ tool: ToolRenderModel) -> some View {
        if tool.hasDelivery(showsReview: false) {
            ToolDeliveryMedia(tool: tool, artifactLoader: artifactLoader)
        }
        if row.showsReview, tool.needsReview {
            let title = "查看改动\(tool.target.map { " · \($0)" } ?? "")"
            GhostButton(.inline, font: .system(size: Theme.textSm)) {
                onShowProcess(tool.callId)
            } label: {
                Label(title, systemImage: "square.and.pencil")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .help(title)
            .accessibilityHint("展开执行过程并定位改动")
        }
    }
}

extension DeliveryRow: Equatable {
    static func == (lhs: DeliveryRow, rhs: DeliveryRow) -> Bool {
        lhs.row == rhs.row
    }
}

/// Display tool results without the command, log or diff chrome.
private struct ToolDeliveryMedia: View {
    let tool: ToolRenderModel
    var artifactLoader: ((ContentPart.Artifact) async -> (data: Data, mediaType: String?)?)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("来源：\(tool.name)\(tool.target.map { " · \($0)" } ?? "")")
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
                .truncationMode(.middle)
            ForEach(tool.images.indices, id: \.self) { index in
                InlineImageView(mediaType: tool.images[index].mediaType, data: tool.images[index].data, maxDim: 360)
            }
            ForEach(tool.deliveryArtifacts, id: \.id) { artifact in
                if let artifactLoader {
                    ArtifactBlockView(artifact: artifact, loader: artifactLoader)
                } else {
                    Label("附件 \(artifact.id)（\(formatTokenCount(artifact.size)) B）", systemImage: "paperclip")
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                }
            }
        }
    }
}

// MARK: - Message metadata

/// The action row follows the user's trailing edge or the assistant's leading edge.
struct MessageActionsView: View {
    let text: String
    let createdAt: Date?
    var timeOnLeft = false
    var quiet = false
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if !text.isEmpty || createdAt != nil {
            HStack(spacing: 4) {
                if timeOnLeft {
                    timestamp
                    copyButton
                } else {
                    copyButton
                    timestamp
                }
            }
            .opacity(quiet && !hovered ? 0.44 : 1)
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered)
        }
    }

    @ViewBuilder private var copyButton: some View {
        if !text.isEmpty {
            TranscriptCopyButton(text: text, title: "复制消息")
        }
    }

    @ViewBuilder private var timestamp: some View {
        if let createdAt {
            Text(formatMessageTime(createdAt))
                .font(.system(size: Theme.textXs))
                .monospacedDigit()
                .foregroundStyle(Theme.muted)
        }
    }
}

private struct TranscriptCopyButton: View {
    let text: String
    let title: String
    var tooltip: String?

    @State private var copyToken: UUID?

    var body: some View {
        GhostButton(.compact) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copyToken = UUID()
        } label: {
            if copyToken != nil {
                Image(systemName: "checkmark").foregroundStyle(Theme.successText)
            } else {
                Image(systemName: "doc.on.doc")
            }
        }
        .help(copyToken != nil ? LoomCopy.copied : (tooltip ?? title))
        .accessibilityLabel(copyToken != nil ? LoomCopy.copied : title)
        .task(id: copyToken) {
            guard copyToken != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled {
                copyToken = nil
            }
        }
    }
}

// MARK: - Transcript timeline & disclosures

/// Left-edge vertical timeline rail for Scheme A: visually separates process steps
/// (reasoning, tool exploration, commands, edits, intermediate notes) from full-width answers.
struct ProcessTimelineItem<Content: View>: View {
    let nodeColor: Color
    var pulsing = false
    var dotTopOffset: CGFloat = 10
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(.leading, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                ZStack(alignment: .top) {
                    Rectangle()
                        .fill(Theme.fg.opacity(0.14))
                        .frame(width: 1.5)
                        .padding(.vertical, 2)
                    if pulsing {
                        PulsingDot(color: nodeColor, size: 7)
                            .padding(.top, max(0, dotTopOffset - 0.5))
                    } else {
                        Circle()
                            .fill(nodeColor)
                            .frame(width: 6, height: 6)
                            .padding(.top, dotTopOffset)
                    }
                }
                .frame(width: 12)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }
}

func toolTimelineNodeColor(_ model: ToolRenderModel) -> Color {
    if let maxRisk = model.approvals.pending.map(\.risk).max() {
        return maxRisk >= 3 ? Theme.errorText : Theme.warningText
    }
    if model.needsAttention {
        return model.displayStatus == .failed ? Theme.errorText : Theme.warningText
    }
    if model.displayStatus == .running || model.isCommandTool {
        return Theme.primary
    }
    if model.isFileEditTool {
        return Theme.warningText
    }
    if model.isCompactReadOnly {
        return Theme.infoText.opacity(0.8)
    }
    return Theme.muted
}

struct ReasoningBlock: View {
    let text: String
    var durationMs: Int64?
    var live: Bool
    @State private var expanded = false
    @State private var hovered = false
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var active: Bool {
        live && durationMs == nil
    }

    private var headerTitle: String {
        if active {
            return LoomCopy.reasoningInProgress
        }
        if let durationMs {
            return "已思考 \(formatDuration(durationMs))"
        }
        return LoomCopy.reasoning
    }

    /// Trailing excerpt for the subtle 2-3 line live preview while streaming.
    private var livePreviewExcerpt: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lines = trimmed.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let tail = lines.suffix(3).joined(separator: "\n")
        return String(tail.suffix(260))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(reduceMotion ? nil : Theme.springSnappy) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text(headerTitle)
                        .font(.system(size: Theme.textSm, weight: active ? .medium : .regular))
                        .foregroundStyle(active ? Theme.primaryText : (hovered || focused || expanded ? Theme.fg : Theme.muted))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.muted)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .animation(reduceMotion ? nil : Theme.springSnappy, value: expanded)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(hovered || focused ? Theme.bg1 : .clear, in: .rect(cornerRadius: Theme.radiusSm))
                .controlOutline(in: .rect(cornerRadius: Theme.radiusSm), focused: focused, border: .clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressOpacityButtonStyle())
            .focused($focused)
            .onHover { hovered = $0 }
            .padding(.leading, -6)
            .accessibilityValue(expanded ? LoomCopy.expanded : LoomCopy.collapsed)
            .accessibilityHint(expanded ? "收起推理详情" : "查看推理详情")

            if active, !expanded, !livePreviewExcerpt.isEmpty {
                Button {
                    withAnimation(reduceMotion ? nil : Theme.springSnappy) { expanded = true }
                } label: {
                    Text(livePreviewExcerpt)
                        .font(.system(size: Theme.textSm))
                        .italic()
                        .lineSpacing(4)
                        .foregroundStyle(Theme.muted)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .mask(
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0),
                                    .init(color: .black, location: 0.34),
                                    .init(color: .black, location: 1),
                                ],
                                startPoint: .top,
                                endPoint: .bottom,
                            ),
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("点击展开完整思考过程")
                .transition(.opacity)
            }

            if expanded {
                let reasoningText = Text(text.isEmpty ? (active ? "正在等待推理内容…" : LoomCopy.reasoningRedacted) : text)
                    .font(.system(size: Theme.textSm))
                    .lineSpacing(5)
                    .foregroundStyle(Theme.muted)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ViewThatFits(in: .vertical) {
                    reasoningText.fixedSize(horizontal: false, vertical: true)
                    ScrollView { reasoningText }
                        .defaultScrollAnchor(active ? .bottom : .top)
                }
                .frame(maxHeight: 280)
                .padding(.vertical, 2)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .frame(maxWidth: Theme.proseWidth, alignment: .leading)
    }
}

/// Completed read-only tools start collapsed as a quiet borderless timeline row;
/// expansion renders compact single-line tool rows with full output disclosures.
struct ToolGroupView: View {
    let group: ToolGroupModel
    let rowId: String
    var artifactLoader: ((ContentPart.Artifact) async -> (data: Data, mediaType: String?)?)?
    var toolRevealRequest: ToolRevealRequest?
    var onOpenWorkspaceFile: ((String) -> Void)?
    @State private var expanded = false
    @State private var hovered = false
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(reduceMotion ? nil : Theme.springSnappy) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Text("探索了 \(group.tools.count) 处")
                        .font(.system(size: Theme.textSm, weight: .medium))
                        .foregroundStyle(hovered || focused || expanded ? Theme.fg : Theme.hint)
                        .fixedSize()
                    if let preview = group.targetPreview {
                        Text(preview)
                            .font(Theme.monoXs)
                            .foregroundStyle(Theme.muted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        Text(group.verbs.joined(separator: "、"))
                            .font(.system(size: Theme.textXs))
                            .foregroundStyle(Theme.muted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    if let combined = group.combinedDurationMs {
                        Text(formatDuration(combined))
                            .font(Theme.monoXs)
                            .foregroundStyle(Theme.muted)
                            .fixedSize()
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.muted)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .animation(reduceMotion ? nil : Theme.springSnappy, value: expanded)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(hovered || focused ? Theme.bg1 : .clear, in: .rect(cornerRadius: Theme.radiusMd))
                .controlOutline(in: .rect(cornerRadius: Theme.radiusMd), focused: focused, border: .clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressOpacityButtonStyle())
            .focused($focused)
            .onHover { hovered = $0 }
            .padding(.leading, -6)
            .help("\(LoomCopy.toolCallCount(group.tools.count)) · \(group.verbs.joined(separator: "、"))")
            .accessibilityLabel("\(LoomCopy.toolCallCount(group.tools.count)) · \(group.verbs.joined(separator: "、"))")
            .accessibilityValue(expanded ? LoomCopy.expanded : LoomCopy.collapsed)
            .accessibilityHint(expanded ? "收起工具详情" : "展开工具详情")

            if expanded {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(group.tools.indices, id: \.self) { index in
                        let tool = group.tools[index]
                        ToolBlock(
                            model: tool,
                            artifactLoader: artifactLoader,
                            grouped: true,
                            onOpenWorkspaceFile: onOpenWorkspaceFile,
                        )
                        .id(ToolRevealRequest.scrollId(callId: tool.callId ?? "\(group.id)-\(index)", rowId: rowId))
                    }
                }
                .padding(.top, 2)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .onChange(of: toolRevealRequest, initial: true) { _, request in
            // Reveal on mount as well as on navigation. A different or cleared
            // target never overrides the user's expanded/collapsed state.
            if group.containsTool(callId: request?.callId) {
                expanded = true
            }
        }
    }
}

// MARK: - Tool calls

/// Tiered Scheme A tool rendering:
/// - Read-only exploration: lightweight borderless single-line timeline row (hover-tinted).
/// - Commands: terminal-styled card with `$` prompt and exit status pill.
/// - File edits: structured card with `+N -M` counts, inline diff, and explorer jump.
/// - Approvals & failures: prominent 3pt left accent bar + subtle tint.
struct ToolBlock: View {
    let model: ToolRenderModel
    /// Authenticated loader for result artifacts, including command attachments.
    var artifactLoader: ((ContentPart.Artifact) async -> (data: Data, mediaType: String?)?)?
    var approvalActions: ToolApprovalActions?
    var toolRevealRequest: ToolRevealRequest?
    var grouped = false
    var onOpenFileDiff: ((String) -> Void)?
    var onOpenWorkspaceFile: ((String) -> Void)?

    @State private var targetExpanded = false
    @State private var outputExpanded = false
    @State private var reviewExpanded = false
    @State private var diagnosticExpanded = false
    @State private var headerHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var useCompactRow: Bool {
        grouped || model.isCompactReadOnly
    }

    private var hasToggleableOutput: Bool {
        !(model.distinctOutput?.isEmpty ?? true)
    }

    private var usesTerminalHeader: Bool {
        !useCompactRow && model.isCommandTool
    }

    var body: some View {
        let pendingRisk = model.approvals.pending.map(\.risk).max()
        let approvalAccent: Color? = pendingRisk.map { $0 >= 3 ? Theme.errorText : Theme.warningText }
        return VStack(alignment: .leading, spacing: useCompactRow ? 5 : 8) {
            headerRow.background {
                // A running status lives in the header, not the potentially
                // tall output/diff below it. Only live draft tools can run.
                if model.status == .running, let callId = model.callId {
                    Color.clear
                        .modifier(TranscriptScrollTarget(target: .liveTool(callId)))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            approvalDetails

            if let error = model.errorMessage, !error.isEmpty {
                diagnosticDetails(error)
            }
            if let output = model.distinctOutput, !output.isEmpty {
                if useCompactRow || usesTerminalHeader {
                    if outputExpanded {
                        expandedOutputWell(output)
                    }
                } else {
                    outputDisclosure(output)
                }
            }
            ForEach(model.images.indices, id: \.self) { index in
                InlineImageView(
                    mediaType: model.images[index].mediaType,
                    data: model.images[index].data,
                    maxDim: 360,
                )
            }
            if let artifactLoader {
                ForEach(model.artifacts, id: \.id) { artifact in
                    ArtifactBlockView(artifact: artifact, loader: artifactLoader)
                }
            }
            if let diff = model.diff, !diff.isEmpty {
                DiffView(diff: diff, target: model.target, revealRequest: toolRevealRequest)
            }
        }
        .padding(.leading, useCompactRow ? 6 : (approvalAccent != nil ? Theme.chromeInset + 4 : Theme.chromeInset))
        .padding(.trailing, useCompactRow ? 6 : Theme.chromeInset)
        .padding(.vertical, useCompactRow ? 4 : 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            useCompactRow
                ? (headerHovered ? Theme.bg1 : .clear)
                : Theme.cardSurface,
            in: .rect(cornerRadius: useCompactRow ? Theme.radiusMd : Theme.radiusLg),
        )
        .overlay {
            if let approvalAccent {
                RoundedRectangle(cornerRadius: Theme.radiusLg)
                    .fill(approvalAccent.opacity(0.04))
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .leading) {
            if let approvalAccent {
                Capsule()
                    .fill(approvalAccent)
                    .frame(width: 3)
                    .padding(.vertical, 8)
                    .padding(.leading, 4)
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            if let approvalAccent {
                RoundedRectangle(cornerRadius: Theme.radiusLg)
                    .strokeBorder(approvalAccent.opacity(0.32))
                    .allowsHitTesting(false)
            } else if !useCompactRow {
                RoundedRectangle(cornerRadius: Theme.radiusLg)
                    .strokeBorder(Theme.borderSubtle)
                    .allowsHitTesting(false)
            }
        }
        .padding(.leading, useCompactRow ? -6 : 0)
        .onChange(of: toolRevealRequest, initial: true) { _, request in
            guard let request, request.callId == model.callId, model.needsAttention else { return }
            if model.displayStatus == .approvalDenied, !model.approvals.results.isEmpty {
                reviewExpanded = true
            } else if model.errorMessage?.isEmpty == false {
                diagnosticExpanded = true
            } else if model.distinctOutput?.isEmpty == false {
                outputExpanded = true
            }
        }
    }

    private func diagnosticDetails(_ error: String) -> some View {
        DisclosureGroup(isExpanded: $diagnosticExpanded) {
            VStack(alignment: .trailing, spacing: 4) {
                errorPreview(error)
                TranscriptCopyButton(text: error, title: "复制诊断")
            }
            .padding(.top, 4)
        } label: {
            Text(LoomCopy.errorDetails)
                .font(.system(size: Theme.textSm))
                .foregroundStyle(Theme.muted)
        }
    }

    private func errorPreview(_ error: String) -> some View {
        let content = Text(verbatim: error)
            .font(.system(size: Theme.textSm))
            .foregroundStyle(Theme.fg)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        return ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }
        }
        .frame(maxHeight: 110)
        .padding(.leading, Theme.chromeInset)
        .overlay(alignment: .leading) { Hairline(axis: .vertical).allowsHitTesting(false) }
    }

    @ViewBuilder private var approvalDetails: some View {
        if let approvalActions, !model.approvals.pending.isEmpty {
            ForEach(model.approvals.pending, id: \.approvalId) { request in
                ApprovalCard(
                    approval: request, shortcutsEnabled: approvalActions.shortcutsEnabled,
                    resolving: approvalActions.resolvingIds.contains(request.approvalId),
                ) { decision in
                    approvalActions.resolve(request, decision)
                }
                .modifier(TranscriptScrollTarget(target: .approval(request.scrollId)))
            }
        }
        if !model.approvals.results.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { reviewExpanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: reviewExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .medium))
                        Text("审批详情")
                    }
                    .foregroundStyle(Theme.muted)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(reviewExpanded ? LoomCopy.expanded : LoomCopy.collapsed)
                if reviewExpanded {
                    ForEach(model.approvals.results) { result in
                        ToolApprovalReceipt(result: result)
                    }
                }
            }
            .font(.system(size: Theme.textSm))
        }
    }

    private var headerRow: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(reduceMotion ? nil : Theme.springSnappy) {
                    if useCompactRow || usesTerminalHeader, hasToggleableOutput {
                        outputExpanded.toggle()
                        targetExpanded = outputExpanded
                    } else if model.target?.isEmpty == false {
                        targetExpanded.toggle()
                    }
                }
            } label: {
                headerContent
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { headerHovered = $0 }
            .help(model.target ?? model.name)

            if model.isFileEditTool, let path = model.workspaceRelativePath, let onOpenFileDiff {
                GhostButton(.compact) {
                    onOpenFileDiff(path)
                } label: {
                    Image(systemName: "sidebar.right")
                }
                .help("在右侧工作区面板中查看差异")
                .accessibilityLabel("在工作区面板中查看 \(path) 的差异")
            } else if model.isFileReadTool, let path = model.workspaceRelativePath, let onOpenWorkspaceFile {
                GhostButton(.compact) {
                    onOpenWorkspaceFile(path)
                } label: {
                    Image(systemName: "sidebar.right")
                }
                .help("在右侧工作区面板中预览文件")
                .accessibilityLabel("在工作区面板中预览 \(path)")
            }
        }
    }

    private var headerContent: some View {
        HStack(spacing: 8) {
            if usesTerminalHeader {
                Text("$")
                    .font(.system(size: Theme.textSm, weight: .bold, design: .monospaced))
                    .foregroundStyle(Theme.primaryText)
                    .frame(width: 14, alignment: .center)
                    .accessibilityHidden(true)

                Text(model.target?.isEmpty == false ? model.target! : ToolMeta.verb(for: model.name))
                    .font(Theme.monoXs)
                    .foregroundStyle(Theme.fg)
                    .lineLimit(targetExpanded ? nil : 1)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Image(systemName: ToolMeta.icon(for: model.name))
                    .font(.system(size: Theme.textXs, weight: .medium))
                    .foregroundStyle(useCompactRow ? Theme.muted : Theme.hint)
                    .frame(width: 16, height: 20)
                    .accessibilityHidden(true)

                Text(ToolMeta.verb(for: model.name))
                    .font(.system(size: Theme.textSm, weight: useCompactRow ? .regular : .medium))
                    .foregroundStyle(useCompactRow ? Theme.hint : Theme.fg)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 145, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)

                if let target = model.target, !target.isEmpty {
                    Text(target)
                        .font(Theme.monoXs)
                        .foregroundStyle(Theme.muted)
                        .lineLimit(targetExpanded ? nil : 1)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if model.isFileEditTool, let counts = model.diffLineCounts, counts.added > 0 || counts.removed > 0 {
                    DiffChangeCounts(added: counts.added, removed: counts.removed)
                        .fixedSize()
                }
            }

            Spacer(minLength: 4)

            if model.approvals.pending.isEmpty || approvalActions == nil {
                if usesTerminalHeader, let code = model.commandExitCode, model.displayStatus == .success || model.displayStatus == .failed {
                    StatusPill(
                        title: "exit \(code)",
                        foreground: code == 0 ? Theme.successText : Theme.errorText,
                    )
                    .fixedSize()
                } else if !useCompactRow || model.displayStatus != .success {
                    statusView.fixedSize()
                }
            } else {
                StatusPill(title: LoomCopy.awaitingApproval, foreground: Theme.warningText)
                    .fixedSize()
            }

            if let durationMs = model.executionDurationMs {
                Text(formatDuration(durationMs))
                    .font(Theme.monoXs)
                    .foregroundStyle(Theme.muted)
                    .fixedSize()
            }

            if useCompactRow || usesTerminalHeader, hasToggleableOutput {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.muted)
                    .rotationEffect(.degrees(outputExpanded ? 90 : 0))
                    .animation(reduceMotion ? nil : Theme.springSnappy, value: outputExpanded)
                    .accessibilityHidden(true)
            }
        }
        .font(.system(size: Theme.textXs))
    }

    private func expandedOutputWell(_ output: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                let outputText = Text(output)
                    .font(Theme.monoSm)
                    .lineSpacing(4.5)
                    .foregroundStyle(Theme.fg)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                ViewThatFits(in: .vertical) {
                    outputText.fixedSize(horizontal: false, vertical: true)
                    ScrollView { outputText }
                }
                .frame(maxHeight: 200)
                .outlinedSurface(Theme.codeWellSurface, radius: Theme.radiusSm, border: Theme.borderSubtle)

                TranscriptCopyButton(
                    text: model.fullOutput ?? output,
                    title: model.commandOutputFormatted ? "复制预览" : "复制输出",
                    tooltip: model.commandOutputFormatted && !model.outputAttachments.isEmpty
                        ? "复制命令输出预览；完整输出可在附件中复制" : nil,
                )
                .padding(4)
            }
            if let artifactLoader {
                ForEach(model.outputAttachments, id: \.name) { entry in
                    RunCmdAttachmentView(name: entry.name, artifact: entry.artifact, loader: artifactLoader)
                }
            }
        }
    }

    /// Success is icon-only (the common case — repeated "Succeeded"
    /// labels are noise); failure and cancellation keep icon + label.
    @ViewBuilder private var statusView: some View {
        switch model.displayStatus {
        case .pending:
            Text("待执行").foregroundStyle(Theme.muted)
        case .awaitingResult:
            Text("等待结果").foregroundStyle(Theme.muted)
        case .unknown:
            Label("结果未知", systemImage: "questionmark.circle").foregroundStyle(Theme.warningText)
        case .running:
            HStack(spacing: 4) {
                PulsingDot(color: Theme.success, period: 1.2)
                Text(LoomCopy.running)
            }
            .font(.system(size: Theme.textSm, weight: .semibold))
            .foregroundStyle(Theme.successText)
        case .success:
            Image(systemName: "checkmark")
                .font(.system(size: Theme.textXs, weight: .semibold))
                .foregroundStyle(Theme.successText)
                .help("执行成功")
                .accessibilityLabel("执行成功")
        case .failed:
            Label("执行失败", systemImage: "xmark.circle").foregroundStyle(Theme.errorText)
        case .preparationFailed:
            Label("准备失败 · 未执行", systemImage: "exclamationmark.circle").foregroundStyle(Theme.warningText)
        case .approvalDenied:
            Label(LoomCopy.approvalNotExecuted, systemImage: "xmark.shield").foregroundStyle(Theme.warningText)
        case .permissionBlocked:
            Label("权限阻止 · 未执行", systemImage: "shield").foregroundStyle(Theme.warningText)
        case .cancelled:
            HStack(spacing: 4) {
                Image(systemName: "nosign")
                Text("已取消")
            }
            .font(.system(size: Theme.textSm, weight: .semibold))
            .foregroundStyle(Theme.muted)
        }
    }

    // MARK: Output (.tool-output disclosure)

    private func outputDisclosure(_ output: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { outputExpanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: outputExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9))
                        Text(model.commandOutputFormatted
                            ? "输出预览\(model.commandOutputTruncated ? " · 已截断" : "")"
                            : "输出 · \(output.count) 个字符\(output.hasSuffix("\n…") ? " · 已截断" : "")")
                            .font(.system(size: Theme.textSm))
                        Spacer()
                    }
                    .foregroundStyle(Theme.muted)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(outputExpanded ? LoomCopy.expanded : LoomCopy.collapsed)

                TranscriptCopyButton(
                    text: model.fullOutput ?? output,
                    title: model.commandOutputFormatted ? "复制预览" : "复制输出",
                    tooltip: model.commandOutputFormatted && !model.outputAttachments.isEmpty
                        ? "复制命令输出预览；完整输出可在附件中复制" : nil,
                )
            }

            if outputExpanded {
                let outputText = Text(output)
                    .font(Theme.monoSm)
                    .lineSpacing(4.5)
                    .foregroundStyle(Theme.fg)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                ViewThatFits(in: .vertical) {
                    outputText.fixedSize(horizontal: false, vertical: true)
                    ScrollView { outputText }
                }
                .frame(maxHeight: 200)
                .outlinedSurface(Theme.codeWellSurface, radius: Theme.radiusSm, border: Theme.borderSubtle)
                if let artifactLoader {
                    ForEach(model.outputAttachments, id: \.name) { entry in
                        RunCmdAttachmentView(name: entry.name, artifact: entry.artifact, loader: artifactLoader)
                    }
                }
            }
        }
    }
}

/// Original command stream controls live inside the single output disclosure.
private struct RunCmdAttachmentView: View {
    let name: String
    let artifact: ContentPart.Artifact
    let loader: (ContentPart.Artifact) async -> (data: Data, mediaType: String?)?

    private enum PendingAction {
        case copy, download
    }

    @State private var data: Data?
    @State private var loading = false
    @State private var expanded = false
    @State private var failed = false
    @State private var copyFeedbackID: UUID?
    @State private var pendingAction: PendingAction?

    private var copied: Bool {
        copyFeedbackID != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Button {
                    expanded.toggle()
                    if expanded {
                        load()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        Text("\(name) · 完整输出 · \(artifact.size.map(String.init) ?? "?") B")
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer()
                Button(copied ? LoomCopy.copied : "复制完整输出") {
                    load(action: .copy)
                }
                .buttonStyle(PressOpacityButtonStyle())
                Button("下载") {
                    load(action: .download)
                }
                .buttonStyle(PressOpacityButtonStyle())
            }
            .font(.system(size: Theme.textXs))
            .foregroundStyle(Theme.muted)
            if loading, expanded {
                InlineProgressLabel(title: "正在加载输出…")
            }
            if failed {
                HStack(spacing: 8) {
                    Text("无法加载输出附件").foregroundStyle(Theme.warningText)
                    Button("重试") {
                        if pendingAction == nil {
                            expanded = true
                        }
                        load(action: pendingAction)
                    }
                    .buttonStyle(.link)
                    .font(.system(size: Theme.textXs))
                }
            }
            if expanded, let data {
                let attachmentText = Text(String(decoding: data, as: UTF8.self).prefix(8000))
                    .font(Theme.monoSm)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ViewThatFits(in: .vertical) {
                    attachmentText.fixedSize(horizontal: false, vertical: true)
                    ScrollView {
                        attachmentText.fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxHeight: 200)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.bg0, in: RoundedRectangle(cornerRadius: Theme.radiusSm))
        .task(id: copyFeedbackID) {
            guard let feedbackID = copyFeedbackID else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled, copyFeedbackID == feedbackID {
                copyFeedbackID = nil
            }
        }
    }

    private func perform(_ action: PendingAction, on bytes: Data) {
        switch action {
        case .copy:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(String(decoding: bytes, as: UTF8.self), forType: .string)
            copyFeedbackID = UUID()
        case .download:
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "\(name).txt"
            if panel.runModal() == .OK, let url = panel.url {
                do {
                    try bytes.write(to: url)
                } catch {
                    ToastCenter.shared.post("保存输出失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func load(action: PendingAction? = nil) {
        if let data {
            if let action {
                perform(action, on: data)
            }
            return
        }
        if let action {
            pendingAction = action
        }
        guard !loading else { return }
        loading = true
        failed = false
        Task {
            let entry = await loader(artifact)
            loading = false
            if let entry {
                data = entry.data
                let queued = pendingAction
                pendingAction = nil
                if let queued {
                    perform(queued, on: entry.data)
                }
            } else {
                failed = true
            }
        }
    }
}

// MARK: - Tool kind metadata (WebUI TOOL_META)

enum ToolMeta {
    static func icon(for toolName: String) -> String {
        if toolName.hasPrefix("mcp__") {
            return "cable.connector"
        }
        switch toolName {
        case "read_file": return "eye"
        case "list_dir": return "folder"
        case "glob", "grep", "search", "search_text", "web_search": return "magnifyingglass"
        case "edit": return "square.and.pencil"
        case "write": return "doc"
        case "run_cmd", "exec_session", "write_stdin": return "terminal"
        case "delegate_task": return "cpu"
        case "update_plan": return "checkmark.square"
        case "update_goal": return "star"
        case "view_image", "present_image", "generate_image": return "photo"
        case "web_fetch": return "arrow.down.circle"
        case "kb_search", "kb_read": return "externaldrive"
        case "read_skill": return "puzzlepiece"
        default: return "gearshape"
        }
    }

    /// Display-only action; the protocol name remains available as a tooltip.
    static func verb(for toolName: String) -> String {
        if toolName.hasPrefix("mcp__") {
            let stripped = String(toolName.dropFirst(5))
            return stripped.isEmpty ? "mcp" : stripped
        }
        switch toolName {
        case "read_file": return "读取文件"
        case "list_dir": return "列出目录"
        case "glob": return "匹配文件"
        case "grep", "search", "search_text": return "搜索内容"
        case "edit": return "编辑文件"
        case "write": return "写入文件"
        case "run_cmd": return "运行命令"
        case "exec_session": return "执行命令"
        case "write_stdin": return "写入标准输入"
        case "delegate_task": return "委派任务"
        case "update_plan": return "更新计划"
        case "update_goal": return "更新目标"
        case "view_image": return "查看图片"
        case "present_image": return "展示图片"
        case "generate_image": return "生成图片"
        case "web_fetch": return "获取网页"
        case "web_search": return "搜索网页"
        case "kb_search": return "搜索知识库"
        case "kb_read": return "读取知识库"
        case "read_skill": return "读取技能"
        default: return toolName.isEmpty ? "工具" : toolName
        }
    }
}

// MARK: - Artifact blocks (.block-artifact)

/// Artifact reference, dispatched by media type (WebUI ArtifactBlock):
/// images render inline (click to zoom), text-like artifacts get an
/// expandable mono preview + download, other binaries a download row.
struct ArtifactBlockView: View {
    let artifact: ContentPart.Artifact
    let loader: (ContentPart.Artifact) async -> (data: Data, mediaType: String?)?
    var fillsProseWidth = false

    @State private var entry: (data: Data, mediaType: String?)?
    @State private var decodedImage: NSImage?
    @State private var failed = false
    @State private var expanded = false

    private var mediaType: String {
        artifact.mediaType ?? entry?.mediaType ?? ""
    }

    private var isImage: Bool {
        mediaType.hasPrefix("image/")
    }

    private var isText: Bool {
        mediaType.hasPrefix("text/") || mediaType == "application/json"
    }

    var body: some View {
        content
            .task(id: artifact.id) {
                entry = nil
                decodedImage = nil
                failed = false
                expanded = false
                if let loaded = await loader(artifact) {
                    entry = loaded
                    let resolvedType = artifact.mediaType ?? loaded.mediaType ?? ""
                    if resolvedType.hasPrefix("image/") {
                        decodedImage = NSImage(data: loaded.data)
                    }
                } else {
                    failed = true
                }
            }
    }

    @ViewBuilder private var content: some View {
        if isImage {
            imageContent
        } else {
            fileContent
        }
    }

    // MARK: image/* → inline image (+ zoom sheet)

    @ViewBuilder private var imageContent: some View {
        if failed || (entry != nil && decodedImage == nil) {
            ArtifactNotice(text: "无法加载图片")
        } else if let image = decodedImage {
            Button {
                NotificationCenter.default.post(name: .loomZoomImage, object: image)
            } label: {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: fillsProseWidth ? .infinity : 360, maxHeight: fillsProseWidth ? nil : 360)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radiusMd))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.radiusMd)
                            .strokeBorder(Theme.borderSubtle),
                    )
            }
            .buttonStyle(.plain)
            .help("点击放大图片")
            .accessibilityLabel("放大图片")
        } else {
            // Loading: an empty block, like the WebUI's placeholder.
            RoundedRectangle(cornerRadius: Theme.radiusMd)
                .fill(Theme.bg1)
                .frame(width: fillsProseWidth ? nil : 240, height: 120)
                .frame(maxWidth: fillsProseWidth ? .infinity : nil)
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.radiusMd)
                        .strokeBorder(Theme.borderSubtle),
                )
        }
    }

    // MARK: non-image → summary row (+ text preview / download)

    private var fileContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if isText, !failed {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.muted)
                        .frame(width: 12)
                }
                Text("\(isText ? "输出附件" : "附件") · \(mediaType.isEmpty ? "二进制" : mediaType) · \(Self.formatBytes(artifact.size ?? Int64(entry?.data.count ?? 0)))")
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.fg)
                Spacer()
                if let data = entry?.data {
                    Button("下载") { save(data: data) }
                        .font(.system(size: Theme.textXs))
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.primaryText)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .onTapGesture {
                if isText, !failed {
                    expanded.toggle()
                }
            }

            if failed {
                ArtifactNotice(text: "无法加载附件")
            } else if isText, expanded, let data = entry?.data {
                Text(String(decoding: data, as: UTF8.self).prefix(8000))
                    .font(Theme.monoSm)
                    .foregroundStyle(Theme.fg)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .overlay(alignment: .top) {
                        Hairline(axis: .horizontal)
                    }
            }
        }
        .background(Theme.bg1, in: RoundedRectangle(cornerRadius: Theme.radiusMd))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radiusMd)
                .strokeBorder(Theme.borderStrong),
        )
    }

    private func save(data: Data) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = artifact.id
            .replacingOccurrences(of: "art_sha256_", with: "artifact-")
            .prefix(24) + Self.fileExtension(for: mediaType)
        if panel.runModal() == .OK, let url = panel.url {
            try? data.write(to: url)
        }
    }

    private static func fileExtension(for mediaType: String) -> String {
        switch mediaType {
        case "image/png": ".png"
        case "image/jpeg": ".jpg"
        case "image/gif": ".gif"
        case "image/webp": ".webp"
        case "application/json": ".json"
        case let t where t.hasPrefix("text/"): ".txt"
        default: ""
        }
    }

    /// fmtBytes (WebUI lib/format): 741B · 189kB · 2.3MB.
    private static func formatBytes(_ value: Int64) -> String {
        if value < 1024 {
            return "\(value)B"
        }
        if value < 1024 * 1024 {
            return "\(value / 1024)kB"
        }
        return String(format: "%.1fMB", Double(value) / 1_048_576)
    }
}

/// The warn notice shown when an artifact/image fails to load.
private struct ArtifactNotice: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: Theme.textSm))
            .foregroundStyle(Theme.warningText)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                Theme.warning.opacity(0.09),
                in: RoundedRectangle(cornerRadius: Theme.radiusMd),
            )
    }
}

extension Notification.Name {
    /// Posted by any zoomable image (object: NSImage) — RootView hosts
    /// the singleton lightbox overlay, like the WebUI's module-level
    /// lightbox element.
    static let loomZoomImage = Notification.Name("loom.zoomImage")
}

/// Window-level image lightbox (WebUI images.tsx): a dim overlay over
/// the whole window — backdrop click, the × button, or Esc all close
/// it. The image fits ~86% of the WINDOW (scaled down when larger,
/// scaled up for small bitmaps, capped at 2.5x to avoid mush); pinch /
/// double-click zooms to 2×, and dragging pans while zoomed. Sizing is
/// relative to the lightbox container, never the screen — the earlier
/// screen-based fit let the image flood a small window.
struct ImageLightboxView: View {
    let image: NSImage
    let close: () -> Void

    @State private var copied = false
    @State private var zoom: CGFloat = 1
    @State private var zoomBase: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var panBase: CGSize = .zero
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let imageSize = image.size.width > 1 && image.size.height > 1
                ? image.size : NSSize(width: 800, height: 600)
            let scale = min(
                proxy.size.width * 0.86 / imageSize.width,
                proxy.size.height * 0.86 / imageSize.height,
                2.5,
            )
            ZStack(alignment: .topTrailing) {
                // Click outside the image and controls to dismiss the preview.
                Color.black.opacity(0.72)
                    .contentShape(Rectangle())
                    .onTapGesture { close() }

                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: imageSize.width * scale, height: imageSize.height * scale)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSm))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.radiusSm)
                            .strokeBorder(Theme.borderSubtle),
                    )
                    .scaleEffect(zoom)
                    .offset(pan)
                    .shadow(color: .black.opacity(0.5), radius: 24)
                    .contentShape(Rectangle())
                    .gesture(
                        MagnifyGesture()
                            .onChanged { value in
                                zoom = min(max(zoomBase * value.magnification, 0.5), 4)
                            }
                            .onEnded { _ in
                                if zoom <= 1 {
                                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                                        zoom = 1
                                        zoomBase = 1
                                        pan = .zero
                                        panBase = .zero
                                    }
                                } else {
                                    zoomBase = zoom
                                }
                            },
                    )
                    .simultaneousGesture(
                        DragGesture()
                            .onChanged { value in
                                guard zoom > 1 else { return }
                                pan = CGSize(
                                    width: panBase.width + value.translation.width,
                                    height: panBase.height + value.translation.height,
                                )
                            }
                            .onEnded { _ in
                                guard zoom > 1 else { return }
                                panBase = pan
                            },
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                            if zoom > 1 {
                                zoom = 1
                                zoomBase = 1
                                pan = .zero
                                panBase = .zero
                            } else {
                                zoom = 2
                                zoomBase = 2
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                HStack(spacing: 8) {
                    Button(action: copy) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .foregroundStyle(copied ? Theme.successText : Theme.muted)
                            .padding(8)
                            .contentShape(Rectangle())
                    }
                    .keyboardShortcut(ConfirmCenter.shared.current == nil ? KeyboardShortcut("c", modifiers: .command) : nil)
                    .help("复制图片（⌘C）")
                    .accessibilityLabel(copied ? LoomCopy.copied : "复制图片")

                    Button(action: close) {
                        Image(systemName: "xmark")
                            .foregroundStyle(Theme.muted)
                            .padding(8)
                            .contentShape(Rectangle())
                    }
                    .keyboardShortcut(ConfirmCenter.shared.current == nil ? KeyboardShortcut(.escape, modifiers: []) : nil)
                    .help("关闭图片预览（Esc）")
                    .accessibilityLabel("关闭图片预览")
                }
                .font(.system(size: Theme.textMd))
                .buttonStyle(.plain)
                .background(Theme.bg1, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.borderSubtle))
                .padding(20)
            }
        }
        .transition(.opacity)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

// MARK: - Inline images

struct InlineImageView: View {
    let mediaType: String
    let data: String
    var maxDim: CGFloat = 320

    var body: some View {
        // InlineImageCache: the transcript re-evaluates on every
        // streaming frame; decoding base64 + creating the bitmap here
        // each time was one of the hot paths.
        if let image = InlineImageCache.image(base64: data) {
            // Zoomable like the WebUI's InlineImage (zoomableProps).
            Button {
                NotificationCenter.default.post(name: .loomZoomImage, object: image)
            } label: {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: maxDim, maxHeight: maxDim)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radiusMd))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.radiusMd)
                            .strokeBorder(Theme.borderSubtle),
                    )
            }
            .buttonStyle(.plain)
            .help("点击放大图片")
            .accessibilityLabel("放大图片")
        } else {
            Label("图片附件", systemImage: "photo")
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
        }
    }
}

// MARK: - Diff previews

/// Tools show a compact file summary first. Opening it shows short diffs
/// inline and keeps large diffs in a bounded, scrollable viewport.
struct DiffView: View {
    let diff: String
    var target: String?
    var revealRequest: ToolRevealRequest?

    private static let inlineLineLimit = 16
    @State private var expanded = false
    @State private var hovered = false
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let parsed = DiffParseCache.parse(diff)
        VStack(alignment: .leading, spacing: 0) {
            diffHeader(parsed)
            if expanded, !parsed.lines.isEmpty {
                Hairline(axis: .horizontal)
                bodyLines(parsed.lines)
            }
        }
        .background(Theme.codeSurface, in: .rect(cornerRadius: Theme.radiusMd))
        .clipShape(.rect(cornerRadius: Theme.radiusMd))
        .controlOutline(in: .rect(cornerRadius: Theme.radiusMd), focused: focused, border: Theme.borderSubtle)
        .onChange(of: revealRequest, initial: true) { _, request in
            if request != nil {
                expanded = true
            }
        }
    }

    private func diffHeader(_ parsed: ParsedDiff) -> some View {
        let path = parsed.file.isEmpty || parsed.file == "/dev/null" ? (target ?? "") : parsed.file
        let filename = path.isEmpty ? "文件差异" : path
        return Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { expanded.toggle() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "doc.text")
                    .foregroundStyle(Theme.muted)
                    .accessibilityHidden(true)
                Text(filename)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                DiffChangeCounts(added: parsed.adds, removed: parsed.dels)
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.muted)
                    .accessibilityHidden(true)
            }
            .font(Theme.monoXs)
            .foregroundStyle(Theme.fg)
            .padding(.horizontal, 10)
            .frame(minHeight: 30)
            .background(hovered || focused ? Theme.bg2 : Theme.bg1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { hovered = $0 }
        .disabled(parsed.lines.isEmpty)
        .help(filename)
        .accessibilityValue(expanded ? LoomCopy.expanded : LoomCopy.collapsed)
    }

    private func bodyLines(_ lines: [ParsedDiff.Line]) -> some View {
        let scrollsVertically = lines.count > Self.inlineLineLimit
        return DiffLines(lines: lines[...], scrollsVertically: scrollsVertically)
            .frame(height: scrollsVertically ? 280 : nil)
    }
}

/// Inline previews only scroll horizontally; long diffs reuse the same rows in a lazy viewport.
struct DiffLines: View {
    let lines: ArraySlice<ParsedDiff.Line>
    var scrollsVertically = false
    @State private var viewportWidth: CGFloat = 0

    var body: some View {
        Group {
            if scrollsVertically {
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0) { rows }
                        .frame(minWidth: viewportWidth, alignment: .leading)
                        .padding(.vertical, 4)
                }
            } else {
                HScrollFade(color: Theme.codeWellSurface) {
                    VStack(alignment: .leading, spacing: 0) { rows }
                        .frame(minWidth: viewportWidth, alignment: .leading)
                        .padding(.vertical, 4)
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
        .background(Theme.codeWellSurface)
        .textSelection(.enabled)
    }

    private var rows: some View {
        ForEach(lines.indices, id: \.self) { index in
            DiffLineView(line: lines[index])
        }
    }
}

struct DiffChangeCounts: View {
    let added: Int
    let removed: Int
    var showsZero = false

    var body: some View {
        if showsZero || added > 0 || removed > 0 {
            HStack(spacing: 6) {
                if showsZero || added > 0 {
                    Text("+\(added)")
                        .foregroundStyle(Theme.successText)
                        .accessibilityLabel("新增 \(added) 行")
                }
                if showsZero || removed > 0 {
                    Text("−\(removed)")
                        .foregroundStyle(Theme.errorText)
                        .accessibilityLabel("删除 \(removed) 行")
                }
            }
            .font(Theme.monoXs)
            .fixedSize()
            .accessibilityElement(children: .combine)
        }
    }
}

/// Shared by tool output, turn review and the workspace inspector. Color
/// emphasizes the sign and its background; code remains in the reading color.
private struct DiffLineView: View {
    let line: ParsedDiff.Line

    var body: some View {
        Group {
            switch line.kind {
            case .hunk:
                Text(line.text)
                    .foregroundStyle(Theme.purpleText)
                    .padding(.horizontal, 10)
            case .omitted:
                Text("⋯")
                    .foregroundStyle(Theme.muted)
                    .accessibilityLabel("省略的上下文")
            default:
                HStack(spacing: 0) {
                    Text(line.sign)
                        .frame(width: 24)
                        .foregroundStyle(signColor)
                    Text(line.text.isEmpty ? " " : line.text)
                        .foregroundStyle(Theme.fg)
                }
                .padding(.trailing, 12)
            }
        }
        .font(Theme.monoSm)
        .lineLimit(1)
        .fixedSize()
        .padding(.vertical, line.kind == .hunk ? 3 : 2)
        .frame(maxWidth: .infinity, alignment: line.kind == .omitted ? .center : .leading)
        .background(background)
    }

    private var signColor: Color {
        switch line.kind {
        case .add: Theme.successText
        case .del: Theme.errorText
        default: Theme.muted
        }
    }

    private var background: Color {
        switch line.kind {
        case .add: Theme.diffAdded
        case .del: Theme.diffRemoved
        case .hunk: Theme.bg1
        default: .clear
        }
    }
}

// MARK: - Live draft (streaming turn)

struct DraftView: View {
    let draft: DraftTurn
    let showsProcess: Bool
    var artifactLoader: ((ContentPart.Artifact) async -> (data: Data, mediaType: String?)?)?
    var approvalActions: ToolApprovalActions?
    var toolRevealRequest: ToolRevealRequest?
    var onOpenFileDiff: ((String) -> Void)?
    var onOpenWorkspaceFile: ((String) -> Void)?

    var body: some View {
        let segments = draft.visibleSegments(showingProcess: showsProcess)
        if !segments.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(segments) { segment in
                    switch segment {
                    case let .reasoning(reasoning):
                        let isLiveThinking = reasoning.live && reasoning.durationMs == nil
                        ProcessTimelineItem(
                            nodeColor: isLiveThinking ? Theme.primary : Theme.muted.opacity(0.6),
                            pulsing: isLiveThinking,
                            dotTopOffset: 9,
                        ) {
                            ReasoningBlock(
                                text: reasoning.text, durationMs: reasoning.durationMs, live: reasoning.live,
                            )
                        }
                    case let .text(text):
                        // Live markdown defers code highlighting until the segment seals.
                        MarkdownText(source: text.text, live: text.live, streamCursor: text.live)
                    case let .tool(tool):
                        if let model = draft.toolModels[tool.id] {
                            if showsProcess || model.requiresFullToolBlock {
                                let block = ToolBlock(
                                    model: model, artifactLoader: artifactLoader, approvalActions: approvalActions,
                                    toolRevealRequest: toolRevealRequest?.callId == tool.id ? toolRevealRequest : nil,
                                    onOpenFileDiff: onOpenFileDiff,
                                    onOpenWorkspaceFile: onOpenWorkspaceFile,
                                )
                                Group {
                                    if showsProcess {
                                        ProcessTimelineItem(
                                            nodeColor: toolTimelineNodeColor(model),
                                            pulsing: model.displayStatus == .running,
                                            dotTopOffset: model.isCompactReadOnly ? 9 : 13,
                                        ) {
                                            block
                                        }
                                    } else {
                                        block
                                    }
                                }
                                .id(ToolRevealRequest.scrollId(callId: tool.id))
                            } else {
                                ToolDeliveryMedia(tool: model, artifactLoader: artifactLoader)
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Turn summary (.block-turn-summary)

/// The closing review card of a finished turn (blocks.tsx
/// TurnSummaryBlock): which files the turn's write tools touched,
/// with per-file +/− stats and inline workspace diffs fetched from
/// the run-changes endpoint, loaded when the user opens the file list.
/// Per-file diffs start collapsed and reset when the card collapses.
/// Diffs are ledger-before vs CURRENT workspace content — after a
/// revert the numbers drop to 0 ("unchanged").
struct TurnSummaryView: View {
    let summary: TurnSummary
    /// Per-run review stats loader (SessionStore.runStats); nil →
    /// static rows, no chevron (share-view parity).
    var statsLoader: ((_ runId: String, _ forceRefresh: Bool) async -> [RunFileStat]?)?
    /// Revert action (SessionStore.revertRun).
    var reverter: ((_ runId: String) async throws -> RevertOutcome)?
    /// Opens the given workspace-relative path directly in the right Workspace Explorer diff view.
    var onOpenFileDiff: ((String) -> Void)?

    @State private var open = false
    @State private var stats: [RunFileStat]?
    @State private var statsReady = false
    @State private var reverting = false
    @State private var revertFeedback: RevertFeedback?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var changes: [TurnFileChange] {
        summary.changes ?? []
    }

    private var runId: String? {
        summary.runId.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The user can open a row while the ledger is loading and see its status.
    private var expandable: Bool {
        runId != nil && statsLoader != nil
    }

    private var canRevert: Bool {
        runId != nil && reverter != nil
    }

    private enum RevertFeedback {
        case completed(RevertOutcome)
        case failed(String)

        var isFailure: Bool {
            if case .failed = self {
                return true
            }
            return false
        }

        var warning: Bool {
            switch self {
            case let .completed(outcome):
                (outcome.conflicts?.isEmpty == false) || (outcome.skipped?.isEmpty == false)
            case .failed:
                true
            }
        }

        var text: String {
            switch self {
            case let .failed(details):
                return "无法撤销本轮改动：\(details)"
            case let .completed(outcome):
                let restored = (outcome.restored ?? []).count + (outcome.deleted ?? []).count
                var parts = ["已撤销 \(restored) 个文件的改动"]
                if let conflicts = outcome.conflicts, !conflicts.isEmpty {
                    parts.append("覆盖了 \(conflicts.count) 个文件在本轮之后的修改")
                }
                if let skipped = outcome.skipped, !skipped.isEmpty {
                    parts.append("\(skipped.count) 个文件没有改动前的记录，已保留原样")
                }
                return parts.joined(separator: "；")
            }
        }
    }

    private var statByPath: [String: RunFileStat] {
        Dictionary((stats ?? []).map { ($0.path, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    /// Aggregate only comparable entries; when none can be compared,
    /// there is no trustworthy total to display.
    private var totals: (added: Int, removed: Int)? {
        guard let stats else { return nil }
        let comparable = stats.filter { ($0.notComparable ?? "").isEmpty }
        guard !comparable.isEmpty else { return nil }
        return (
            comparable.reduce(0) { $0 + $1.added },
            comparable.reduce(0) { $0 + $1.removed },
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            head
            if open {
                fileList
                foot
            }
        }
        .font(.system(size: Theme.textMd))
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .outlinedSurface(radius: Theme.radiusLg)
        .task(id: open) {
            if open, !statsReady {
                await loadStats()
            }
        }
    }

    // MARK: Head (.tsm-head)

    private var head: some View {
        Button {
            open.toggle()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: Theme.textSm, weight: .medium))
                    .foregroundStyle(Theme.muted)
                    .accessibilityHidden(true)
                Text("本轮改动 \(changes.count) 个文件")
                    .font(.system(size: Theme.textMd, weight: .semibold))
                    .foregroundStyle(Theme.fg)
                if let totals {
                    DiffChangeCounts(added: totals.added, removed: totals.removed)
                }
                if summary.cancelled == true {
                    tag("已取消", icon: "nosign", tint: Theme.muted, border: Theme.fg.opacity(0.18))
                }
                if summary.failed == true {
                    tag("失败", icon: "exclamationmark.triangle",
                        tint: Theme.warningText, border: Theme.warning.opacity(0.40))
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.muted)
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .animation(reduceMotion ? nil : Theme.springSnappy, value: open)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(open ? LoomCopy.expanded : LoomCopy.collapsed)
        .modifier(ObserveTurnChangeLayout(region: .summary(runId)))
        .help("查看本轮写入工具改动的文件")
    }

    /// .tsm-tag: 11px chip, radius 10px, padding 0/8, hairline border.
    private func tag(_ text: String, icon: String, tint: Color, border: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.system(size: Theme.textXs))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 1)
            .overlay(Capsule().strokeBorder(border, lineWidth: 1))
    }

    // MARK: File list (.tsm-list)

    private var fileList: some View {
        // Built once per evaluation, not once per row.
        let stats = statByPath
        return VStack(alignment: .leading, spacing: 3) {
            ForEach(changes, id: \.path) { change in
                TurnSummaryFileRow(
                    change: change,
                    stat: stats[change.path],
                    expandable: expandable,
                    statsReady: statsReady,
                    onOpenFileDiff: onOpenFileDiff,
                )
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 2)
        .overlay(alignment: .top) {
            // Hairline divider between head and list (.tsm-list).
            Rectangle().fill(Theme.fg.opacity(0.09)).frame(height: 1)
                .allowsHitTesting(false)
        }
    }

    // MARK: Foot (.tsm-foot / .tsm-note)

    @ViewBuilder
    private var foot: some View {
        if let revertFeedback {
            Label(revertFeedback.text, systemImage: revertFeedback.warning ? "exclamationmark.triangle" : "checkmark")
                .font(.system(size: Theme.textSm))
                .foregroundStyle(revertFeedback.warning ? Theme.warningText : Theme.successText)
        }
        // A failed request retains the action so the user can retry.
        if revertFeedback == nil || revertFeedback?.isFailure == true {
            HStack(alignment: .top, spacing: 12) {
                if canRevert {
                    revertButton
                }
                if revertFeedback == nil {
                    // .tsm-footnote — one notch brighter than muted: this
                    // note carries a real limitation (run_cmd edits aren't
                    // revertable), it must stay readable at 11px.
                    Text(footnote)
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.hint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.top, 7)
            .overlay(alignment: .top) {
                Rectangle().fill(Theme.fg.opacity(0.09)).frame(height: 1)
            }
        }
    }

    private var footnote: String {
        var text = "仅统计 Loom 写入工具的改动；通过 run_cmd 执行 sed 等命令写入的文件不计入。"
        text += expandable ? "点击文件可展开差异。" : "本轮改动无法展开查看差异。"
        return text
    }

    /// .tsm-btn.danger: bg2 chip with hover feedback owned by a dedicated View.
    private var revertButton: some View {
        TurnSummaryRevertButton(reverting: reverting, action: confirmRevert)
            .help("将本轮写入的文件恢复到改动前的状态")
    }

    /// The WebUI confirms each externally-modified file one by one;
    /// the native app collapses that into a single confirmation naming the
    /// overwrite semantics before the server does the same checks.
    private func confirmRevert() {
        guard !reverting, let runId, let reverter else { return }
        ConfirmCenter.shared.ask(ConfirmRequest(
            title: "撤销本轮改动",
            message: "将本轮写入的文件恢复到改动前的内容。本轮之后的外部修改会被覆盖，并在结果中提示。",
            confirmTitle: "撤销",
            cancelTitle: "取消",
            action: {
                reverting = true
                Task {
                    defer { reverting = false }
                    do {
                        revertFeedback = try await .completed(reverter(runId))
                        await loadStats(forceRefresh: true)
                    } catch {
                        revertFeedback = .failed(error.localizedDescription)
                    }
                }
            },
        ))
    }

    private func loadStats(forceRefresh: Bool = false) async {
        guard let runId, let statsLoader else {
            statsReady = true
            return
        }
        let loadedStats = await statsLoader(runId, forceRefresh)
        guard !Task.isCancelled else { return }
        stats = loadedStats
        statsReady = true
    }
}

/// Opt-in geometry for hosts that need to locate the real review controls.
enum TurnChangeRegion: Hashable {
    case summary(String?)
    case file(String)
    case preview(String)
}

final class TurnChangeLayoutObserver: Equatable {
    let report: (TurnChangeRegion, CGRect) -> Void

    init(_ report: @escaping (TurnChangeRegion, CGRect) -> Void) {
        self.report = report
    }

    static func == (lhs: TurnChangeLayoutObserver, rhs: TurnChangeLayoutObserver) -> Bool {
        lhs === rhs
    }
}

extension EnvironmentValues {
    @Entry var turnChangeLayoutObserver: TurnChangeLayoutObserver? = nil
}

private struct ObserveTurnChangeLayout: ViewModifier {
    let region: TurnChangeRegion
    @Environment(\.turnChangeLayoutObserver) private var observer

    func body(content: Content) -> some View {
        if let observer {
            content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { observer.report(region, $0) }
        } else {
            content
        }
    }
}

extension TurnSummaryView: Equatable {
    static func == (lhs: TurnSummaryView, rhs: TurnSummaryView) -> Bool {
        lhs.summary == rhs.summary
            && (lhs.statsLoader != nil) == (rhs.statsLoader != nil)
            && (lhs.reverter != nil) == (rhs.reverter != nil)
            && (lhs.onOpenFileDiff != nil) == (rhs.onOpenFileDiff != nil)
    }
}

/// .tsm-btn.danger as a dedicated View (SwiftUI does not guarantee stable
/// @State storage inside ButtonStyle): border/glyph tint toward error on hover.
private struct TurnSummaryRevertButton: View {
    let reverting: Bool
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Label(reverting ? "撤销中…" : "撤销本轮改动", systemImage: "arrow.counterclockwise")
                .font(.system(size: Theme.textSm))
                .foregroundStyle(hovering ? Theme.errorText : Theme.fg)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(Theme.bg2, in: RoundedRectangle(cornerRadius: Theme.radiusMd))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.radiusMd)
                        .strokeBorder(hovering ? Theme.error : Theme.fg.opacity(0.16), lineWidth: 1),
                )
        }
        .buttonStyle(.plain)
        .disabled(reverting)
        .opacity(reverting ? 0.55 : 1)
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: hovering)
    }
}

// MARK: - Turn summary file row (.tsm-file / .tsm-row)

/// One file row plus its expandable inline-diff region. The row is a
/// whole-row click target when the card can request diffs.
private struct TurnSummaryFileRow: View {
    let change: TurnFileChange
    let stat: RunFileStat?
    let expandable: Bool
    let statsReady: Bool
    var onOpenFileDiff: ((String) -> Void)?

    @State private var isOpen = false
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var deleted: Bool {
        stat.map { $0.afterSize == -1 && ($0.notComparable ?? "").isEmpty } ?? false
    }

    private var edits: Int {
        stat?.edits ?? change.edits
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Button {
                    isOpen.toggle()
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        badge
                        names
                        Spacer(minLength: 8)
                        right
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.radiusSm)
                            .fill(hovering && expandable ? Theme.fg.opacity(0.06) : .clear),
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!expandable)
                .accessibilityValue(expandable ? (isOpen ? LoomCopy.expanded : LoomCopy.collapsed) : "")
                .modifier(ObserveTurnChangeLayout(region: .file(change.path)))

                if let onOpenFileDiff {
                    GhostButton(.compact) {
                        onOpenFileDiff(change.path)
                    } label: {
                        Image(systemName: "sidebar.right")
                    }
                    .help("在右侧工作区面板中查看差异")
                    .accessibilityLabel("在工作区面板中查看 \(change.path) 的差异")
                }
            }
            .onHover { hovering = $0 }
            if isOpen {
                diffRegion
                    // .tsm-file-diff: aligns the box with the filename
                    // column (row padding 4 + badge 20 + names gap 8).
                    .padding(.leading, 32)
                    .padding(.top, 3)
                    .padding(.bottom, 5)
            }
        }
        .revealExpandedTurnDiff(isOpen, statsReady: statsReady)
    }

    /// .tsm-badge: 20×20 radius 5, bold 11 — A: success on success 18%;
    /// M: warning on warning 20%.
    private var badge: some View {
        Text(change.created == true ? "A" : "M")
            .font(.system(size: Theme.textXs, weight: .bold))
            .foregroundStyle(change.created == true ? Theme.successText : Theme.warningText)
            .frame(width: 20, height: 20)
            .background(
                change.created == true ? Theme.success.opacity(0.18) : Theme.warning.opacity(0.20),
                in: RoundedRectangle(cornerRadius: Theme.radiusSm),
            )
    }

    /// Prioritize the base name over the directory, but keep long names within the row.
    private var names: some View {
        let (base, dir) = Self.splitPath(change.path)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(base)
                .font(Theme.monoSm)
                .foregroundStyle(Theme.fg)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            if !dir.isEmpty {
                Text(dir)
                    .font(Theme.monoSm)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    /// .tsm-right: mono 11 muted — Deleted (error) / "N edits" /
    /// +/− stats / the per-file chevron.
    private var right: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if deleted {
                Text("已删除")
                    .foregroundStyle(Theme.errorText)
            }
            if edits > 1 {
                Text("\(edits) 次修改")
            }
            if let stat, (stat.notComparable ?? "").isEmpty {
                DiffChangeCounts(added: stat.added, removed: stat.removed)
            }
            if expandable {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .animation(reduceMotion ? nil : Theme.springSnappy, value: isOpen)
            }
        }
        .font(Theme.monoXs)
        .foregroundStyle(Theme.muted)
    }

    /// The inline diff region under the row (.tsm-file-diff content):
    /// loading / not-comparable / truncated + diff / no-op / no-ledger
    /// states, in blocks.tsx order.
    @ViewBuilder
    private var diffRegion: some View {
        if !statsReady {
            note("加载中…")
        } else if let notComparable = stat?.notComparable, !notComparable.isEmpty {
            note(notComparable)
        } else if let diff = stat?.diff, !diff.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if stat?.diffTruncated == true {
                    note("差异已截断，统计仅覆盖文件开头部分")
                }
                TurnSummaryInlineDiff(diffText: diff)
                    .modifier(ObserveTurnChangeLayout(region: .preview(change.path)))
            }
        } else if stat != nil {
            note("当前内容与改动前一致（改动可能已被后续操作还原）")
        } else {
            note("没有可用的本轮文件差异记录")
        }
    }

    /// .tsm-diff-note: 11px muted on a bg0 rounded box.
    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: Theme.textXs))
            .foregroundStyle(Theme.muted)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.bg0, in: RoundedRectangle(cornerRadius: Theme.radiusMd))
    }

    /// TurnSummaryBlock splitPath: the final component renders bold-fg,
    /// the directory tail trails it in muted.
    static func splitPath(_ path: String) -> (base: String, dir: String) {
        let i = path.lastIndex(of: "/")
        guard let i else { return (path, "") }
        return (String(path[path.index(after: i)...]), String(path[..<i]))
    }
}

// MARK: - Turn summary inline diff (.tsm-diff)

/// Review previews stay in the conversation's scroll flow. Cap the number of
/// rendered lines so one large file does not dominate the expanded review.
private struct TurnSummaryInlineDiff: View {
    let diffText: String
    private static let maxLines = 80

    var body: some View {
        let lines = DiffParseCache.parse(diffText).lines
        let shown = lines.prefix(Self.maxLines)
        VStack(alignment: .leading, spacing: 0) {
            DiffLines(lines: shown)
            if lines.count > shown.count {
                Hairline(axis: .horizontal)
                Text("另有 \(lines.count - shown.count) 行未显示")
                    .foregroundStyle(Theme.muted)
                    .font(.system(size: Theme.textXs))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
            }
        }
        .outlinedSurface(Theme.codeSurface, radius: Theme.radiusMd, clipped: true)
    }
}
