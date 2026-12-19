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

// MARK: - Message row (WebUI blocks.css)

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
    var toolRevealRequest: ToolRevealRequest?
    var approvalActions: ToolApprovalActions?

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

    // MARK: User (.block-user)

    /// Quiet right-aligned user bubble with uniform corners and actions below.
    private var userRow: some View {
        VStack(alignment: .trailing, spacing: 4) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(message.parts.enumerated()), id: \.offset) { _, part in
                    switch part {
                    case let .text(text):
                        Text(text)
                            .font(.system(size: Theme.textMd))
                            .lineSpacing(6)
                            .foregroundStyle(Theme.fg)
                            .textSelection(.enabled)
                    case let .image(image):
                        InlineImageView(mediaType: image.mediaType, data: image.data, maxDim: 320)
                    default:
                        EmptyView()
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(
                Theme.bubbleUser,
                in: RoundedRectangle(cornerRadius: Theme.radiusMd),
            )

            // .block-user .msg-actions: right-aligned, time left of copy.
            MessageActionsView(
                text: message.copyText,
                createdAt: message.createdAt,
                timeOnLeft: true,
            )
        }
        .frame(maxWidth: 660, alignment: .trailing)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    // MARK: Assistant (.block-assistant + tool/notice blocks)

    private var assistantRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(row.items.enumerated()), id: \.offset) { _, item in
                switch item {
                case let .markdown(text):
                    MarkdownText(source: text)
                case let .reasoning(reasoning):
                    ReasoningBlock(
                        text: reasoning.text ?? "",
                        durationMs: reasoning.durationMs,
                        live: false,
                    )
                case let .tool(model):
                    ToolBlock(model: model, artifactLoader: artifactLoader, approvalActions: approvalActions)
                        .id(ToolRevealRequest.scrollId(callId: model.callId ?? message.id, rowId: message.id))
                case let .toolDelivery(model):
                    ToolDeliveryMedia(tool: model, artifactLoader: artifactLoader)
                case let .toolGroup(group):
                    ToolGroupView(
                        group: group, rowId: message.id, artifactLoader: artifactLoader,
                        toolRevealRequest: toolRevealRequest,
                    )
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

            // .msg-actions: copy + time, the "this message is finished"
            // marker — attached at the turn boundary only (precomputed).
            if row.showActions, !message.copyText.isEmpty {
                MessageActionsView(
                    text: message.copyText,
                    createdAt: message.createdAt,
                    timeOnLeft: false,
                )
            }
        }
    }

    // MARK: System (.notice)

    private var systemRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(message.parts.enumerated()), id: \.offset) { _, part in
                if case let .text(text) = part {
                    Text(text)
                        .font(.system(size: Theme.textMd).italic())
                        .foregroundStyle(Theme.muted)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(.leading, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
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
            Button {
                onShowProcess(tool.callId)
            } label: {
                Label("查看改动\(tool.target.map { " · \($0)" } ?? "")", systemImage: "square.and.pencil")
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.muted)
            }
            .buttonStyle(.plain)
            .help("在执行过程中查看工具调用及其改动")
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

// MARK: - Message actions (.msg-actions)

/// The action row under a finished message: ghost copy button + short
/// time. `timeOnLeft` matches the user bubble's right-aligned variant.
struct MessageActionsView: View {
    let text: String
    let createdAt: Date?
    var timeOnLeft = false

    @State private var copied = false
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 4) {
            if timeOnLeft {
                // .block-user: right-aligned row (the caller trails it),
                // time on the left, copy on the right.
                timeTip
                copyButton
            } else {
                // Assistant (.msg-actions): left-aligned, copy then time.
                copyButton
                timeTip
            }
        }
        .font(.system(size: Theme.textXs))
        .foregroundStyle(Theme.muted)
    }

    private var copyButton: some View {
        Button(action: copy) {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: Theme.textXs))
                // .msg-action:hover: fg glyph on a bg2 wash.
                .foregroundStyle(copied ? Theme.successText : (hovered ? Theme.fg : Theme.muted))
                .frame(width: 26, height: 24)
                .background(
                    hovered ? Theme.bg2 : Color.clear,
                    in: RoundedRectangle(cornerRadius: Theme.radiusSm),
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(copied ? LoomCopy.copied : "复制消息")
        .accessibilityLabel(copied ? LoomCopy.copied : "复制消息")
    }

    @ViewBuilder private var timeTip: some View {
        if let createdAt {
            Text(formatMessageTime(createdAt))
                .opacity(0.85)
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

// MARK: - Reasoning (.block-reasoning — deliberately de-carded)

/// The reasoning header's bulb: solid + breathing while the block is
/// live, outline + muted once finalized (WebUI .block-reasoning.is-live).
private struct LightbulbIcon: View {
    let active: Bool
    @State private var dim = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: active ? "lightbulb.fill" : "lightbulb")
            .font(.system(size: Theme.textSm))
            .foregroundStyle(active ? Theme.primary : Theme.muted)
            .opacity(active && dim && !reduceMotion ? 0.4 : 1)
            .onChange(of: active, initial: true) { _, isActive in
                if isActive, !reduceMotion {
                    withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) {
                        dim = true
                    }
                } else {
                    withAnimation(nil) {
                        dim = false
                    }
                }
            }
    }
}

