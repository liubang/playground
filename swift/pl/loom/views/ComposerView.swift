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
import UniformTypeIdentifiers

/// The plan sits above the writing surface. Settings are secondary to the editor,
/// with distinct send, queue, and stop actions on the trailing edge.
/// Return sends, ⇧Return inserts a newline (⌘Return also sends). While
/// a turn is busy the prompt is steered into the session queue by the
/// server. Text and images live in SessionStore so an unfinished message
/// survives switching to another session and back
/// (the chat view itself is destroyed on every switch).
struct ComposerView: View {
    @Bindable var store: SessionStore
    /// Model catalog for the picker (from SessionListStore).
    var models: [MetaModels.ModelInfo] = []
    var gutter: CGFloat = Theme.conversationGutter
    var isActive = true
    @Binding var editorFocused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var sendFocused: Bool
    /// Increment to focus the editor (appear, composerFocusRequest) —
    /// see ComposerTextView.focusRequest for why this isn't a FocusState.
    @State private var focusToken = 0
    @ScaledMetric(relativeTo: .body) private var inputFontSize: CGFloat = Theme.textLg
    @State private var steerQueueExpanded = false
    @State private var stopSelection: StopSelection?
    @State private var modelControlsOpen = false
    @State private var approvalControlsOpen = false
    @State private var approvalConfirmationID: UUID?
    @State private var sendHovered = false
    @State private var draggingImages = false
    @State private var choosingImages = false
    // Prompt history recall (↑ / ↓).
    @State private var historyIndex: Int?
    @State private var historyAppliedText: String?
    @State private var stashedDraft = ""
    // `@file` and `/command` completion popover.
    @State private var completionTrigger: ComposerCompletionTrigger?
    @State private var dismissedCompletionRange: NSRange?
    @State private var completionItems: [ComposerCompletionItem] = []
    @State private var completionLoading = false
    @State private var completionHighlightID: String?
    @State private var completionScrollToken = 0
    @State private var completionTask: Task<Void, Never>?
    @State private var cachedSkills: [SkillsOverview.SkillInfo]?
    @State private var selectionRequest: (location: Int, token: Int)?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 8) {
            if let error = store.lastError {
                feedbackCard(message: error)
            }

            if !store.notices.isEmpty {
                notices
            }

            if let plan = store.plan, !plan.items.isEmpty {
                PlanPanel(plan: plan, isActive: editorActive) { command in
                    store.composerDraft = command
                    historyIndex = nil
                    historyAppliedText = nil
                    focusToken += 1
                }
                .id(store.planIdentity)
            }

            if !store.pendingPrompts.isEmpty {
                steerQueue
            }
            if editorActive, let trigger = completionTrigger {
                ComposerCompletionPanel(
                    kind: trigger.kind,
                    items: completionItems,
                    loading: completionLoading,
                    highlightedID: $completionHighlightID,
                    keyboardScrollToken: completionScrollToken,
                    onSelect: applyCompletion,
                    onDismiss: dismissCompletion,
                )
            }
            if editorActive, let status = statusMessage {
                Label(status, systemImage: "info.circle")
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.hint)
                    .padding(.horizontal, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            editorCard
        }
        .conversationColumn(gutter: gutter)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .background(Theme.bg0)
        .fileImporter(isPresented: $choosingImages, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            switch result {
            case let .success(urls): addImages(urls.map(ComposerImageSource.file))
            case let .failure(error): ToastCenter.shared.post("无法打开图片：\(error.localizedDescription)")
            }
        }
        .onAppear {
            if editorActive {
                focusToken += 1
            }
        }
        .onChange(of: editorActive) { _, active in
            if !active {
                editorFocused = false
                draggingImages = false
                stopSelection = nil
                modelControlsOpen = false
                approvalControlsOpen = false
                clearCompletion()
                dismissApprovalConfirmation()
            }
        }
        .onChange(of: store.composerDraft) { _, newValue in
            if historyIndex != nil, newValue != historyAppliedText {
                historyIndex = nil
                historyAppliedText = nil
            }
            if newValue.isEmpty {
                clearCompletion()
                dismissedCompletionRange = nil
            }
        }
        .onChange(of: store.sessionId) { _, _ in
            cachedSkills = nil
            historyIndex = nil
            historyAppliedText = nil
            clearCompletion()
            dismissedCompletionRange = nil
        }
        .onDisappear {
            clearCompletion()
            dismissApprovalConfirmation()
        }
        .onChange(of: store.approvalModeGeneration) { _, _ in dismissApprovalConfirmation() }
        .onChange(of: store.canPickApprovalMode(.fullAccess)) { _, canPick in
            if !canPick {
                dismissApprovalConfirmation()
            }
        }
        .onChange(of: store.turnId) { _, _ in stopSelection = nil }
        .onChange(of: store.composerFocusRequest) { _, _ in
            if editorActive {
                focusToken += 1
            }
        }
        .onChange(of: store.pendingPrompts.isEmpty) { _, empty in
            if empty {
                steerQueueExpanded = false
            }
        }
    }

    // MARK: Writing surface

    private var editorCard: some View {
        VStack(spacing: 0) {
            if !store.composerImages.isEmpty {
                imageStrip
            }
            ComposerTextView(
                text: $store.composerDraft, fontSize: inputFontSize, placeholder: placeholder,
                focusRequest: focusToken, selectionRequest: selectionRequest, isActive: editorActive,
                onFocusChange: { editorFocused = $0 }, onSubmit: send, onStop: stop,
                onSelectionChange: handleSelectionChange, onCompletionKey: handleCompletionKey,
                onHistoryNavigate: navigatePromptHistory, imageImportBlockReason: imageImportBlockReason,
                onImportImages: addImages, onDragHoverChange: { draggingImages = $0 },
            )
            // TextKit clamps its own intrinsic size; this keeps the SwiftUI slot in agreement.
            .frame(minHeight: ComposerScrollView.minHeight, maxHeight: ComposerScrollView.maxHeight)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Theme.chromeInset)
            .padding(.top, store.composerImages.isEmpty ? 8 : 4)
            .padding(.bottom, 5)
            .accessibilityLabel(LoomCopy.messageInput)
            .accessibilityHint(inputHint)

            Hairline(axis: .horizontal)
                .padding(.horizontal, Theme.chromeInset)
            controlBar
        }
        .background(Theme.cardSurface, in: .rect(cornerRadius: Theme.radiusLg))
        .controlOutline(
            in: .rect(cornerRadius: Theme.radiusLg),
            focused: editorFocused || draggingImages,
            border: Theme.borderStrong,
        )
        .shadow(
            color: .black.opacity(colorScheme == .dark ? 0.24 : 0.07),
            radius: editorFocused ? 12 : 8,
            y: 3,
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: editorFocused || draggingImages)
    }

    private var controlBar: some View {
        HStack(spacing: 7) {
            attachImageButton
                .fixedSize()
            modelPicker
            approvalPicker
                .layoutPriority(1)
            Spacer(minLength: 2)
                .layoutPriority(-1)
            HStack(spacing: 6) {
                if store.isBusy || store.requestingStop || store.canStopAndClearQueue {
                    stopButton
                }
                submitButton
            }
            .fixedSize()
        }
        .padding(.horizontal, Theme.chromeInset)
        .padding(.vertical, 8)
    }

    // MARK: Images

    private var imageImportBlockReason: String? {
        if !editorActive || modelControlsOpen || approvalControlsOpen || stopSelection != nil || ConfirmCenter.shared.current != nil {
            return "请先返回输入框。"
        }
        return store.composerImageImportBlockReason
    }

    private var attachImageButton: some View {
        GhostButton(.inline, minHeight: 30) {
            choosingImages = true
        } label: {
            if store.importingComposerImages {
                ProgressView().controlSize(.mini)
                    .frame(width: 13, height: 13)
            } else {
                Image(systemName: "photo")
            }
        }
        .disabled(imageImportBlockReason != nil)
        .help(imageImportBlockReason ?? "添加图片，也可以粘贴或拖入输入框")
        .accessibilityLabel("添加图片")
    }

    private var imageStrip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(store.composerImages) { attachment in
                    Button {
                        if let full = NSImage(data: attachment.image.data) {
                            NotificationCenter.default.post(name: .loomZoomImage, object: full)
                        }
                    } label: {
                        Image(decorative: attachment.thumbnail, scale: 2)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 64, height: 52)
                            .background(Theme.bg2, in: .rect(cornerRadius: Theme.radiusMd))
                            .clipShape(.rect(cornerRadius: Theme.radiusMd))
                            .overlay {
                                RoundedRectangle(cornerRadius: Theme.radiusMd)
                                    .strokeBorder(Theme.borderSubtle)
                                    .allowsHitTesting(false)
                            }
                    }
                    .buttonStyle(.plain)
                    .help("预览图片：\(attachment.name)")
                    .accessibilityLabel("预览图片：\(attachment.name)")
                    .overlay(alignment: .topTrailing) {
                        Button {
                            store.removeComposerImage(attachment.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(Theme.fg)
                                .frame(width: 20, height: 20)
                                .outlinedSurface(Theme.cardSurface, in: Circle(), border: Theme.borderStrong)
                        }
                        .buttonStyle(PressOpacityButtonStyle())
                        .padding(2)
                        .accessibilityLabel("移除图片：\(attachment.name)")
                        .help("移除图片：\(attachment.name)")
                    }
                }
            }
        }
        .scrollIndicators(.hidden)
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }

    private func addImages(_ sources: [ComposerImageSource]) {
        guard editorActive, !sources.isEmpty else { return }
        if let reason = imageImportBlockReason {
            ToastCenter.shared.post(reason, info: true)
        } else if store.importComposerImages(sources) != nil {
            store.focusComposer()
        }
    }

    // MARK: Queued steering

    /// Show pending prompts here until the server takes them. Prompts that
    /// have already reached the model belong to the transcript instead.
    private var steerQueue: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    steerQueueExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Label("待发送", systemImage: "tray.full")
                        .font(.system(size: Theme.textSm, weight: .medium))
                        .foregroundStyle(Theme.fg)
                        .fixedSize()
                    Text(store.pendingPrompts.count, format: .number)
                        .font(.system(size: Theme.textXs, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Theme.primaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Theme.selection, in: Capsule())
                        .fixedSize()
                    if steerQueueExpanded {
                        Spacer(minLength: 0)
                    } else {
                        Text(steerPreview)
                            .font(.system(size: Theme.textSm))
                            .foregroundStyle(Theme.muted)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.muted)
                        .rotationEffect(.degrees(steerQueueExpanded ? 180 : 0))
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(steerQueueExpanded ? "收起待发送消息" : "展开待发送消息")
            .accessibilityLabel("待发送消息 \(store.pendingPrompts.count) 条")
            .accessibilityValue(steerQueueExpanded ? LoomCopy.expanded : "\(LoomCopy.collapsed)。\(steerPreview)")
            .accessibilityHint(steerQueueExpanded ? "收起待发送消息" : "查看或撤回待发送消息")

            if steerQueueExpanded {
                Hairline(axis: .horizontal)
                ViewThatFits(in: .vertical) {
                    queuedPrompts.fixedSize(horizontal: false, vertical: true)
                    ScrollView { queuedPrompts }
                }
                .frame(maxHeight: 144)
            }
        }
        .outlinedSurface(radius: Theme.radiusLg)
    }

    private var queuedPrompts: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(store.pendingPrompts.enumerated()), id: \.element.id) { index, prompt in
                if index != 0 {
                    Hairline(axis: .horizontal)
                }
                queuedPromptRow(prompt, position: index + 1)
            }
        }
        .padding(.horizontal, 12)
    }

    private func queuedPromptRow(_ prompt: QueuedPrompt, position: Int) -> some View {
        let withdrawing = store.withdrawingPrompts.contains(prompt.id)
        return HStack(alignment: .top, spacing: 10) {
            Text("\(position)")
                .font(Theme.monoXs)
                .foregroundStyle(Theme.muted)
                .frame(minWidth: 20, minHeight: 20)
                .background(Theme.bg2, in: .rect(cornerRadius: Theme.radiusSm))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(prompt.text)
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.fg)
                    .textSelection(.enabled)
                Text(prompt.waitsForNextTurn ? "在后续轮次发送" : "在下一次模型调用或后续轮次发送")
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            GhostButton(.inline, hoverColor: Theme.errorText) {
                guard editorActive else { return }
                let text = prompt.text
                Task {
                    let beforeCount = store.pendingPrompts.count
                    await store.withdrawQueuedPrompt(prompt)
                    if store.pendingPrompts.count < beforeCount,
                       store.composerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        store.composerDraft = text
                        focusToken += 1
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Group {
                        if withdrawing {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "xmark")
                        }
                    }
                    .frame(width: 12, height: 12)
                    Text("撤回")
                }
                .padding(.horizontal, 5)
            }
            .disabled(!editorActive || !store.canWithdraw(prompt))
            .help("撤回这条待发送消息")
            .accessibilityLabel(withdrawing ? "正在撤回第 \(position) 条待发送消息" : "撤回第 \(position) 条待发送消息")
        }
        .padding(.vertical, 7)
    }

    private var steerPreview: String {
        store.pendingPrompts.first?.text
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    // MARK: Contextual feedback

    private var notices: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle").accessibilityHidden(true)
            Text(store.notices.joined(separator: " · "))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            GhostButton(.compact, action: store.dismissNotices) {
                Image(systemName: "xmark")
            }
            .help("关闭提示")
            .accessibilityLabel("关闭提示")
        }
        .font(.system(size: Theme.textXs))
        .foregroundStyle(Theme.muted)
        .padding(.horizontal, 4)
    }

    private func feedbackCard(message: String) -> some View {
        let summary = message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let hasDetails = summary.count > 1 || message.count > 120
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 15))
                .foregroundStyle(Theme.warningText)
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(summary.first.map(String.init) ?? message)
                    .font(.system(size: Theme.textSm, weight: .medium))
                    .foregroundStyle(Theme.fg)
                    .lineLimit(hasDetails ? 2 : nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if hasDetails {
                    DisclosureGroup(LoomCopy.errorDetails) {
                        ScrollView {
                            Text(message)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 92)
                        .padding(.top, 4)
                    }
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            GhostButton(.compact, action: store.dismissError) {
                Image(systemName: "xmark")
            }
            .help("关闭错误提示")
            .accessibilityLabel("关闭错误提示")
        }
        .padding(10)
        .background(Theme.warning.opacity(0.07), in: .rect(cornerRadius: Theme.radiusMd))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusMd)
                .strokeBorder(Theme.warningText.opacity(0.27))
                .allowsHitTesting(false)
        }
    }

    // MARK: Send, queue and stop

    /// Captured when the options open, not when an option is picked.
    private struct StopSelection: Identifiable {
        let turnId: String?
        var id: String? {
            turnId
        }
    }

    private var stopButton: some View {
        let stopping = store.requestingStop || store.state == .cancelling
        let showsOptions = store.needsStopChoice && (store.canStopTurn || store.canStopAndClearQueue)
        let title = if showsOptions {
            store.canStopTurn ? "停止选项" : "消息队列选项"
        } else {
            stopping ? LoomCopy.stopping : "停止本轮"
        }
        return GhostButton(.inline, hoverColor: Theme.errorText, hoverBackground: Theme.controlHighlight, minHeight: 30) {
            _ = stop()
        } label: {
            HStack(spacing: 4) {
                if stopping {
                    ProgressView().controlSize(.mini)
                        .frame(width: 12, height: 12)
                } else if store.isBusy {
                    Image(systemName: "stop.fill")
                        .foregroundStyle(Theme.errorText)
                } else {
                    Image(systemName: "tray")
                }
                if showsOptions {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                }
            }
        }
        .disabled(!editorActive || !(store.canStopTurn || store.canStopAndClearQueue))
        .keyboardShortcut(windowShortcutsEnabled ? KeyboardShortcut(.escape, modifiers: []) : nil)
        .help(stopping && !showsOptions ? title : "\(title)（⎋）")
        .accessibilityLabel(title)
        .popover(item: $stopSelection, arrowEdge: .top) { selection in
            stopOptions(for: selection)
        }
    }

    private func stopOptions(for selection: StopSelection) -> some View {
        let active = store.canStopTurn
        return VStack(alignment: .leading, spacing: 4) {
            Text(active ? "停止本轮？" : "待发送消息")
                .font(.system(size: Theme.textSm, weight: .semibold))
                .foregroundStyle(Theme.fg)
                .padding(.horizontal, 8)
                .padding(.top, 4)
            if active {
                PickerMenuItem(
                    title: "仅停止本轮",
                    desc: "保留待发送消息。队列中的消息可能会开启新一轮。",
                    isCurrent: false,
                ) { performStop(selection, clearQueue: false) }
            }
            PickerMenuItem(
                title: active ? "停止并清空队列" : "清空队列",
                desc: clearQueueExplanation(for: selection),
                isCurrent: false,
                role: .destructive,
            ) { performStop(selection, clearQueue: true) }
                .disabled(!store.canStopAndClearQueue)
        }
        .padding(6)
        .frame(width: 300, alignment: .leading)
        .background(Theme.bg1)
    }

    private func clearQueueExplanation(for selection: StopSelection) -> String {
        if selection.turnId == nil {
            return "此服务器不支持清空队列。"
        }
        if store.sendingPrompt {
            return "请等当前消息发送完成后再清空队列。"
        }
        if !store.needsStopChoice {
            return "没有待发送的消息。"
        }
        return "只移除尚未发送的消息，不会撤销已经完成的操作。"
    }

    private func performStop(_ selection: StopSelection, clearQueue: Bool) {
        stopSelection = nil
        Task { await store.stopTurn(expectedTurnId: selection.turnId, clearQueue: clearQueue) }
    }

    private var submitButton: some View {
        let queues = store.isBusy
        return Button { _ = send() } label: {
            HStack(spacing: 6) {
                Group {
                    if store.sendingPrompt {
                        ProgressView().controlSize(.mini).tint(Theme.muted)
                    } else {
                        Image(systemName: queues ? "text.badge.plus" : "arrow.up")
                            .font(.system(size: Theme.textXs, weight: .medium))
                    }
                }
                .frame(width: 14, height: 14)
                .accessibilityHidden(true)
                Text(queues ? "加入队列" : "发送")
                    .font(.system(size: Theme.textSm, weight: .medium))
            }
            .fixedSize()
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
            .foregroundStyle(canSend ? Theme.onAccent : Theme.muted)
            .background(canSend ? (sendHovered ? Theme.primaryHover : Theme.primary) : Theme.bg2, in: Capsule())
            .contentShape(Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(sendFocused ? Theme.focusRing : .clear, lineWidth: 2)
                    .padding(-3)
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .focused($sendFocused)
        .onHover { sendHovered = $0 }
        .disabled(!canSend)
        // When the editor is focused it handles the shortcuts itself, including IME preedit.
        .keyboardShortcut(windowShortcutsEnabled ? KeyboardShortcut(.return, modifiers: .command) : nil)
        .help(store.composerImageSendBlockReason ?? (queues ? "加入队列（↩）· 换行（⇧↩）" : "发送消息（↩）· 换行（⇧↩）"))
        .accessibilityLabel(store.sendingPrompt ? "正在发送消息" : queues ? "将消息加入队列" : "发送消息")
    }

    private var statusMessage: String? {
        if store.changingApprovalMode {
            return LoomCopy.updatingApprovalMode
        }
        if let change = store.changingModelSetting {
            return change == .model ? "正在切换模型…" : "正在调整推理强度…"
        }
        if store.sendingPrompt {
            return "正在发送消息…"
        }
        if store.importingComposerImages {
            return "正在处理图片…"
        }
        if let reason = store.composerImageSendBlockReason {
            return reason
        }
        if store.hasLoaded, !store.acceptsPrompt, store.state != .cancelling {
            return "暂时无法发送，草稿会保留。"
        }
        return nil
    }

    // MARK: Model and permissions

    private var modelPicker: some View {
        ModelReasoningControl(store: store, models: models, isOpen: $modelControlsOpen) {
            guard editorActive, ConfirmCenter.shared.current == nil else { return }
            focusToken += 1
        }
        .disabled(!editorActive || stopSelection != nil || approvalControlsOpen)
    }

    private var approvalPicker: some View {
        let status = store.approvalModeStatus
        let mode = status?.mode
        let generation = store.approvalModeGeneration
        let unavailable = store.approvalModeLoadError != nil || store.connection == .drained
        let label = mode?.label ?? (unavailable ? "审批不可用" : "正在加载审批…")
        let helpTitle = status != nil && store.approvalModeNeedsRefresh ? "上次确认的审批模式" : "审批模式"
        return PickerCapsule(
            title: "审批模式",
            icon: mode?.icon ?? "shield",
            label: label,
            isWarn: mode == .fullAccess,
            popoverWidth: 320, help: "\(helpTitle)：\(label)（仅限此会话）", isOpen: $approvalControlsOpen,
        ) { close in
            if store.changingApprovalMode {
                approvalPickerNotice(LoomCopy.updatingApprovalMode)
            } else if let error = store.approvalModeLoadError {
                approvalPickerNotice(status == nil
                    ? "无法加载审批模式：\(error)"
                    : "无法确认当前审批模式，显示的是上次确认的模式：\(error)")
                PickerMenuItem(title: "重试", isCurrent: false) { store.reloadApprovalMode() }
            } else if status != nil, store.approvalModeNeedsRefresh {
                approvalPickerNotice("正在确认审批模式，暂时无法切换。")
            } else if store.isBusy {
                approvalPickerNotice("本轮结束后才能切换审批模式。")
            }
            ForEach(SessionApprovalMode.allCases, id: \.self) { option in
                let disallowed = option == .fullAccess && status?.fullAccessAllowed == false
                PickerMenuItem(
                    title: option.label,
                    desc: disallowed ? "服务器的沙箱策略不允许使用完全访问。" : option.hint,
                    isCurrent: mode == option,
                    role: option == .fullAccess ? .destructive : nil,
                ) {
                    close()
                    selectApprovalMode(option, generation: generation)
                }
                .disabled(!store.canPickApprovalMode(option))
            }
        }
        .disabled(!editorActive || stopSelection != nil || modelControlsOpen)
    }

    private func approvalPickerNotice(_ message: String) -> some View {
        Text(message)
            .font(.system(size: Theme.textXs))
            .foregroundStyle(Theme.muted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(8)
    }

    private func selectApprovalMode(_ mode: SessionApprovalMode, generation: Int) {
        guard editorActive, ConfirmCenter.shared.current == nil, generation == store.approvalModeGeneration,
              store.canPickApprovalMode(mode) else { return }
        if mode != .fullAccess {
            Task { await store.pickApprovalMode(mode, expectedGeneration: generation) }
            if editorActive, ConfirmCenter.shared.current == nil {
                focusToken += 1
            }
            return
        }
        let request = ConfirmRequest(
            title: "为此会话启用完全访问？",
            message: "启用后，Loom 运行工具时不受沙箱隔离，也不会请求审批。工具可使用你的账户权限访问工作区之外的文件和服务。此设置不影响其他会话。",
            confirmTitle: "启用完全访问",
        ) {
            Task { await store.pickApprovalMode(.fullAccess, expectedGeneration: generation, confirmFullAccess: true) }
        }
        approvalConfirmationID = request.id
        ConfirmCenter.shared.ask(request)
    }

    private func dismissApprovalConfirmation() {
        if let id = approvalConfirmationID, ConfirmCenter.shared.current?.id == id {
            ConfirmCenter.shared.dismiss()
        }
        approvalConfirmationID = nil
    }

    // MARK: Submit

    private var placeholder: String {
        store.isBusy ? "写下后续消息…" : "告诉 Loom 你想做什么…"
    }

    private var inputHint: String {
        if let reason = store.composerImageSendBlockReason {
            return reason
        }
        if !store.acceptsPrompt {
            return "可继续编辑草稿，暂时无法发送"
        }
        return store.isBusy ? "回车加入队列，Shift 加回车换行" : "回车发送，Shift 加回车换行"
    }

    private var editorActive: Bool {
        isActive && isEnabled
    }

    private var canSend: Bool {
        editorActive && store.canSendDraft
    }

    private var windowShortcutsEnabled: Bool {
        editorActive && !editorFocused && !WindowTextInputTracker.shared.isTextInputFocused
            && !modelControlsOpen && !approvalControlsOpen
            && stopSelection == nil && ConfirmCenter.shared.current == nil
    }

    private var canHandleComposerAction: Bool {
        guard editorActive, !modelControlsOpen, !approvalControlsOpen, ConfirmCenter.shared.current == nil else { return false }
        let editor = NSApp?.keyWindow?.firstResponder as? ComposerNSTextView
        return editor?.hasMarkedText() != true
    }

    private func send() -> Bool {
        guard canHandleComposerAction, stopSelection == nil else { return false }
        clearCompletion()
        historyIndex = nil
        historyAppliedText = nil
        if store.changingModelSetting != nil || store.importingComposerImages || store.composerImageSendBlockReason != nil {
            return true
        }
        _ = store.sendComposerDraft()
        // Consume bare Return even when the draft is empty or temporarily blocked
        // so tapping Return never inserts accidental blank lines (use ⇧Return for newlines).
        return true
    }

    // MARK: Prompt history recall (↑ / ↓)

    private func navigatePromptHistory(_ delta: Int) -> Bool {
        guard editorActive, completionTrigger == nil, !modelControlsOpen, !approvalControlsOpen,
              stopSelection == nil, ConfirmCenter.shared.current == nil else { return false }
        let history = store.userPromptHistory
        guard !history.isEmpty else { return false }

        if delta < 0 {
            if let index = historyIndex {
                guard index > 0 else { return true }
                applyHistoryDraft(history[index - 1], newIndex: index - 1)
                return true
            }
            // Start recalling only when the composer is empty so multi-line editing keeps ↑ normal.
            guard store.composerDraft.isEmpty else { return false }
            stashedDraft = store.composerDraft
            let last = history.count - 1
            applyHistoryDraft(history[last], newIndex: last)
            return true
        } else {
            guard let index = historyIndex else { return false }
            if index + 1 < history.count {
                applyHistoryDraft(history[index + 1], newIndex: index + 1)
            } else {
                applyHistoryDraft(stashedDraft, newIndex: nil)
            }
            return true
        }
    }

    private func applyHistoryDraft(_ text: String, newIndex: Int?) {
        historyIndex = newIndex
        historyAppliedText = newIndex == nil ? nil : text
        store.composerDraft = text
    }

    // MARK: `@file` & `/command` autocomplete

    private func handleSelectionChange(_ text: String, caretUTF16: Int) {
        guard editorActive, !modelControlsOpen, !approvalControlsOpen, stopSelection == nil else {
            clearCompletion()
            return
        }
        guard let trigger = ComposerCompletionTrigger.detect(in: text, caretUTF16: caretUTF16) else {
            clearCompletion()
            dismissedCompletionRange = nil
            return
        }
        if let dismissed = dismissedCompletionRange, dismissed.location == trigger.replaceRange.location {
            return
        }
        dismissedCompletionRange = nil
        if trigger == completionTrigger {
            return
        }
        completionTrigger = trigger
        loadCompletions(for: trigger)
    }

    private func loadCompletions(for trigger: ComposerCompletionTrigger) {
        completionTask?.cancel()
        switch trigger.kind {
        case .slash:
            if let skills = cachedSkills {
                let items = ComposerCompletionItem.slashItems(skills: skills, query: trigger.query)
                completionItems = items
                completionHighlightID = items.first?.id
                completionLoading = false
            } else {
                let initial = ComposerCompletionItem.slashItems(skills: [], query: trigger.query)
                completionItems = initial
                completionHighlightID = initial.first?.id
                completionLoading = true
                completionTask = Task {
                    let skills = await store.availableSkills()
                    guard !Task.isCancelled else { return }
                    cachedSkills = skills
                    guard completionTrigger == trigger else { return }
                    let items = ComposerCompletionItem.slashItems(skills: skills, query: trigger.query)
                    completionItems = items
                    completionHighlightID = items.first?.id
                    completionLoading = false
                }
            }
        case .file:
            completionLoading = true
            completionTask = Task {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, completionTrigger == trigger else { return }
                let items: [ComposerCompletionItem]
                if trigger.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let entries = await store.rootWorkspaceFiles()
                    items = ComposerCompletionItem.fileItems(from: entries, query: "")
                } else {
                    let matches = await store.searchWorkspaceFiles(query: trigger.query)
                    items = ComposerCompletionItem.fileItems(from: matches)
                }
                guard !Task.isCancelled, completionTrigger == trigger else { return }
                completionItems = items
                completionHighlightID = items.first?.id
                completionLoading = false
            }
        }
    }

    private func handleCompletionKey(_ key: ComposerCompletionKey) -> Bool {
        guard completionTrigger != nil else { return false }
        switch key {
        case .dismiss:
            dismissCompletion()
            return true
        case .moveUp:
            moveCompletionHighlight(-1)
            return true
        case .moveDown:
            moveCompletionHighlight(1)
            return true
        case .commit:
            guard let item = completionItems.first(where: { $0.id == completionHighlightID }) ?? completionItems.first
            else { return false }
            applyCompletion(item)
            return true
        }
    }

    private func moveCompletionHighlight(_ delta: Int) {
        guard !completionItems.isEmpty else { return }
        let current = completionItems.firstIndex { $0.id == completionHighlightID } ?? 0
        let next = (current + delta + completionItems.count) % completionItems.count
        completionHighlightID = completionItems[next].id
        completionScrollToken &+= 1
    }

    private func applyCompletion(_ item: ComposerCompletionItem) {
        guard let trigger = completionTrigger else { return }
        let result = trigger.apply(insertion: item.insertion, to: store.composerDraft)
        clearCompletion()
        dismissedCompletionRange = trigger.replaceRange
        let nextToken = (selectionRequest?.token ?? 0) &+ 1
        selectionRequest = (location: result.caretUTF16, token: nextToken)
        store.composerDraft = result.text
        focusToken += 1
    }

    private func dismissCompletion() {
        dismissedCompletionRange = completionTrigger?.replaceRange
        clearCompletion()
    }

    private func clearCompletion() {
        completionTask?.cancel()
        completionTask = nil
        completionTrigger = nil
        completionItems = []
        completionLoading = false
        completionHighlightID = nil
    }

    private func stop() -> Bool {
        guard canHandleComposerAction else { return false }
        if stopSelection != nil {
            stopSelection = nil
            return true
        }
        guard store.canStopTurn || store.canStopAndClearQueue else { return false }
        let selection = StopSelection(turnId: store.turnId)
        if store.needsStopChoice || !store.canStopTurn {
            stopSelection = selection
        } else {
            performStop(selection, clearQueue: false)
        }
        return true
    }
}

// MARK: - Picker options

extension SessionApprovalMode {
    var label: String {
        switch self {
        case .requestApproval: "请求审批"
        case .autoReview: LoomCopy.autoReview
        case .fullAccess: "完全访问"
        }
    }

    var icon: String {
        switch self {
        case .requestApproval: "shield"
        case .autoReview: "shield.lefthalf.filled"
        case .fullAccess: "shield.slash"
        }
    }

    var hint: String {
        switch self {
        case .requestApproval: "需要审批的工具调用会询问你。"
        case .autoReview: "符合条件的调用由模型审批。MCP 工具可在「设置 → MCP」展开服务器后开启自动审批。"
        case .fullAccess: "此会话运行工具时不受沙箱隔离，也不会请求审批。"
        }
    }
}

// MARK: - Model and reasoning popover

/// Keep the source of the setting separate from its effective level. Clicking
/// the highlighted default tier still pins it explicitly for this session.
struct ReasoningDialState: Equatable {
    static let orderedLevels = ["low", "medium", "high"]

    let options: MetaModels.ReasoningOptions?
    let override: String?
    let effective: String?
    let fallbackFrom: String?

    var levels: [String] {
        guard let options else { return Self.orderedLevels }
        return Self.orderedLevels.filter { options.levels.contains($0) }
    }

    var policies: [String] {
        var values = ["default"]
        if levels.contains("low"), levels.contains("high") {
            values.append("auto")
        }
        if options?.levels.contains("off") != false || override == "off" {
            values.append("off")
        }
        return values
    }

    /// A fallback follows the model for now, but "跟随模型" still clears a saved choice.
    var currentChoice: String? {
        override ?? (fallbackFrom == nil ? "default" : nil)
    }

    var shownEffort: String {
        effective ?? override ?? options?.defaultEffort ?? "default"
    }

    var shownLevel: String? {
        levels.contains(shownEffort) ? shownEffort : nil
    }

    var fallbackNote: String? {
        guard let fallbackFrom else { return nil }
        let preference = LoomCopy.reasoningEffort(fallbackFrom)
        return "当前模型不支持「\(preference)」，暂用模型默认。切回兼容模型后会恢复。"
    }

    func label(for effort: String) -> String {
        if effort == "off", options?.disablesThinking != true {
            return "不指定"
        }
        if effort.hasPrefix("budget:"), let budget = Int64(effort.dropFirst("budget:".count)) {
            return "\(formatTokenCount(budget)) 预算"
        }
        return LoomCopy.reasoningEffort(effort)
    }

    func policyLabel(for effort: String) -> String {
        effort == "default" ? "跟随模型" : label(for: effort)
    }

    func description(for effort: String) -> String {
        switch effort {
        case "default": fallbackFrom == nil ? "跟随模型的推理设置。" : "清除已保存的推理偏好，跟随模型。"
        case "auto": "规划时多想，执行时少想，连续失败后加深推理。"
        case "off": options?.disablesThinking == true ? "不启用扩展思考。" : "不向模型指定推理强度。"
        case "low": "适合简单问答和小改动。"
        case "medium": "在响应速度和推理深度之间取平衡。"
        case "high": "给复杂分析和难题留出更多推理空间。"
        default: "由模型配置决定。"
        }
    }
}

@MainActor
private struct ComposerModelSelection {
    let store: SessionStore
    let models: [MetaModels.ModelInfo]

    var ref: String {
        store.modelRef
    }

    var model: MetaModels.ModelInfo? {
        store.catalogModel
    }

    var label: String {
        let currentRef = ref
        let name = if !store.modelName.isEmpty {
            store.modelName
        } else {
            String(currentRef.split(separator: "/", maxSplits: 1).last ?? "")
        }
        guard !name.isEmpty else { return "选择模型" }
        return models.contains { $0.name == name && $0.id != currentRef } ? currentRef : name
    }

    var dial: ReasoningDialState {
        ReasoningDialState(
            options: store.reasoningOptions ?? model?.reasoning, override: store.reasoningOverride,
            effective: store.effectiveReasoningEffort, fallbackFrom: store.reasoningFallbackFrom,
        )
    }
}

/// Propose a ceiling to the text without making the label fill that width.
private struct CappedComposerLabel: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let width = min(proposal.width ?? maxWidth, maxWidth)
        return subviews.first?.sizeThatFits(.init(width: width, height: proposal.height)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .init(bounds.size))
    }
}

