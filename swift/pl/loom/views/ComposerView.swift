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

/// The plan sits above the writing surface. Settings are secondary to the editor,
/// with distinct send, queue, and stop actions on the trailing edge.
/// Return sends, ⇧Return inserts a newline (⌘Return also sends). While
/// a turn is busy the prompt is steered into the session queue by the
/// server. The input text lives in SessionStore.composerDraft so an
/// unfinished message survives switching to another session and back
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
    @State private var approvalConfirmationID: UUID?
    @State private var sendHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(spacing: 8) {
            if let error = store.lastError {
                feedbackCard(message: error)
            }

            if !store.notices.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                    Text(store.notices.joined(separator: " · "))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { store.dismissNotices() } label: {
                        Image(systemName: "xmark")
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("关闭提示")
                    .accessibilityLabel("关闭提示")
                }
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
                .padding(.horizontal, 4)
            }

            if let plan = store.plan, !plan.items.isEmpty {
                PlanPanel(plan: plan, isActive: editorActive)
                    .id(store.planIdentity)
            }

            VStack(spacing: 0) {
                if !store.pendingPrompts.isEmpty {
                    steerQueue
                        .clipShape(.rect(topLeadingRadius: Theme.radiusXl, topTrailingRadius: Theme.radiusXl))
                }

                // Textarea (composer.css .composer textarea): a
                // hand-rolled NSTextView — caret, placeholder, and typed
                // text share one coordinate space (the TextEditor's
                // overlay placeholder was hand-aligned and the default
                // caret sliced through its first glyph). Bare Return
                // submits, ⇧Return inserts a newline, ⌘Return submits
                // too — see ComposerNSTextView.keyDown.
                ComposerTextView(
                    text: $store.composerDraft,
                    fontSize: inputFontSize,
                    placeholder: placeholder,
                    focusRequest: focusToken,
                    isActive: editorActive,
                    onFocusChange: { editorFocused = $0 },
                    onSubmit: send,
                    onStop: stop,
                )
                // The REAL clamp lives in the scroll view's
                // intrinsicContentSize (a platform view's frame follows
                // its sizeThatFits result, not this slot); this frame
                // only keeps the SwiftUI-side layout in agreement.
                .frame(minHeight: ComposerScrollView.minHeight, maxHeight: ComposerScrollView.maxHeight)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 13)
                .padding(.top, 10)
                .padding(.bottom, 9)
                .accessibilityLabel(LoomCopy.messageInput)
                .accessibilityHint(store.isBusy ? "回车加入队列，Shift 加回车换行" : "回车发送，Shift 加回车换行")

                controlBar
            }
            .background(Theme.bg2, in: .rect(cornerRadius: Theme.radiusXl))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.radiusXl)
                    .strokeBorder(
                        editorFocused ? Theme.primaryText.opacity(contrast == .increased ? 1 : 0.6) : Theme.line,
                        lineWidth: editorFocused && contrast == .increased ? 2 : 1,
                    )
                    .allowsHitTesting(false)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: editorFocused)
            if editorActive, store.changingApprovalMode || (!store.acceptsPrompt && store.state != .cancelling) {
                composerStatus
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .conversationColumn(gutter: gutter)
        .padding(.top, 10)
        .padding(.bottom, 9)
        .background(Theme.bg0)
        .onAppear {
            if editorActive {
                focusToken += 1
            }
        }
        .onChange(of: editorActive) { _, active in
            if !active {
                editorFocused = false
                stopSelection = nil
                dismissApprovalConfirmation()
            }
        }
        .onDisappear { dismissApprovalConfirmation() }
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

    // MARK: Composer controls

    private var controlBar: some View {
        HStack(spacing: 6) {
            modelPicker
            // Keep the mode readable even when a long model name needs to truncate.
            approvalPicker.fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 4)

            HStack(spacing: 6) {
                if store.isBusy || store.requestingStop || store.canStopAndClearQueue {
                    stopButton
                }
                submitButton
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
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
                HStack(spacing: 10) {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.system(size: Theme.textSm, weight: .semibold))
                        .foregroundStyle(Theme.primary)
                        .frame(width: 16)

                    Text("待发送 · \(store.pendingPrompts.count) 条")
                        .font(.system(size: Theme.textXs, weight: .semibold))
                        .foregroundStyle(Theme.muted)
                        .fixedSize()

                    if steerQueueExpanded {
                        Spacer(minLength: 0)
                    } else {
                        Text(steerPreview)
                            .font(.system(size: Theme.textSm))
                            .foregroundStyle(Theme.fg)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.muted)
                        .rotationEffect(.degrees(steerQueueExpanded ? 180 : 0))
                }
                .padding(.horizontal, 16)
                .frame(height: 42)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(steerQueueExpanded ? "收起待发送消息" : "展开待发送消息")
            .accessibilityLabel("待发送消息 \(store.pendingPrompts.count) 条")
            .accessibilityValue(steerQueueExpanded ? LoomCopy.expanded : "\(LoomCopy.collapsed)。\(steerPreview)")
            .accessibilityHint(steerQueueExpanded ? "收起待发送消息" : "查看或撤回待发送消息")

            if steerQueueExpanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(store.pendingPrompts.enumerated()), id: \.element.id) { index, prompt in
                            queuedPromptRow(prompt, position: index + 1)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .frame(height: min(CGFloat(store.pendingPrompts.count) * 56, 168))
                .padding(.bottom, 6)
            }

            Hairline(axis: .horizontal)
        }
        .background(Theme.bg1.opacity(0.6))
    }

    private func queuedPromptRow(_ prompt: QueuedPrompt, position: Int) -> some View {
        let withdrawing = store.withdrawingPrompts.contains(prompt.id)
        return HStack(alignment: .top, spacing: 10) {
            Text("\(position)")
                .font(.system(size: Theme.textXs, design: .monospaced))
                .foregroundStyle(Theme.muted)
                .frame(width: 16, alignment: .leading)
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
            GhostButton(size: Theme.textXs, hoverColor: Theme.errorText, minHeight: 26) {
                guard editorActive else { return }
                Task { await store.withdrawQueuedPrompt(prompt) }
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

    private func feedbackCard(message: String) -> some View {
        let summary = message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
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
                    .lineLimit(2)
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
            .frame(maxWidth: .infinity, alignment: .leading)
            GhostButton(size: 10, minWidth: 22, minHeight: 22, action: store.dismissError) {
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
        return GhostButton(size: 11, hoverColor: Theme.errorText, hoverBackground: Theme.bg3, minWidth: 28, minHeight: 30) {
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
            HStack(spacing: 5) {
                Group {
                    if store.sendingPrompt {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: queues ? "arrow.turn.down.right" : "arrow.up")
                            .font(.system(size: queues ? 11 : 14, weight: .semibold))
                    }
                }
                .frame(width: 14, height: 14)
                if queues {
                    Text("加入队列")
                        .font(.system(size: Theme.textSm, weight: .semibold))
                }
            }
            .fixedSize()
            .padding(.horizontal, queues ? 11 : 0)
            .frame(minWidth: 34, minHeight: 34)
            .foregroundStyle(canSend ? Theme.onAccent : Theme.muted)
            .background(canSend ? (sendHovered ? Theme.primaryHover : Theme.primary) : Theme.bg3, in: Capsule())
            .contentShape(Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(sendFocused ? Theme.primaryText : .clear, lineWidth: 2)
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
        .help(queues ? "加入队列（↩）· 换行（⇧↩）" : "发送消息（↩）· 换行（⇧↩）")
        .accessibilityLabel(store.sendingPrompt ? "正在发送消息" : queues ? "将消息加入队列" : "发送消息")
    }

    private var composerStatus: some View {
        Group {
            if store.changingApprovalMode {
                Text(LoomCopy.updatingApprovalMode)
            } else if store.hasLoaded {
                Text("暂时无法发送，草稿已保留。")
            } else {
                Text("正在准备会话…")
            }
        }
        .font(.system(size: Theme.textXs))
        .foregroundStyle(Theme.hint)
    }

    // MARK: Pickers (.picker-btn)

    private var currentModelRef: String {
        currentModelReference(
            provider: store.providerName, model: store.modelName,
            defaultRef: store.defaultModelRef,
        )
    }

    private var modelPicker: some View {
        let ref = currentModelRef
        // A bare session model may itself contain a slash (e.g. a routed model).
        let name = store.modelName.isEmpty
            ? ref.split(separator: "/", maxSplits: 1).last.map(String.init) ?? ""
            : store.modelName
        let effort = store.reasoningOverride ?? "default"
        let effortLabel = LoomCopy.reasoningEffort(effort)
        let hasNamesake = models.contains { $0.name == name && ref != "\($0.provider)/\($0.name)" }
        let label = if name.isEmpty {
            models.isEmpty ? "推理设置" : "选择模型"
        } else {
            hasNamesake ? ref : name
        }
        let modelDefault = store.effectiveReasoningEffort.map(LoomCopy.reasoningEffort)
        let shownEffort = if effort == "default", let modelDefault {
            "默认（\(modelDefault)）"
        } else {
            effortLabel
        }
        let detail = ref.isEmpty ? "推理强度：\(shownEffort)" : "\(ref) · 推理强度：\(shownEffort)"
        return PickerCapsule(
            title: "模型与推理",
            icon: "square.3.layers.3d",
            label: label,
            badge: effort == "default" ? nil : "推理：\(effortLabel)",
            spokenValue: detail,
            popoverWidth: 344,
            help: detail,
        ) { close in
            VStack(alignment: .leading, spacing: 8) {
                if !ref.isEmpty || !models.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        pickerHeading("模型")
                        if !ref.isEmpty {
                            Text(ref)
                                .font(.system(size: Theme.textSm))
                                .foregroundStyle(Theme.fg)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.horizontal, 8)
                }
                if !models.isEmpty {
                    modelOptions(current: ref, close: close)
                    Hairline(axis: .horizontal)
                        .padding(.horizontal, 8)
                }
                reasoningOptions(current: effort, close: close)
            }
            .padding(.vertical, 4)
        }
    }

    private func modelOptions(current: String, close: @escaping () -> Void) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(models, id: \.self) { model in
                    let ref = "\(model.provider)/\(model.name)"
                    PickerMenuItem(
                        title: "\(model.provider) / \(model.name)",
                        detail: model.contextWindow.map { formatTokenCount(Int64($0)) },
                        isCurrent: ref == current,
                    ) {
                        close()
                        Task { await store.pickModel(ref) }
                    }
                }
            }
        }
        .frame(maxHeight: 220)
    }

    private func reasoningOptions(current: String, close: @escaping () -> Void) -> some View {
        let selection = Binding(get: { current }, set: { option in
            guard option != current else { return }
            close()
            Task { await store.pickReasoning(option) }
        })
        return VStack(alignment: .leading, spacing: 6) {
            pickerHeading("推理强度")
                .accessibilityHidden(true)
            Picker("推理强度", selection: selection) {
                if !ReasoningOption.values.contains(current) {
                    Text(LoomCopy.reasoningEffort(current)).tag(current)
                }
                ForEach(ReasoningOption.values, id: \.self) { option in
                    Text(LoomCopy.reasoningEffort(option)).tag(option)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            let hint = if current == "default", let effective = store.effectiveReasoningEffort {
                "跟随模型配置，当前为「\(LoomCopy.reasoningEffort(effective))」。"
            } else {
                ReasoningOption.hint(for: current)
            }
            Text(hint)
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.hint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8)
    }

    private func pickerHeading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: Theme.textXs, weight: .semibold))
            .foregroundStyle(Theme.muted)
    }

    private var approvalPicker: some View {
        let status = store.approvalModeStatus
        let mode = status?.mode
        let generation = store.approvalModeGeneration
        let unavailable = store.approvalModeLoadError != nil || store.connection == .drained
        let label = mode?.label ?? (unavailable ? "审批不可用" : "正在加载审批…")
        return PickerCapsule(
            title: "审批模式",
            icon: mode?.icon ?? "shield",
            label: label,
            isWarn: mode == .fullAccess,
            popoverWidth: 320,
            help: "审批模式：\(label)（仅限此会话）",
        ) { close in
            if store.changingApprovalMode {
                approvalPickerNotice(LoomCopy.updatingApprovalMode)
            } else if let error = store.approvalModeLoadError {
                approvalPickerNotice("无法加载审批模式：\(error)")
                PickerMenuItem(title: "重试", isCurrent: false) { store.reloadApprovalMode() }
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
        store.isBusy ? "输入后续消息…" : "输入消息…"
    }

    private var editorActive: Bool {
        isActive && isEnabled
    }

    private var canSend: Bool {
        editorActive && store.canSendDraft
    }

    private var windowShortcutsEnabled: Bool {
        editorActive && !editorFocused && stopSelection == nil && ConfirmCenter.shared.current == nil
    }

    private var canHandleComposerAction: Bool {
        guard editorActive, ConfirmCenter.shared.current == nil else { return false }
        let editor = NSApp.keyWindow?.firstResponder as? ComposerNSTextView
        return editor?.hasMarkedText() != true
    }

    private func send() -> Bool {
        guard canHandleComposerAction, stopSelection == nil else { return false }
        return store.sendComposerDraft() != nil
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

private enum ReasoningOption {
    static let values = ["default", "auto", "off", "low", "medium", "high"]

    static func hint(for value: String) -> String {
        switch value {
        case "default": "跟随模型设置。自动模式在规划时使用高强度，执行时使用低强度。"
        case "auto": "规划时使用高强度，执行时使用低强度。"
        default: "从下一轮开始使用所选强度。"
        }
    }
}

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
        case .autoReview: "符合条件的调用由模型审批。MCP 工具需要在设置中单独允许自动审批。"
        case .fullAccess: "此会话运行工具时不受沙箱隔离，也不会请求审批。"
        }
    }
}