struct ReasoningBlock: View {
    let text: String
    var durationMs: Int64?
    var live: Bool
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// active = live and no finalized duration (WebUI's is-live gate).
    private var active: Bool {
        live && durationMs == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10))
                    LightbulbIcon(active: active)
                    Text(head)
                        .font(.system(size: Theme.textSm, weight: .medium))
                        .foregroundStyle(active ? Theme.primary : Theme.muted)
                }
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? LoomCopy.expanded : LoomCopy.collapsed)

            if expanded {
                let reasoningText = Text(text)
                    .font(.system(size: Theme.textSm))
                    .lineSpacing(5) // ≈ the WebUI's 1.6 line-height (.block-reasoning .body)
                    .foregroundStyle(Theme.muted)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ViewThatFits(in: .vertical) {
                    reasoningText
                    ScrollView {
                        reasoningText
                    }
                    .defaultScrollAnchor(.bottom)
                }
                .frame(maxHeight: 320)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Theme.bg2).frame(width: 1)
                }
                .padding(.leading, 5)
            }
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 2)
    }

    private var head: String {
        if active {
            return LoomCopy.reasoningInProgress
        }
        if let durationMs {
            return "\(LoomCopy.reasoning) · \(formatDuration(durationMs))"
        }
        return LoomCopy.reasoning
    }
}

/// Completed read-only tools start collapsed; expansion retains the original
/// ToolBlock output disclosures, copy controls and artifact-loader behavior.
struct ToolGroupView: View {
    let group: ToolGroupModel
    let rowId: String
    var artifactLoader: ((ContentPart.Artifact) async -> (data: Data, mediaType: String?)?)?
    var toolRevealRequest: ToolRevealRequest?
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: Theme.textXs))
                    Text("\(LoomCopy.toolCallCount(group.tools.count)) · \(group.verbs.joined(separator: " · "))")
                        .font(.system(size: Theme.textSm))
                        .foregroundStyle(Theme.fg)
                    Spacer(minLength: 4)
                    if let duration = group.combinedDurationMs {
                        Text("累计用时 · \(formatDuration(duration))")
                            .font(.system(size: Theme.textXs))
                    }
                }
                .foregroundStyle(Theme.muted)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("已完成 \(group.tools.count) 次只读工具调用：\(group.verbs.joined(separator: "、"))")
            .accessibilityValue(expanded ? LoomCopy.expanded : LoomCopy.collapsed)
            .accessibilityHint(expanded ? "收起工具详情" : "展开工具详情")
            if expanded {
                ForEach(Array(group.tools.enumerated()), id: \.offset) { index, tool in
                    ToolBlock(model: tool, artifactLoader: artifactLoader)
                        .id(ToolRevealRequest.scrollId(callId: tool.callId ?? "\(group.id)-\(index)", rowId: rowId))
                }
            }
        }
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.lineSoft).frame(height: 1)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.lineSoft).frame(height: 1)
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

// MARK: - Tool block (.block-tool)