private struct ModelReasoningControl: View {
    let store: SessionStore
    let models: [MetaModels.ModelInfo]
    @Binding var isOpen: Bool
    let returnToComposer: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        let selection = ComposerModelSelection(store: store, models: models)
        let modelLabel = selection.label
        let dial = selection.dial
        let effortLabel = dial.label(for: dial.shownEffort)
        let source = dial.override == nil ? "（跟随模型）" : ""
        let detail = "\(selection.ref.isEmpty ? modelLabel : selection.ref) · 推理：\(effortLabel)\(source)"
        return Button {
            isOpen.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "cpu")
                    .font(.system(size: Theme.textXs, weight: .medium))
                    .foregroundStyle(Theme.muted)
                    .fixedSize()
                    .accessibilityHidden(true)
                CappedComposerLabel(maxWidth: 168) {
                    Text(modelLabel)
                        .font(.system(size: Theme.textSm, weight: .medium))
                        .foregroundStyle(Theme.fg)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Capsule()
                    .fill(Theme.muted.opacity(0.65))
                    .frame(width: 2, height: 2)
                CappedComposerLabel(maxWidth: 66) {
                    Text(effortLabel)
                        .font(.system(size: Theme.textXs, weight: .semibold))
                        .foregroundStyle(dial.override == nil ? Theme.muted : Theme.primaryText)
                        .lineLimit(1)
                }
                .layoutPriority(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(Theme.muted)
                    .fixedSize()
            }
        }
        .buttonStyle(ComposerCapsuleStyle(hovered: hovered, focused: focused, isOpen: isOpen))
        .focused($focused)
        .onHover { hovered = $0 }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled {
                isOpen = false
            }
        }
        .help("\(detail) · 点击调整")
        .accessibilityLabel("调整推理强度或切换模型")
        .accessibilityValue(detail)
        .popover(isPresented: $isOpen, arrowEdge: .top) {
            ModelReasoningPopover(store: store, models: models) {
                isOpen = false
                returnToComposer()
            }
            .presentationCompactAdaptation(.popover)
        }
    }
}