// MARK: - Composer settings popovers

/// Quiet until hovered or open; a permission warning stays visible in either state.
private struct PickerCapsule<Content: View>: View {
    let title: String
    let icon: String
    let label: String
    var badge: String?
    var spokenValue: String?
    var isWarn = false
    var popoverWidth: CGFloat
    var help: String
    @ViewBuilder var content: (_ close: @escaping () -> Void) -> Content

    @Environment(\.isEnabled) private var isEnabled
    @State private var open = false
    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        Button {
            open.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: Theme.textXs, weight: .medium))
                    .fixedSize()
                Text(label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let badge {
                    Text(badge)
                        .font(.system(size: Theme.textXs, weight: .medium))
                        .lineLimit(1)
                        .foregroundStyle(Theme.primaryText)
                        .layoutPriority(1)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(isWarn ? Theme.warningText : Theme.muted)
                    .fixedSize()
            }
            .font(.system(size: Theme.textSm, weight: .medium))
            .foregroundStyle(isWarn ? Theme.warningText : Theme.fg)
            .padding(.horizontal, 8)
            .frame(minHeight: 30)
            .background(
                isWarn ? Theme.bg1 : (hovered || open ? Theme.bg3 : .clear),
                in: .rect(cornerRadius: Theme.radiusMd),
            )
            .overlay {
                RoundedRectangle(cornerRadius: Theme.radiusMd)
                    .strokeBorder(outline, lineWidth: focused ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { hovered = $0 }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled {
                open = false
            }
        }
        .help(help)
        .accessibilityLabel(title)
        .accessibilityValue(spokenValue ?? label)
        .popover(isPresented: $open, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 2) {
                content { open = false }
            }
            .padding(6)
            .frame(width: popoverWidth, alignment: .leading)
            .background(Theme.bg1)
            .presentationCompactAdaptation(.popover)
        }
    }

    private var outline: Color {
        if open || focused {
            return Theme.primaryText
        }
        return isWarn ? Theme.warningText.opacity(hovered ? 0.65 : 0.4) : .clear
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
    @State private var hovered = false

    var body: some View {
        Button(role: role, action: action) {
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
                        .foregroundStyle(Theme.primary)
                        .opacity(isCurrent ? 1 : 0)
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
            .background(
                hovered && isEnabled ? Theme.bg2 : Color.clear,
                in: RoundedRectangle(cornerRadius: Theme.radiusSm),
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(help ?? "")
    }

    private var titleColor: Color {
        if !isEnabled {
            return Theme.muted
        }
        if role == .destructive {
            return Theme.errorText
        }
        return isCurrent ? Theme.primary : Theme.fg
    }
}

// MARK: - Plan panel

/// A one-line progress summary above the composer. Expand it to inspect the plan
/// and step timings. A completed plan retires only when it isn't being inspected.
struct PlanPanel: View {
    let plan: PlanPayload
    let isActive: Bool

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

    private var allDone: Bool {
        doneCount == items.count
    }

    /// The wire status renamed todo/done → pending/completed; pre-rename
    /// sessions replay the legacy names, so accept both, mapping onto the
    /// panel's internal rendering vocabulary (done/in_progress/todo).
    private static func renderStatus(_ status: String) -> String {
        switch status {
        case "completed", "done": "done"
        case "in_progress": "in_progress"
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
            if isExpanded, let currentIndex {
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

    /// Two jobs, two texts: collapsed = "now playing" (current step),
    /// expanded = summary (plan title) — the current step then lives ONLY
    /// in the highlighted list row, never duplicated in the header.
    private var headerText: String {
        if expanded {
            let title = plan.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return title.isEmpty ? "执行计划" : title
        }
        if allDone {
            return "已完成全部 \(items.count) 步"
        }
        if let currentIndex {
            return items[currentIndex].goal
        }
        return items.first { Self.renderStatus($0.status) != "done" }?.goal ?? "执行计划"
    }

    private var headerTint: Color {
        if expanded {
            return Theme.fg
        }
        if allDone {
            return Theme.successText
        }
        return currentIndex == nil ? Theme.muted : Theme.fg
    }

    private var headerRow: some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { expanded.toggle() }
        } label: {
            HStack(spacing: 10) {
                PlanStepNode(status: allDone ? "done" : currentIndex != nil ? "in_progress" : "todo")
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
        .help(headerText)
        .accessibilityLabel("\(headerText)，共 \(items.count) 步，已完成 \(doneCount) 步")
        .accessibilityValue(expanded ? LoomCopy.expanded : LoomCopy.collapsed)
        .accessibilityHint(expanded ? "收起执行计划" : "展开执行计划")
    }

    // MARK: Expanded timeline (rail = progress bar)

    private var itemRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(spacing: 10) {
                    PlanStepNode(status: Self.renderStatus(item.status), base: Theme.bg1)
                        .frame(width: 16, height: 16)
                        .frame(width: 18)
                    Text(item.goal)
                        .font(.system(
                            size: Theme.textSm,
                            weight: item.status == "in_progress" ? .medium : .regular,
                        ))
                        .foregroundStyle(item.status == "in_progress" ? Theme.fg : Theme.muted)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if item.status == "in_progress" {
                        PlanElapsedText(since: currentSince)
                    }
                }
                .frame(height: 24)
                .background(
                    flashedStep == index ? Theme.primary.opacity(0.12) : Color.clear,
                    in: RoundedRectangle(cornerRadius: Theme.radiusSm),
                )
                .background(alignment: .topLeading) {
                    // Continuous center-to-center segment (rows are
                    // contiguous 24pt, so node centers are 24 apart); each
                    // node's opaque base occludes the rail where they meet.
                    if index < items.count - 1 {
                        PlanRailLine(status: Self.renderStatus(item.status))
                            .frame(width: 2, height: 24)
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
        if items.count > 6 {
            ScrollViewReader { proxy in
                ScrollView { itemRows }
                    .frame(maxHeight: 168) // ~7 rows
                    .onAppear {
                        if let currentIndex {
                            proxy.scrollTo(currentIndex, anchor: .center)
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
                    .foregroundStyle(Theme.onAccent)
                    .transition(.scale(scale: 0.2).combined(with: .opacity))
            case "in_progress":
                Circle().strokeBorder(Theme.primary.opacity(0.7), lineWidth: 1.5)
                Circle()
                    .fill(Theme.primary)
                    .frame(width: 6, height: 6)
                    .scaleEffect(reduceMotion ? 1 : (breathing ? 1.25 : 0.8))
                    .opacity(reduceMotion ? 1 : (breathing ? 1 : 0.55))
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