/// Quiet tool boundary, header row (kind icon · verb ·
/// target · status · duration), error line, collapsible output preview,
/// and an optional diff. Pure layout — the render model arrives fully
/// derived (ToolRenderModel, built by TranscriptModel or the live
/// draft path), so a tool card looks identical during the turn and
/// after it, and body evaluation never recomputes the diff.
struct ToolBlock: View {
    let model: ToolRenderModel
    /// Authenticated loader for result artifacts, including command attachments.
    var artifactLoader: ((ContentPart.Artifact) async -> (data: Data, mediaType: String?)?)?
    var approvalActions: ToolApprovalActions?

    @State private var targetExpanded = false
    @State private var outputExpanded = false
    @State private var reviewExpanded = false
    @State private var copied = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            approvalDetails

            if let error = model.errorMessage, !error.isEmpty {
                Text(error)
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.errorText)
                    .textSelection(.enabled)
                    .padding(.top, 8)
            }

            if let output = model.output, !output.isEmpty {
                outputDisclosure(output)
                    .padding(.top, 8)
            }

            // Result media (WebUI ToolBlock): inline base64 images
            // first; the artifact path is used only when there are no
            // inline images. An artifact is not necessarily an image
            // (run_cmd's stdout artifact is text) — the block dispatches
            // by media type.
            ForEach(model.images.indices, id: \.self) { index in
                InlineImageView(
                    mediaType: model.images[index].mediaType,
                    data: model.images[index].data,
                    maxDim: 360,
                )
                .padding(.top, 8)
            }
            if let artifactLoader {
                ForEach(model.artifacts, id: \.id) { artifact in
                    ArtifactBlockView(artifact: artifact, loader: artifactLoader)
                        .padding(.top, 8)
                }
            }

            if let diff = model.diff, !diff.isEmpty {
                DiffView(diff: diff)
                    .padding(.top, 8)
            }
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 10)
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.lineSoft).frame(height: 1)
        }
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
                .padding(.top, 8)
                .modifier(TranscriptScrollTarget(target: .approval(request.scrollId)))
            }
            .onAppear { reviewExpanded = true }
        }
        if let first = model.approvals.results.first {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { reviewExpanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: reviewExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .medium))
                        Text(model.approvals.results.count > 1 ? "审批结果" :
                            (first.decision == "allow" ? LoomCopy.approvalAllowed : LoomCopy.approvalDenied))
                    }
                    .foregroundStyle(first.decision == "deny" ? Theme.warningText : Theme.muted)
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
            .padding(.top, 8)
        }
    }

    // MARK: Header (.tool-head)

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: ToolMeta.icon(for: model.name))
                .font(.system(size: Theme.textSm))
                .foregroundStyle(Theme.muted)
                .help(model.name)

            Text(ToolMeta.verb(for: model.name))
                .font(.system(size: Theme.textSm, weight: .medium))
                .foregroundStyle(Theme.fg)
                .fixedSize()
                .help(model.name)

            if let target = model.target, !target.isEmpty {
                Text(target)
                    .font(Theme.monoSm)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(targetExpanded ? nil : 1)
                    .truncationMode(.tail)
                    .onTapGesture { targetExpanded.toggle() }
                    .help(target)
            }

            if model.approvals.pending.isEmpty || approvalActions == nil {
                statusView.fixedSize()
            } else {
                Text(LoomCopy.awaitingApproval)
                    .foregroundStyle(Theme.warningText)
                    .fixedSize()
            }

            Spacer(minLength: 4)

            if let durationMs = model.durationMs {
                Text(formatDuration(durationMs))
                    .font(Theme.monoXs)
                    .foregroundStyle(Theme.muted)
                    .fixedSize()
            }
        }
        .font(.system(size: Theme.textSm))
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
            HStack(spacing: 4) {
                Image(systemName: "xmark")
                Text("失败")
            }
            .font(.system(size: Theme.textSm, weight: .semibold))
            .foregroundStyle(Theme.errorText)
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

                Button(action: copyOutput) {
                    Text(copied ? LoomCopy.copied : (model.commandOutputFormatted ? "复制预览" : LoomCopy.copy))
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(copied ? Theme.successText : Theme.muted)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 1)
                        .contentShape(Rectangle())
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.radiusSm)
                                .strokeBorder(copied ? Theme.successText : Theme.bg2, lineWidth: 1),
                        )
                }
                .buttonStyle(.plain)
                .help(model.commandOutputFormatted ? "复制命令输出预览；完整输出可在附件中复制" : "复制完整输出")
            }

            if outputExpanded {
                let outputText = Text(output)
                    .font(Theme.monoSm)
                    .lineSpacing(4.5) // ≈ the WebUI's 1.55 line-height (.tool-preview)
                    .foregroundStyle(Theme.fg)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                ViewThatFits(in: .vertical) {
                    outputText
                    ScrollView {
                        outputText
                    }
                }
                .frame(maxHeight: 200)
                .background(Theme.bg1, in: RoundedRectangle(cornerRadius: Theme.radiusSm))
                if let artifactLoader {
                    ForEach(model.outputAttachments, id: \.name) { entry in
                        RunCmdAttachmentView(name: entry.name, artifact: entry.artifact, loader: artifactLoader)
                    }
                }
            }
        }
    }

    /// Copy always uses the FULL output (WebUI getFullText), not the
    /// bounded display excerpt.
    private func copyOutput() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(model.fullOutput ?? "", forType: .string)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