private struct ModelReasoningPopover: View {
    let store: SessionStore
    let models: [MetaModels.ModelInfo]
    let closeAndResumeTyping: () -> Void

    @FocusState private var dialFocused: Bool
    @State private var showingModels = false
    @State private var previewLevel: String?

    var body: some View {
        // Read the store in the hosted view so remote changes update open controls too.
        let selection = ComposerModelSelection(store: store, models: models)
        let dial = selection.dial
        let currentID = selection.model?.id
        return Group {
            if showingModels {
                ComposerModelBrowser(
                    models: models, currentID: currentID, canPick: store.canChangeModelSettings,
                    goBack: { showingModels = false }, pick: { pickModel($0, currentID: currentID) },
                )
            } else {
                reasoningPanel(dial, modelLabel: selection.label, modelRef: selection.ref)
                    .onAppear { dialFocused = !dial.levels.isEmpty }
            }
        }
        .frame(width: 318)
        .background(Theme.bg1)
        .onChange(of: selection.ref) { _, _ in previewLevel = nil }
        .onChange(of: dial) { _, _ in previewLevel = nil }
        .onExitCommand {
            if showingModels {
                showingModels = false
            } else {
                closeAndResumeTyping()
            }
        }
    }

    private func reasoningPanel(_ dial: ReasoningDialState, modelLabel: String, modelRef: String) -> some View {
        VStack(spacing: 12) {
            VStack(spacing: 3) {
                Text("推理强度")
                    .font(.system(size: Theme.textXs, weight: .medium))
                    .foregroundStyle(Theme.muted)
                Text(dial.label(for: previewLevel ?? dial.shownEffort))
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(Theme.heading)
                    .accessibilityAddTraits(.isHeader)
                modelButton(label: modelLabel, ref: modelRef)
            }

            if !dial.levels.isEmpty {
                EffortTrack(
                    levels: dial.levels, selected: dial.shownLevel, preview: $previewLevel,
                    pick: { pickEffort($0, dial: dial) },
                )
                .disabled(!store.canChangeModelSettings)
                .focusable(store.canChangeModelSettings)
                .focusEffectDisabled()
                .focused($dialFocused)
                .padding(3)
                .controlOutline(in: .rect(cornerRadius: Theme.radiusLg), focused: dialFocused)
                .onKeyPress(.leftArrow) { moveLevel(-1, dial: dial) }
                .onKeyPress(.rightArrow) { moveLevel(1, dial: dial) }
                .onKeyPress(.return) { confirmLevel(dial) }
                .onKeyPress(.space) { confirmLevel(dial) }
            }

            Text(dial.fallbackNote ?? dial.description(for: previewLevel ?? dial.shownEffort))
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.hint)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Hairline(axis: .horizontal)

            HStack(spacing: 6) {
                ForEach(dial.policies, id: \.self) { effort in
                    let selected = dial.currentChoice == effort
                    Button { pickEffort(effort, dial: dial) } label: {
                        HStack(spacing: 4) {
                            Image(systemName: policyIcon(effort))
                                .font(.system(size: 10, weight: .semibold))
                            Text(dial.policyLabel(for: effort))
                                .lineLimit(1)
                        }
                        .foregroundStyle(selected ? Theme.primaryText : Theme.hint)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 26)
                        .background(selected ? Theme.selection : Theme.bg2, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(dial.description(for: effort))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .font(.system(size: Theme.textXs, weight: .medium))
            .disabled(!store.canChangeModelSettings)

            timingNote
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func modelButton(label: String, ref: String) -> some View {
        GhostButton(.inline, font: .system(size: Theme.textSm)) {
            previewLevel = nil
            showingModels = true
        } label: {
            HStack(spacing: 5) {
                Text(label)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .fixedSize()
            }
        }
        .help("切换模型 · \(ref.isEmpty ? label : ref)")
        .accessibilityLabel("切换模型")
        .accessibilityValue(label)
    }

    private var timingNote: some View {
        let text = if let change = store.changingModelSetting {
            change == .model ? "正在切换模型…" : "正在调整推理强度…"
        } else if !store.canChangeModelSettings {
            "会话就绪后可调整"
        } else if store.isBusy || store.state == .cancelling {
            "下一轮生效，不打断当前回复"
        } else {
            "从下一轮开始生效"
        }
        return Text(text)
            .font(.system(size: Theme.textXs))
            .foregroundStyle(Theme.muted)
    }

    private func policyIcon(_ effort: String) -> String {
        switch effort {
        case "auto": "sparkles"
        case "off": "minus.circle"
        default: "arrow.turn.down.right"
        }
    }

    private func pickEffort(_ effort: String, dial: ReasoningDialState) {
        guard store.canChangeModelSettings else { return }
        if effort == dial.currentChoice || store.pickReasoning(effort) != nil {
            closeAndResumeTyping()
        }
    }

    private func pickModel(_ model: MetaModels.ModelInfo, currentID: String?) {
        guard store.canChangeModelSettings else { return }
        if model.id == currentID || store.pickModel(model) != nil {
            closeAndResumeTyping()
        }
    }

    private func moveLevel(_ delta: Int, dial: ReasoningDialState) -> KeyPress.Result {
        guard store.canChangeModelSettings, !dial.levels.isEmpty else { return .ignored }
        let position = (previewLevel ?? dial.shownLevel).flatMap { dial.levels.firstIndex(of: $0) }
        let next = position.map { min(max($0 + delta, 0), dial.levels.count - 1) }
            ?? (delta > 0 ? 0 : dial.levels.count - 1)
        previewLevel = dial.levels[next]
        return .handled
    }

    private func confirmLevel(_ dial: ReasoningDialState) -> KeyPress.Result {
        guard store.canChangeModelSettings,
              let level = previewLevel ?? dial.shownLevel ?? dial.levels.first else { return .ignored }
        pickEffort(level, dial: dial)
        return .handled
    }
}

/// The track is discrete: a drag previews the nearest tick and commits only
/// when released. Named button alternatives expose the same choices to VoiceOver.
private struct EffortTrack: View {
    let levels: [String]
    let selected: String?
    @Binding var preview: String?
    let pick: (String) -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var draggingLevel: String?

    private var displayed: String? {
        draggingLevel ?? preview ?? selected
    }

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geometry in
                let size = geometry.size
                let start = size.width / CGFloat(levels.count) / 2
                let end = size.width - start
                let active = displayed.flatMap { levels.firstIndex(of: $0) }
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Theme.bg3)
                        .frame(width: max(22, end - start + 22), height: 10)
                        .position(x: size.width / 2, y: size.height / 2)
                    if let active {
                        let x = position(active, width: size.width)
                        Capsule()
                            .fill(Theme.primary.opacity(0.84))
                            .frame(width: max(10, x - start + 10), height: 10)
                            .position(x: (start + x) / 2, y: size.height / 2)
                        Circle()
                            .fill(Theme.primary)
                            .overlay { Circle().strokeBorder(Theme.onAccent.opacity(0.55), lineWidth: 2) }
                            .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
                            .frame(width: 20, height: 20)
                            .position(x: x, y: size.height / 2)
                    }
                    ForEach(levels.indices, id: \.self) { index in
                        if index != active {
                            Circle()
                                .fill(Theme.hint.opacity(0.85))
                                .frame(width: 4, height: 4)
                                .position(x: position(index, width: size.width), y: size.height / 2)
                        }
                    }
                }
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($draggingLevel) { value, state, _ in
                            guard isEnabled else { return }
                            state = level(at: value.location.x, width: size.width)
                        }
                        .onEnded { value in
                            guard isEnabled else { return }
                            pick(level(at: value.location.x, width: size.width))
                        },
                )
                .onChange(of: draggingLevel) { _, level in
                    if let level {
                        preview = level
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: displayed)
                .accessibilityHidden(true)
            }
            .frame(height: 27)

            HStack(spacing: 0) {
                ForEach(levels, id: \.self) { level in
                    let active = displayed == level
                    Button { pick(level) } label: {
                        Text(LoomCopy.reasoningEffort(level))
                            .font(.system(size: Theme.textSm, weight: active ? .semibold : .regular))
                            .foregroundStyle(active ? Theme.primaryText : Theme.hint)
                            .frame(maxWidth: .infinity, minHeight: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(LoomCopy.reasoningEffort(level))推理强度")
                    .accessibilityAddTraits(selected == level ? .isSelected : [])
                }
            }
        }
    }

    private func position(_ index: Int, width: CGFloat) -> CGFloat {
        width * (CGFloat(index) + 0.5) / CGFloat(levels.count)
    }

    private func level(at x: CGFloat, width: CGFloat) -> String {
        let fraction = min(max(x / max(width, 1), 0), 1)
        return levels[min(Int(fraction * CGFloat(levels.count)), levels.count - 1)]
    }
}

private struct ComposerModelBrowser: View {
    let models: [MetaModels.ModelInfo]
    let currentID: String?
    let canPick: Bool
    let goBack: () -> Void
    let pick: (MetaModels.ModelInfo) -> Void

    @State private var query = ""
    @State private var highlightedID: String?
    @State private var keyboardScrollToken = 0
    @FocusState private var searchFocused: Bool

    private var visibleModels: [MetaModels.ModelInfo] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let matches = models.filter { model in
            let searchText = "\(model.id) \(model.provider) \(model.name)"
            return terms.allSatisfy { searchText.localizedStandardContains($0) }
        }
        // Pin the current model without changing the rest of the configured order.
        return matches.filter { $0.id == currentID } + matches.filter { $0.id != currentID }
    }

    var body: some View {
        let results = visibleModels
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                GhostButton(.inline, action: goBack) {
                    Image(systemName: "chevron.left")
                }
                .help("返回推理设置")
                .accessibilityLabel("返回推理设置")
                Text("切换模型")
                    .font(Theme.sectionTitleFont)
                    .foregroundStyle(Theme.heading)
                    .accessibilityAddTraits(.isHeader)
            }

            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Theme.muted)
                    .accessibilityHidden(true)
                TextField("搜索模型或提供方", text: $query)
                    .textFieldStyle(.plain)
                    .foregroundStyle(Theme.fg)
                    .focused($searchFocused)
                    .onKeyPress(.upArrow) { moveHighlight(-1, in: results) }
                    .onKeyPress(.downArrow) { moveHighlight(1, in: results) }
                    .onSubmit {
                        if canPick, let model = results.first(where: { $0.id == highlightedID }) ?? results.first {
                            pick(model)
                        }
                    }
                if !query.isEmpty {
                    GhostButton(.compact) {
                        query = ""
                        searchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .accessibilityLabel("清空搜索")
                }
            }
            .font(.system(size: Theme.textSm))
            .padding(.horizontal, 9)
            .frame(height: 31)
            .background(Theme.bg2, in: .rect(cornerRadius: Theme.radiusMd))
            .controlOutline(in: .rect(cornerRadius: Theme.radiusMd), focused: searchFocused, border: Theme.borderStrong)

            if results.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: models.isEmpty ? "square.stack" : "magnifyingglass")
                        .font(.system(size: 17))
                        .accessibilityHidden(true)
                    Text(models.isEmpty ? "暂无可选模型" : "没有匹配的模型")
                        .font(.system(size: Theme.textSm))
                }
                .foregroundStyle(Theme.hint)
                .frame(maxWidth: .infinity, minHeight: 92)
            } else {
                modelRows(results)
            }

            Text(canPick ? "↑ ↓ 选择 · ↩ 切换 · ⎋ 返回" : "会话就绪后可切换模型")
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
                .frame(maxWidth: .infinity)
        }
        .padding(12)
        .onAppear { searchFocused = true }
        .onChange(of: query) { _, _ in highlightedID = visibleModels.first?.id }
    }

    private func modelRows(_ results: [MetaModels.ModelInfo]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(results) { model in
                        modelRow(model, highlighted: model.id == (highlightedID ?? results.first?.id))
                            .id(model.id)
                    }
                }
            }
            .frame(height: min(250, CGFloat(results.count) * 43 - 3))
            .onChange(of: keyboardScrollToken) { _, _ in
                if let id = highlightedID {
                    proxy.scrollTo(id)
                }
            }
        }
    }

    private func modelRow(_ model: MetaModels.ModelInfo, highlighted: Bool) -> some View {
        let current = model.id == currentID
        return Button { pick(model) } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.name)
                        .font(.system(size: Theme.textSm, weight: current ? .semibold : .medium))
                        .foregroundStyle(current ? Theme.primaryText : Theme.fg)
                    Text(model.provider)
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.hint)
                }
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                if model.supportsImageInput {
                    Image(systemName: "photo")
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.hint)
                        .help("支持图片输入")
                        .accessibilityLabel("支持图片输入")
                }
                if let window = model.contextWindow, window > 0 {
                    Text(formatTokenCount(Int64(window)))
                        .font(Theme.monoXs)
                        .foregroundStyle(Theme.hint)
                        .fixedSize()
                        .accessibilityLabel("上下文 \(window) 个 Token")
                }
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.primaryText)
                    .opacity(current ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 9)
            .frame(height: 40)
            .background(highlighted ? Theme.controlHighlight : .clear, in: .rect(cornerRadius: Theme.radiusMd))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canPick)
        .onHover {
            hovering in if hovering {
                highlightedID = model.id
            }
        }
        .help(model.id)
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    private func moveHighlight(_ delta: Int, in results: [MetaModels.ModelInfo]) -> KeyPress.Result {
        guard !results.isEmpty else { return .handled }
        let current = results.firstIndex { $0.id == highlightedID } ?? 0
        highlightedID = results[min(max(current + delta, 0), results.count - 1)].id
        keyboardScrollToken &+= 1
        return .handled
    }
}