/// Original command stream controls live inside the single output disclosure.
private struct RunCmdAttachmentView: View {
    let name: String
    let artifact: ContentPart.Artifact
    let loader: (ContentPart.Artifact) async -> (data: Data, mediaType: String?)?

    @State private var data: Data?
    @State private var loading = false
    @State private var expanded = false
    @State private var failed = false
    @State private var copied = false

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
                    load { bytes in
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(String(decoding: bytes, as: UTF8.self), forType: .string)
                        copied = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copied = false
                        }
                    }
                }
                .buttonStyle(.plain)
                Button("下载") {
                    load { bytes in
                        let panel = NSSavePanel()
                        panel.nameFieldStringValue = "\(name).txt"
                        if panel.runModal() == .OK, let url = panel.url {
                            try? bytes.write(to: url)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            .font(.system(size: Theme.textXs))
            .foregroundStyle(Theme.muted)
            if failed {
                Text("无法加载输出附件").foregroundStyle(Theme.warningText)
            }
            if expanded, let data {
                let attachmentText = Text(String(decoding: data, as: UTF8.self).prefix(8000))
                    .font(Theme.monoSm)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ViewThatFits(in: .vertical) {
                    attachmentText
                    ScrollView {
                        attachmentText
                    }
                }
                .frame(maxHeight: 200)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.bg0, in: RoundedRectangle(cornerRadius: Theme.radiusSm))
    }

    private func load(_ onSuccess: ((Data) -> Void)? = nil) {
        if let data {
            onSuccess?(data); return
        }
        guard !loading else { return }
        loading = true
        failed = false
        Task {
            let entry = await loader(artifact)
            loading = false
            if let entry {
                data = entry.data
                onSuccess?(entry.data)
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
                    .frame(maxWidth: 360, maxHeight: 360)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radiusMd))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.radiusMd)
                            .strokeBorder(Theme.bg2, lineWidth: 1),
                    )
            }
            .buttonStyle(.plain)
            .help("点击放大图片")
            .accessibilityLabel("放大图片")
        } else {
            // Loading: an empty block, like the WebUI's placeholder.
            RoundedRectangle(cornerRadius: Theme.radiusMd)
                .fill(Theme.bg1)
                .frame(width: 240, height: 120)
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.radiusMd)
                        .strokeBorder(Theme.bg2, lineWidth: 1),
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
                        .foregroundStyle(Theme.primary)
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
                .strokeBorder(Theme.bg3, lineWidth: 1),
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
/// ctrl-scroll zooms to 4x, and dragging pans while zoomed. Sizing is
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
            let imageSize = image.size.width > 1 ? image.size : NSSize(width: 800, height: 600)
            let scale = min(
                proxy.size.width * 0.86 / imageSize.width,
                proxy.size.height * 0.86 / imageSize.height,
                2.5,
            )
            ZStack(alignment: .topTrailing) {
                // Backdrop: a click anywhere off the chrome closes (the
                // WebUI's overlay.onclick), and it swallows every hit so
                // the transcript below is inert while zoomed. Black at
                // 72%, same as the WebUI's .lightbox.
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
                            .strokeBorder(Theme.bg2, lineWidth: 1),
                    )
                    .scaleEffect(zoom)
                    .offset(pan)
                    .shadow(color: .black.opacity(0.5), radius: 24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                    .onTapGesture(count: 1) {
                        if zoom <= 1 {
                            close()
                        }
                    }

                HStack(spacing: 8) {
                    Button(action: copy) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .foregroundStyle(copied ? Theme.successText : Theme.muted)
                            .padding(8)
                            .contentShape(Rectangle())
                    }
                    .help("复制图片（⌘C）")
                    .accessibilityLabel(copied ? LoomCopy.copied : "复制图片")

                    Button(action: close) {
                        Image(systemName: "xmark")
                            .foregroundStyle(Theme.muted)
                            .padding(8)
                            .contentShape(Rectangle())
                    }
                    .help("关闭图片预览（Esc）")
                    .accessibilityLabel("关闭图片预览")
                }
                .font(.system(size: Theme.textMd))
                .buttonStyle(.plain)
                .background(Theme.bg1, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.bg2, lineWidth: 1))
                .padding(20)
            }
        }
        .transition(.opacity)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.escape) {
            close()
            return .handled
        }
        .onKeyPress(phases: .down) { press in
            guard press.modifiers.contains(.command), press.key == .init("c")
            else { return .ignored }
            copy()
            return .handled
        }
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
                            .strokeBorder(Theme.bg2, lineWidth: 1),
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