// MARK: - Permissions popover

/// Quiet until hovered or open; a permission warning stays visible in either state.
private struct PickerCapsule<Content: View>: View {
    let title: String
    let icon: String
    let label: String
    var isWarn = false
    var popoverWidth: CGFloat
    var help: String
    @Binding var isOpen: Bool
    @ViewBuilder var content: (_ close: @escaping () -> Void) -> Content

    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        Button {
            isOpen.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: Theme.textXs, weight: .medium))
                    .fixedSize()
                Text(label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(isWarn ? Theme.warningText : Theme.muted)
                    .fixedSize()
            }
            .font(.system(size: Theme.textSm, weight: .medium))
            .foregroundStyle(isWarn ? Theme.warningText : Theme.fg)
        }
        .buttonStyle(ComposerCapsuleStyle(hovered: hovered, focused: focused, isOpen: isOpen, warns: isWarn))
        .focused($focused)
        .onHover { hovered = $0 }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled {
                isOpen = false
            }
        }
        .help(help)
        .accessibilityLabel(title)
        .accessibilityValue(label)
        .popover(isPresented: $isOpen, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 2) {
                content { isOpen = false }
            }
            .padding(6)
            .frame(width: popoverWidth, alignment: .leading)
            .background(Theme.bg1)
            .presentationCompactAdaptation(.popover)
        }
    }
}

private struct ComposerCapsuleStyle: ButtonStyle {
    let hovered: Bool
    let focused: Bool
    let isOpen: Bool
    var warns = false
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        let highlighted = isEnabled && (hovered || isOpen || configuration.isPressed)
        let shape = RoundedRectangle(cornerRadius: Theme.radiusMd)
        let surface = warns ? Theme.warningText.opacity(highlighted ? 0.16 : 0.08) : (highlighted ? Theme.controlHighlight : Theme.bg2)
        let border = isOpen ? Theme.borderStrong : (warns ? Theme.warningText.opacity(0.42) : nil)
        return configuration.label
            .padding(.horizontal, 9)
            .frame(minHeight: 28)
            .background(surface, in: shape)
            .controlOutline(in: shape, focused: focused, border: border)
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.56)
    }
}

/// One row in a picker popover (.menu-item): title, optional detail on
/// the right, ✓ for the current value. A long description belongs on a
/// second line (`desc`, the WebUI's .menu-item-hint) — as trailing
/// `detail` it rags against the title column.
private struct PickerMenuItem: View {
    let title: String
    var detail: String?
    var desc: String?
    let isCurrent: Bool
    var help: String?
    var role: ButtonRole?
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        RowButton(role: role, action: action) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: Theme.textMd))
                        .foregroundStyle(titleColor)
                    Spacer()
                    if let detail {
                        Text(detail)
                            .font(.system(size: Theme.textXs))
                            .foregroundStyle(Theme.hint)
                    }
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.primaryText)
                        .opacity(isCurrent ? 1 : 0)
                        .accessibilityHidden(true)
                }
                if let desc {
                    Text(desc)
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.hint)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .help(help ?? "")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private var titleColor: Color {
        if !isEnabled {
            return Theme.muted
        }
        if role == .destructive {
            return Theme.errorText
        }
        return isCurrent ? Theme.primaryText : Theme.fg
    }
}