// MARK: - Diff (.diff — tinted add/del rows with a sign gutter)

/// Unified diff rendering (WebUI DiffView): diffs longer than
/// DIFF_COLLAPSE_LINES collapse into a disclosure whose head carries
/// the file and the `N lines · +adds −dels` stat; short diffs render
/// flat under the same .d-head strip. The parsed model is memoized by
/// diff text — this view sits inside every tool card and its body is
/// re-evaluated on every transcript frame.
struct DiffView: View {
    let diff: String

    /// WebUI DIFF_COLLAPSE_LINES (diff.ts).
    private static let collapseLines = 30

    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var parsed: ParsedDiff {
        DiffParseCache.parse(diff)
    }

    var body: some View {
        let parsed = parsed
        VStack(alignment: .leading, spacing: 0) {
            if parsed.lines.count > Self.collapseLines {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { expanded.toggle() }
                } label: {
                    head(parsed, collapsible: true)
                }
                .buttonStyle(.plain)
                if expanded {
                    bodyLines(parsed)
                }
            } else {
                head(parsed, collapsible: false)
                bodyLines(parsed)
            }
        }
        .background(Theme.bg1)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSm))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radiusSm)
                .strokeBorder(Theme.bg3, lineWidth: 1),
        )
    }

    /// .d-head: bg2 strip; the collapsible variant adds the disclosure
    /// chevron and the trailing line/+/− stat.
    private func head(_ parsed: ParsedDiff, collapsible: Bool) -> some View {
        HStack(spacing: 8) {
            if collapsible {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9))
            }
            Text(parsed.file.isEmpty ? "文件差异" : parsed.file)
                .lineLimit(1)
                .truncationMode(.middle)
            if collapsible {
                Spacer(minLength: 8)
                Text("\(parsed.lines.count) 行 · +\(parsed.adds) −\(parsed.dels)")
                    .fixedSize()
            }
        }
        .font(Theme.monoSm)
        .foregroundStyle(Theme.muted)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.bg2)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func bodyLines(_ parsed: ParsedDiff) -> some View {
        if parsed.lines.count > Self.collapseLines {
            ScrollView(.vertical) {
                HScrollFade(color: Theme.bg1) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(parsed.lines.indices, id: \.self) { index in
                            DiffLineView(line: parsed.lines[index])
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
            .frame(maxHeight: 400)
            .textSelection(.enabled)
        } else {
            HScrollFade(color: Theme.bg1) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(parsed.lines.indices, id: \.self) { index in
                        DiffLineView(line: parsed.lines[index])
                    }
                }
                .padding(.vertical, 6)
            }
            .textSelection(.enabled)
        }
    }
}