// MARK: - Plan panel

/// A one-line progress summary above the composer. Expand it to inspect the plan
/// and step timings. A completed plan retires only when it isn't being inspected.
struct PlanPanel: View {
    let plan: PlanPayload
    let isActive: Bool
    var onDraftCommand: ((String) -> Void)?

    @State private var expanded = false
    @FocusState private var headerFocused: Bool
    @State private var retiring = false
    @State private var retired = false
    @State private var hovered = false
    @State private var retirementTask: Task<Void, Never>?
    /// Row flash guiding the eye from the header text to the highlighted
    /// active row when the list unfolds.
    @State private var flashedStep: Int?
    @State private var flashTask: Task<Void, Never>?
    /// When the current step started (the elapsed readout's base) —
    /// re-anchored on every step change.
    @State private var currentSince = Date()
    /// Panel birth / completion: the base of the "total" line.
    @State private var startedAt = Date()
    @State private var finishedAt: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var items: [PlanPayload.Item] {
        plan.items
    }

    private var doneCount: Int {
        items.filter { Self.renderStatus($0.status) == "done" }.count
    }

    private var currentIndex: Int? {
        items.firstIndex { $0.status == "in_progress" }
    }

    private var blockedIndex: Int? {
        items.firstIndex { $0.status == "blocked" }
    }

    private var scrollIndex: Int? {
        blockedIndex ?? currentIndex
    }

    private var allDone: Bool {
        doneCount == items.count
    }

    private static let waitingForUser = "等待用户"

    /// Accept the legacy todo/done spellings and treat unknown statuses as todo.
    private static func renderStatus(_ status: String) -> String {
        switch status {
        case "completed", "done": "done"
        case "in_progress", "blocked": status
        default: "todo"
        }
    }