/// One rendered diff line (hunk header, or sign gutter + content).
/// File-scope so the workspace explorer's diff detail renders the same
/// row as the transcript's DiffView without duplicating the styling.
struct DiffLineView: View {
    let line: ParsedDiff.Line

    var body: some View {
        Group {
            if line.kind == .hunk {
                Text(line.text)
                    .foregroundStyle(Theme.purple)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.bg1)
            } else {
                HStack(spacing: 0) {
                    Text(line.sign)
                        .frame(width: 28, alignment: .center)
                        .foregroundStyle(signColor)
                    Text(line.text.isEmpty ? " " : line.text)
                        .foregroundStyle(textColor)
                    Spacer(minLength: 12)
                }
                .background(background)
            }
        }
        .font(Theme.monoSm)
        .lineSpacing(4.5) // ≈ the WebUI's 1.55 line-height (.diff)
    }

    private var signColor: Color {
        switch line.kind {
        case .add: Theme.successText
        case .del: Theme.errorText
        default: Theme.muted
        }
    }

    private var textColor: Color {
        line.kind == .hunk ? Theme.purple : Theme.fg
    }

    private var background: Color {
        switch line.kind {
        case .add: Theme.successText.opacity(0.12)
        case .del: Theme.errorText.opacity(0.12)
        case .hunk: Theme.bg1
        case .ctx: .clear
        }
    }
}

// MARK: - Live draft (streaming turn)

struct DraftView: View {
    let draft: DraftTurn
    let showsProcess: Bool
    var artifactLoader: ((ContentPart.Artifact) async -> (data: Data, mediaType: String?)?)?
    var approvalActions: ToolApprovalActions?

    var body: some View {
        let segments = draft.visibleSegments(showingProcess: showsProcess)
        if !segments.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(segments) { segment in
                    switch segment {
                    case let .reasoning(reasoning):
                        ReasoningBlock(
                            text: reasoning.text, durationMs: reasoning.durationMs, live: reasoning.live,
                        )
                    case let .text(text):
                        // Live markdown defers code highlighting until the segment seals.
                        MarkdownText(source: text.text, live: text.live, streamCursor: text.live)
                    case let .tool(tool):
                        if let model = draft.toolModels[tool.id] {
                            if showsProcess || model.requiresFullToolBlock {
                                ToolBlock(model: model, artifactLoader: artifactLoader, approvalActions: approvalActions)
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
        .background(Theme.bg1, in: RoundedRectangle(cornerRadius: Theme.radiusMd))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radiusMd)
                .strokeBorder(Theme.fg.opacity(0.12), lineWidth: 1)
                .allowsHitTesting(false),
        )
        .task(id: open) {
            if open, !statsReady {
                await loadStats()
            }
        }
    }

    // MARK: Head (.tsm-head)

    private var head: some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                open.toggle()
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Theme.muted)
                Text("本轮改动 \(changes.count) 个文件")
                    .font(.system(size: Theme.textMd, weight: .semibold))
                    .foregroundStyle(Theme.fg)
                if let totals {
                    // A zero count hides: red/green 0 reads as noise,
                    // not as information.
                    HStack(spacing: 6) {
                        if totals.added > 0 {
                            Text("+\(totals.added)").foregroundStyle(Theme.successText)
                        }
                        if totals.removed > 0 {
                            Text("−\(totals.removed)").foregroundStyle(Theme.errorText)
                        }
                    }
                    .font(Theme.monoSm)
                }
                if summary.cancelled == true {
                    tag("已取消", icon: "nosign", tint: Theme.muted, border: Theme.fg.opacity(0.18))
                }
                if summary.failed == true {
                    tag("失败", icon: "exclamationmark.triangle",
                        tint: Theme.warning, border: Theme.warning.opacity(0.40))
                }
                Spacer(minLength: 0)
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

    @State private var isOpen = false
    @State private var hovering = false

    private var deleted: Bool {
        stat.map { $0.afterSize == -1 && ($0.notComparable ?? "").isEmpty } ?? false
    }

    private var edits: Int {
        stat?.edits ?? change.edits
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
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

    /// .tsm-names: base name (fg, never truncates) + directory tail
    /// (muted, ellipsis) sharing one baseline.
    private var names: some View {
        let (base, dir) = Self.splitPath(change.path)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(base)
                .font(Theme.monoSm)
                .foregroundStyle(Theme.fg)
                .fixedSize()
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
            if let stat, (stat.notComparable ?? "").isEmpty, stat.added > 0 || stat.removed > 0 {
                // Zero halves hide (same "no noise" rule as the head).
                if stat.added > 0 {
                    Text("+\(stat.added)")
                        .foregroundStyle(Theme.successText)
                }
                if stat.removed > 0 {
                    Text("−\(stat.removed)")
                        .foregroundStyle(Theme.errorText)
                }
            }
            if expandable {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .bold))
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
                TurnSummaryInlineDiff(path: change.path, diffText: diff)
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

/// blocks.tsx InlineDiff: the review diff rendered WITHOUT DiffView's
/// frame — a shared bg0 box, lines COLORED BY KIND (whole-line
/// red/green, unlike the tool card's tinted-background-only style).
/// Overlong diffs cap at 80 lines with a fold note.
private struct TurnSummaryInlineDiff: View {
    let path: String
    let diffText: String

    /// INLINE_DIFF_MAX_LINES (blocks.tsx).
    private static let maxLines = 80

    /// parseDiff wants the +++ header for the file label; the review
    /// endpoint emits bare hunks, so the caller re-attaches one.
    private var parsed: ParsedDiff {
        DiffParseCache.parse("+++ b/\(path)\n" + diffText)
    }

    var body: some View {
        let lines = parsed.lines
        let shown = lines.count > Self.maxLines ? Array(lines.prefix(Self.maxLines)) : lines
        HScrollFade(color: Theme.bg0) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(shown.enumerated()), id: \.offset) { _, line in
                    row(line)
                }
                if lines.count > shown.count {
                    Text("另有 \(lines.count - shown.count) 行未显示")
                        .foregroundStyle(Theme.muted)
                        .font(.system(size: Theme.textXs))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .font(Theme.monoSm)
        .lineSpacing(4.5) // .tsm-diff line-height 1.55 at 13px
        .textSelection(.enabled)
        .background(Theme.bg0)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusMd))
    }

    @ViewBuilder
    private func row(_ line: ParsedDiff.Line) -> some View {
        // Unified-hunk header: a full-width strip, no sign column.
        if line.kind == .hunk {
            Text(line.text)
                .foregroundStyle(Theme.purple)
                .padding(.horizontal, 12)
                .padding(.vertical, 1)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if line.kind == .ctx, line.text == "..." {
            // Compact-format region separator: a subtle ellipsis row.
            Text("⋯")
                .foregroundStyle(Theme.muted)
                .frame(maxWidth: .infinity)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(line.sign)
                    .frame(width: 28)
                    .foregroundStyle(signColor(for: line.kind))
                Text(line.text)
            }
            .padding(.trailing, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(textColor(for: line.kind))
            .background(backgroundColor(for: line.kind))
        }
    }

    /// Whole-line coloring (.tsm-dline.d-add/.d-del): text AND a 12%
    /// tint; context lines stay fg with a muted sign.
    private func textColor(for kind: ParsedDiff.Kind) -> Color {
        switch kind {
        case .add: Theme.successText
        case .del: Theme.errorText
        default: Theme.fg
        }
    }

    private func signColor(for kind: ParsedDiff.Kind) -> Color {
        switch kind {
        case .add: Theme.successText
        case .del: Theme.errorText
        default: Theme.muted
        }
    }

    private func backgroundColor(for kind: ParsedDiff.Kind) -> Color {
        switch kind {
        case .add: Theme.successText.opacity(0.12)
        case .del: Theme.errorText.opacity(0.12)
        default: .clear
        }
    }
}