    var body: some View {
        Group {
            if !retired {
                VStack(alignment: .leading, spacing: 0) {
                    headerRow

                    if expanded {
                        itemList
                            .transition(.opacity)
                    }
                }
                .background(hovered && !expanded ? Theme.bg2 : Theme.bg1, in: .rect(cornerRadius: Theme.radiusLg))
                .clipShape(.rect(cornerRadius: Theme.radiusLg))
                .opacity(retiring ? 0 : 1)
                .offset(y: retiring && !reduceMotion ? 3 : 0)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: retiring)
            }
        }
        .onAppear {
            if allDone {
                finishedAt = Date()
            }
            updateRetirement()
        }
        .onChange(of: allDone) { _, done in
            finishedAt = done ? Date() : nil
            if done, !isActive {
                expanded = false
            }
            updateRetirement()
        }
        .onChange(of: isActive) { _, active in
            if !active {
                hovered = false
                headerFocused = false
                if allDone {
                    expanded = false
                }
            }
            updateRetirement()
        }
        .onChange(of: currentIndex) { _, _ in currentSince = Date() }
        .onChange(of: expanded) { _, isExpanded in
            if isExpanded, blockedIndex == nil, let currentIndex {
                flashTask?.cancel()
                flashedStep = currentIndex
                flashTask = Task {
                    try? await Task.sleep(for: .milliseconds(120))
                    guard !Task.isCancelled else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.7)) { flashedStep = nil }
                }
            }
            updateRetirement()
        }
        .onDisappear {
            retirementTask?.cancel()
            flashTask?.cancel()
        }
    }

    // MARK: Header (steady state: the one "now playing" line)

    /// Collapsed shows the blocked or current step; expanded shows the plan title.
    private var headerText: String {
        if expanded {
            let title = plan.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return title.isEmpty ? "执行计划" : title
        }
        if allDone {
            return "已完成全部 \(items.count) 步"
        }
        if let scrollIndex {
            return items[scrollIndex].goal
        }
        return items.first { Self.renderStatus($0.status) != "done" }?.goal ?? "执行计划"
    }

    private var headerStatus: String {
        if blockedIndex != nil {
            return "blocked"
        }
        if allDone {
            return "done"
        }
        return currentIndex == nil ? "todo" : "in_progress"
    }

    private var headerTint: Color {
        if expanded {
            return Theme.fg
        }
        if allDone {
            return Theme.successText
        }
        return scrollIndex == nil ? Theme.muted : Theme.fg
    }

    private var headerHint: String {
        blockedIndex == nil ? headerText : "\(Self.waitingForUser)：\(headerText)"
    }

    private var waitingLabel: some View {
        Text(Self.waitingForUser)
            .font(.system(size: Theme.textXs, weight: .medium))
            .foregroundStyle(Theme.warningText)
            .fixedSize()
    }

    private var headerRow: some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { expanded.toggle() }
        } label: {
            HStack(spacing: 10) {
                PlanStepNode(status: headerStatus)
                    .frame(width: 16, height: 16)
                    .frame(width: 18)
                Text(headerText)
                    .font(.system(size: Theme.textSm,
                                  weight: expanded || allDone ? .semibold : .medium))
                    .foregroundStyle(headerTint)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Step advance = a departure-board flip, not a silent swap.
                    .id(headerText)
                    .transition(.opacity)
                if blockedIndex != nil {
                    waitingLabel
                }
                if expanded, let finishedAt {
                    Text("总用时 \(formatElapsedTime(max(0, finishedAt.timeIntervalSince(startedAt))))")
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                        .monospacedDigit()
                }
                Text("\(doneCount)/\(items.count)")
                    .font(.system(size: Theme.textXs, weight: .medium, design: .monospaced))
                    .foregroundStyle(allDone ? Theme.successText : Theme.muted)
                    .monospacedDigit()
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Theme.muted)
                    .rotationEffect(.degrees(expanded ? 180 : 0))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($headerFocused)
        .onHover { hovered = $0 }
        .onChange(of: hovered) { _, _ in updateRetirement() }
        .onChange(of: headerFocused) { _, _ in updateRetirement() }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: currentIndex)
        .help(headerHint)
        .accessibilityLabel("\(headerHint)，共 \(items.count) 步，已完成 \(doneCount) 步")
        .accessibilityValue(expanded ? LoomCopy.expanded : LoomCopy.collapsed)
        .accessibilityHint(expanded ? "收起执行计划" : "展开执行计划")
    }

    // MARK: Expanded timeline (rail = progress bar)

    private var itemRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                let status = Self.renderStatus(item.status)
                let emphasized = status == "in_progress" || status == "blocked"
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 10) {
                        PlanStepNode(status: status, base: Theme.bg1)
                            .frame(width: 16, height: 16)
                            .frame(width: 18)
                        Text(item.goal)
                            .font(.system(size: Theme.textSm, weight: emphasized ? .medium : .regular))
                            .foregroundStyle(emphasized ? Theme.fg : Theme.muted)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if status == "in_progress" {
                            PlanElapsedText(since: currentSince)
                        } else if status == "blocked" {
                            waitingLabel
                        }
                    }
                    .frame(height: 24)
                    if status == "blocked" {
                        VStack(alignment: .leading, spacing: 2) {
                            if let reason = item.blocker?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
                                Text(reason)
                            }
                            if index == blockedIndex {
                                HStack(spacing: 8) {
                                    Text("处理后发送 `/resume-task`。")
                                    if let onDraftCommand {
                                        Button("填入 /resume-task") {
                                            onDraftCommand("/resume-task")
                                        }
                                        .buttonStyle(.link)
                                        .font(.system(size: Theme.textXs, weight: .medium))
                                    }
                                }
                            }
                        }
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 28)
                        .padding(.bottom, 4)
                    }
                }
                .background(
                    flashedStep == index ? Theme.primary.opacity(0.12) : Color.clear,
                    in: RoundedRectangle(cornerRadius: Theme.radiusSm),
                )
                .background(alignment: .topLeading) {
                    // Span the full row, including a wrapped blocker, from
                    // this node's center to the next node's center.
                    if index < items.count - 1 {
                        PlanRailLine(status: status)
                            .frame(width: 2)
                            .offset(x: 8, y: 12)
                    }
                }
                .id(index)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.5), value: flashedStep)
        .background(alignment: .topLeading) {
            // Trunk stitching the header node to the first row, colored by
            // the progress INTO step 1. The 7pt above the list top reaches
            // into the header's bottom padding (the node ends there); in
            // the scrolling variant that part clips at the viewport — the
            // rail simply continues out of view.
            PlanRailLine(status: Self.renderStatus(items.first?.status ?? "pending"))
                .frame(width: 2, height: 11)
                .offset(x: 8, y: -7)
        }
    }

    @ViewBuilder
    private var itemList: some View {
        // Leading inset aligns the rail with the header's node column
        // (header padding 10 + node column 18 ⇒ node center x = 19).
        if items.count > 6 || blockedIndex != nil {
            ScrollViewReader { proxy in
                let anchor: UnitPoint = blockedIndex == nil ? .center : .top
                ScrollView { itemRows }
                    .frame(maxHeight: 168) // ~7 single-line rows
                    .onChange(of: scrollIndex, initial: true) { previous, current in
                        guard isActive, let current else { return }
                        let animation = !reduceMotion && previous != current ? Animation.easeOut(duration: 0.2) : nil
                        withAnimation(animation) { proxy.scrollTo(current, anchor: anchor) }
                    }
                    .onChange(of: isActive) { _, active in
                        if active, let scrollIndex {
                            proxy.scrollTo(scrollIndex, anchor: anchor)
                        }
                    }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        } else {
            itemRows
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
        }
    }

    // MARK: Lifecycle

    private func updateRetirement() {
        retirementTask?.cancel()
        retirementTask = nil
        guard allDone else {
            retiring = false
            retired = false
            return
        }
        guard !retired else { return }
        guard !isActive || (!expanded && !hovered && !headerFocused) else {
            retiring = false
            return
        }
        retirementTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(2200))
                guard !Task.isCancelled else { return }
                retiring = true
                try await Task.sleep(for: .milliseconds(360))
                guard !Task.isCancelled else { return }
                retired = true
            } catch {
                // A changed or expanded plan cancels the pending retirement.
            }
        }
    }
}

/// Timeline node: done pops a checkmark in (spring), the active node
/// breathes (the agent-liveness signal), upcoming steps are quiet hollow
/// rings.
private struct PlanStepNode: View {
    let status: String
    /// Opaque disc behind the node: list rows pass it so the continuous
    /// rail terminates visually at the node instead of showing through
    /// the hollow rings (the trace dot's trick). The header node needs
    /// none — no rail crosses it.
    var base: Color?

    @State private var breathing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let base {
                Circle().fill(base)
            }
            switch status {
            case "done":
                Circle().fill(Theme.success)
                Image(systemName: "checkmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Theme.onBrightFill)
                    .transition(.scale(scale: 0.2).combined(with: .opacity))
            case "in_progress":
                Circle().strokeBorder(Theme.primary.opacity(0.7), lineWidth: 1.5)
                Circle()
                    .fill(Theme.primary)
                    .frame(width: 6, height: 6)
                    .scaleEffect(reduceMotion ? 1 : (breathing ? 1.25 : 0.8))
                    .opacity(reduceMotion ? 1 : (breathing ? 1 : 0.55))
            case "blocked":
                Circle().strokeBorder(Theme.warningText, lineWidth: 1)
                Image(systemName: "pause.fill")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(Theme.warningText)
            default:
                Circle().strokeBorder(Theme.muted.opacity(0.42), lineWidth: 1)
            }
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.45), value: status)
        .onAppear { startBreathing(if: status) }
        .onChange(of: status) { _, new in
            if new == "in_progress" {
                startBreathing(if: new)
            } else {
                breathing = false
            }
        }
    }

    private func startBreathing(if status: String) {
        guard !reduceMotion, status == "in_progress", !breathing else { return }
        withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) {
            breathing = true
        }
    }
}

/// One rail segment between adjacent step nodes; the rail as a whole is
/// the progress bar: done = success, active = primary, upcoming = dashed.
private struct PlanRailLine: View {
    let status: String

    var body: some View {
        switch status {
        case "done":
            Capsule().fill(Theme.success.opacity(0.55))
        case "in_progress":
            Capsule().fill(Theme.primary.opacity(0.55))
        default:
            Canvas { ctx, size in
                var path = Path()
                path.move(to: CGPoint(x: size.width / 2, y: 0))
                path.addLine(to: CGPoint(x: size.width / 2, y: size.height))
                ctx.stroke(
                    path, with: .color(Theme.bg3),
                    style: StrokeStyle(lineWidth: 1.5, dash: [2, 3]),
                )
            }
        }
    }
}

/// Ticking "time on this step" readout — the strongest "not stuck" signal.
private struct PlanElapsedText: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            Text(formatElapsedTime(max(0, context.date.timeIntervalSince(since))))
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
                .monospacedDigit()
        }
    }
}
