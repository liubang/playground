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

/// Message composer, after the WebUI's composer.css: the plan panel
/// pinned above, then a bg1 composer box (radius 12) holding the
/// textarea, and a quiet bottom bar without a divider, with the
/// model/reasoning/approval picker capsules on the left, and on the
/// right a quiet context gauge, a secondary Stop button during a turn,
/// and a labeled Send/Queue primary action.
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
    /// The ctx-gauge's instant hover card (system tooltips lag 1–2s,
    /// which reads as "no hover feedback at all").
    @State private var gaugeCardShown = false
    @State private var gaugeHoverTask: Task<Void, Never>?
    @State private var steerQueueExpanded = false
    @State private var stopSelection: StopSelection?
    @State private var approvalConfirmationID: UUID?
    @State private var sendHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                    .help("Dismiss notices")
                    .accessibilityLabel("Dismiss notices")
                }
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
                .padding(.horizontal, 4)
            }

            if let plan = store.plan, !plan.items.isEmpty {
                PlanPanel(plan: plan)
                    .id(store.planIdentity)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 4)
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
                .padding(.horizontal, 15)
                .padding(.vertical, 4)
                .padding(.top, 6)
                .accessibilityLabel("Message")
                .accessibilityHint(store.isBusy
                    ? "Return to queue a follow-up, Shift-Return for a new line"
                    : "Return to send, Shift-Return for a new line")

                Hairline(axis: .horizontal)
                    .padding(.horizontal, 12)
                controlBar
            }
            .background(Theme.bg1, in: RoundedRectangle(cornerRadius: Theme.radiusXl))
            // Keep the hover card unclipped and out of the bar's layout.
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radiusXl)
                    .strokeBorder(editorFocused ? Theme.primary.opacity(0.65) : Theme.line, lineWidth: 1)
                    .allowsHitTesting(false),
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radiusXl + 1.5)
                    .strokeBorder(Theme.primary.opacity(editorFocused ? 0.12 : 0), lineWidth: 3)
                    .padding(-1.5)
                    .allowsHitTesting(false),
            )
            .shadow(
                color: editorFocused ? Theme.primary.opacity(0.08) : .clear,
                radius: editorFocused ? 10 : 0,
            )
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: editorFocused)
            if editorActive {
                keyboardHint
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
                gaugeHoverTask?.cancel()
                gaugeCardShown = false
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
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                modelPicker
                // Compress the model name first; keep the approval mode legible longest.
                reasoningPicker.layoutPriority(1)
                approvalPicker.layoutPriority(2)
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                if let fraction = store.occupancyFraction {
                    contextGauge(fraction: fraction)
                }
                if store.isBusy || store.requestingStop || store.canStopAndClearQueue {
                    stopButton
                }
                submitButton
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func contextGauge(fraction: Double) -> some View {
        CtxGauge(fraction: fraction, hotThreshold: store.compactTriggerRatio)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Context occupancy")
            .accessibilityValue(gaugeFacts.joined(separator: ". "))
            .overlay(alignment: .topTrailing) {
                if gaugeCardShown {
                    GaugeDetailCard(facts: gaugeFacts)
                        .alignmentGuide(.top) { $0[.bottom] + 12 }
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: gaugeCardShown)
            .onHover { inside in
                // Debounce in both directions so passing over the gauge doesn't flash the card.
                gaugeHoverTask?.cancel()
                gaugeHoverTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(inside ? 150 : 200))
                    guard !Task.isCancelled else { return }
                    gaugeCardShown = inside
                }
            }
            .onDisappear {
                gaugeHoverTask?.cancel()
                gaugeHoverTask = nil
                gaugeCardShown = false
            }
            .zIndex(1)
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

                    Text("Queued · \(store.pendingPrompts.count)")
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
            .help(steerQueueExpanded ? "Hide queued messages" : "Show and manage queued messages")
            .accessibilityLabel("Queued messages: \(store.pendingPrompts.count)")
            .accessibilityValue(steerQueueExpanded ? "Expanded" : "Collapsed. \(steerPreview)")
            .accessibilityHint(steerQueueExpanded ? "Collapse queue" : "Show queued messages and withdrawal controls")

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
        .background(Theme.bg2.opacity(0.35))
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
                Text(prompt.waitsForNextTurn ? "A later turn" : "Next model step or a later turn")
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
                    Text("Withdraw")
                }
                .padding(.horizontal, 5)
            }
            .disabled(!editorActive || !store.canWithdraw(prompt))
            .help("Remove this message before it is sent")
            .accessibilityLabel(withdrawing ? "Withdrawing queued message \(position)" : "Withdraw queued message \(position)")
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
                DisclosureGroup("Error details") {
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
            .help("Dismiss error")
            .accessibilityLabel("Dismiss error")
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
            store.canStopTurn ? "Stop options" : "Queue options"
        } else {
            stopping ? "Stopping the current turn" : "Stop the current turn"
        }
        return GhostButton(size: 11, hoverColor: Theme.errorText, minWidth: 28, minHeight: 30) {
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
        .help(stopping && !showsOptions ? "\(title)…" : "\(title) (⎋)")
        .accessibilityLabel(title)
        .popover(item: $stopSelection, arrowEdge: .top) { selection in
            stopOptions(for: selection)
        }
    }

    private func stopOptions(for selection: StopSelection) -> some View {
        let active = store.canStopTurn
        return VStack(alignment: .leading, spacing: 4) {
            Text(active ? "Stop this turn?" : "Pending messages")
                .font(.system(size: Theme.textSm, weight: .semibold))
                .foregroundStyle(Theme.fg)
                .padding(.horizontal, 8)
                .padding(.top, 4)
            if active {
                PickerMenuItem(
                    title: "Stop current turn",
                    desc: "Keep the queue. A follow-up may start another turn.",
                    isCurrent: false,
                ) { performStop(selection, clearQueue: false) }
            }
            PickerMenuItem(
                title: active ? "Stop and clear queue" : "Clear queue",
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
            return "This server does not support clearing the queue."
        }
        if store.sendingPrompt {
            return "Wait for the message being sent, then clear the queue."
        }
        if !store.needsStopChoice {
            return "No queued messages remain."
        }
        return "Discard only messages still waiting to be sent. This does not undo work already done."
    }

    private func performStop(_ selection: StopSelection, clearQueue: Bool) {
        stopSelection = nil
        Task { await store.stopTurn(expectedTurnId: selection.turnId, clearQueue: clearQueue) }
    }

    private var submitButton: some View {
        Button { _ = send() } label: {
            HStack(spacing: 5) {
                if store.sendingPrompt {
                    ProgressView().controlSize(.mini)
                        .frame(width: 12, height: 12)
                } else {
                    Image(systemName: store.isBusy ? "arrow.turn.down.right" : "arrow.up")
                        .font(.system(size: 11, weight: .semibold))
                }
                Text(store.sendingPrompt ? "Sending…" : store.isBusy ? "Queue" : "Send")
                    .font(.system(size: Theme.textSm, weight: .semibold))
            }
            .fixedSize()
            .padding(.horizontal, 10)
            .frame(minWidth: 66, minHeight: 30)
            .foregroundStyle(canSend ? Theme.onAccent : Theme.muted)
            .background(canSend ? (sendHovered ? Theme.primaryHover : Theme.primary) : Theme.bg2,
                        in: .rect(cornerRadius: Theme.radiusMd))
            .contentShape(Rectangle())
            .overlay {
                RoundedRectangle(cornerRadius: Theme.radiusMd)
                    .strokeBorder(sendFocused ? Theme.primaryText : .clear, lineWidth: 2)
                    .padding(-2)
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .focused($sendFocused)
        .onHover { sendHovered = $0 }
        .disabled(!canSend)
        // When the editor is focused it handles the shortcuts itself, including IME preedit.
        .keyboardShortcut(windowShortcutsEnabled ? KeyboardShortcut(.return, modifiers: .command) : nil)
        .help(store.isBusy ? "Queue a follow-up (Return)" : "Send message (Return)")
        .accessibilityLabel(store.sendingPrompt ? "Sending message" : store.isBusy ? "Queue follow-up" : "Send message")
    }

    private var keyboardHint: some View {
        HStack(spacing: 4) {
            if store.changingApprovalMode {
                Text("Updating approval mode…")
            } else if store.acceptsPrompt {
                Text(store.isBusy ? "↵ Queue follow-up" : "↵ Send")
                Text("·")
                Text("⇧↵ New line")
            } else if store.state == .cancelling {
                Text("Stopping the current turn…")
            } else if store.hasLoaded {
                Text("Sending is unavailable. Your draft is kept.")
            } else {
                Text("Getting this session ready…")
            }
        }
        .font(.system(size: Theme.textXs))
        .foregroundStyle(Theme.muted)
        .accessibilityHidden(true)
    }

    // MARK: Pickers (.picker-btn)

    private var currentModelRef: String {
        currentModelReference(
            provider: store.providerName, model: store.modelName,
            defaultRef: store.defaultModelRef,
        )
    }

    @ViewBuilder private var modelPicker: some View {
        if !models.isEmpty {
            PickerCapsule(
                title: "Model",
                icon: "square.3.layers.3d",
                label: currentModelRef.isEmpty ? "Select model" : currentModelRef,
                help: currentModelRef.isEmpty ? "Switch model" : "Switch model (current: \(currentModelRef))",
            ) { close in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(models, id: \.self) { model in
                            let ref = "\(model.provider)/\(model.name)"
                            PickerMenuItem(
                                // Always qualify with the provider: a bare name hides
                                // ownership, and conditional qualification flips form
                                // whenever a duplicate name appears or disappears.
                                title: "\(model.provider) / \(model.name)",
                                detail: model.contextWindow.map { formatContextWindow($0) },
                                isCurrent: ref == currentModelRef,
                            ) {
                                close()
                                Task { await store.pickModel(ref) }
                            }
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
    }

    private var reasoningPicker: some View {
        let effort = store.reasoningEffort.capitalized
        return PickerCapsule(
            title: "Reasoning effort",
            icon: "lightbulb",
            label: effort,
            labelPrefix: "Reasoning",
            isOn: store.reasoningEffort != "default",
            help: "Reasoning: \(effort)",
        ) { close in
            ForEach(ReasoningOption.all, id: \.value) { option in
                PickerMenuItem(
                    title: option.label,
                    isCurrent: store.reasoningEffort == option.value,
                ) {
                    close()
                    Task { await store.pickReasoning(option.value) }
                }
            }
        }
    }

    private var approvalPicker: some View {
        let status = store.approvalModeStatus
        let mode = status?.mode
        let generation = store.approvalModeGeneration
        let unavailable = store.approvalModeLoadError != nil || store.connection == .drained
        let label = mode?.label ?? (unavailable ? "Unavailable" : "Loading…")
        return PickerCapsule(
            title: "Approval mode",
            icon: mode?.icon ?? "shield",
            label: label,
            labelPrefix: "Approval",
            isWarn: mode == .fullAccess,
            maxPopoverWidth: 320,
            help: "Approval: \(label) (applies to this session only)",
        ) { close in
            if store.changingApprovalMode {
                approvalPickerNotice("Updating approval mode…")
            } else if let error = store.approvalModeLoadError {
                approvalPickerNotice("Couldn’t load approval mode. \(error)")
                PickerMenuItem(title: "Retry", isCurrent: false) { store.reloadApprovalMode() }
            } else if store.isBusy {
                approvalPickerNotice("Wait for the current turn to finish before changing approval mode.")
            }
            ForEach(SessionApprovalMode.allCases, id: \.self) { option in
                let disallowed = option == .fullAccess && status?.fullAccessAllowed == false
                PickerMenuItem(
                    title: option.label,
                    desc: disallowed ? "Full access is disabled by the server’s sandbox policy." : option.hint,
                    isCurrent: mode == option,
                    help: option.rawValue,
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
            title: "Enable full access for this session?",
            message: "Loom can run tools without sandbox isolation or approval prompts. Tools may use your account’s permissions to access files and services outside the workspace. This does not affect other sessions.",
            confirmTitle: "Enable Full Access",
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
        store.isBusy ? "Add a follow-up…" : "Message Loom…"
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

    private func formatContextWindow(_ value: Int) -> String {
        formatTokenCount(Int64(value))
    }

    /// The gauge hover card's facts: occupancy, then the one fact
    /// that drives decisions — when compaction hits. (Compact target
    /// and nominal window are server internals; a four-row card was
    /// taller than the composer is deep and read as clutter.)
    private var gaugeFacts: [String] {
        guard let occupancy = store.occupancy,
              let effective = store.contextWindow, effective > 0
        else { return ["Context occupancy"] }
        let pct = Int((Double(occupancy) / Double(effective)) * 100)
        var facts = [
            "Context \(formatTokenCount(occupancy)) / \(formatTokenCount(Int64(effective))) (\(pct)%)",
        ]
        if let trigger = store.window?.compactTrigger, trigger > 0 {
            facts.append("Compacts at ~\(formatTokenCount(Int64(trigger)))")
        }
        return facts
    }
}

// MARK: - Picker options

private struct ReasoningOption {
    let value: String
    let label: String

    static let all = [
        ReasoningOption(value: "default", label: "Default (follow model)"),
        ReasoningOption(value: "auto", label: "Auto (plan high, act low)"),
        ReasoningOption(value: "off", label: "Off"),
        ReasoningOption(value: "low", label: "Low"),
        ReasoningOption(value: "medium", label: "Medium"),
        ReasoningOption(value: "high", label: "High"),
    ]
}

private extension SessionApprovalMode {
    var label: String {
        switch self {
        case .requestApproval: "Request Approval"
        case .autoReview: "Auto Review"
        case .fullAccess: "Full Access"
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
        case .requestApproval: "Ask you when a tool needs approval."
        case .autoReview: "Let a review model decide eligible requests. MCP tools need explicit opt-in in Settings."
        case .fullAccess: "Run without sandbox isolation or approval prompts in this session."
        }
    }
}

// MARK: - Picker capsule (.picker-btn) + popover menu (.menu)

/// Composer setting button with a popover that closes when an option is selected.
private struct PickerCapsule<Content: View>: View {
    let title: String
    let icon: String
    let label: String
    var labelPrefix: String?
    var isOn = false
    var isWarn = false
    var maxPopoverWidth: CGFloat?
    var help: String
    @ViewBuilder var content: (_ close: @escaping () -> Void) -> Content

    @State private var open = false
    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        Button {
            open.toggle()
        } label: {
            HStack(spacing: 5) {
                settingLabel
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(Theme.hint)
                    .fixedSize()
            }
            .font(.system(size: Theme.textSm, weight: .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(
                isWarn ? Theme.warning.opacity(hovered ? 0.2 : 0.12) : hovered ? Theme.bg3 : Theme.bg2,
                in: RoundedRectangle(cornerRadius: Theme.radiusSm),
            )
            .overlay {
                RoundedRectangle(cornerRadius: Theme.radiusSm)
                    .strokeBorder(open || focused ? Theme.primaryText : .clear)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { hovered = $0 }
        .help(help)
        .accessibilityLabel(title)
        .accessibilityValue(label)
        .popover(isPresented: $open, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 2) {
                content { open = false }
            }
            .padding(6)
            .frame(minWidth: 220, maxWidth: maxPopoverWidth, alignment: .leading)
            .background(Theme.bg1)
            .presentationCompactAdaptation(.popover)
        }
    }

    @ViewBuilder private var settingLabel: some View {
        if let labelPrefix {
            let qualifiedLabel = "\(labelPrefix): \(label)"
            // Preserve the setting name at smaller widths by dropping the icon first.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) {
                    settingIcon
                    Text(qualifiedLabel)
                }
                Text(qualifiedLabel)
                compactLabel
            }
            .lineLimit(1)
        } else {
            compactLabel
        }
    }

    private var compactLabel: some View {
        HStack(spacing: 5) {
            settingIcon
            Text(label)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var settingIcon: some View {
        Image(systemName: icon)
            .font(.system(size: Theme.textXs, weight: .medium))
            .fixedSize()
    }

    private var foreground: Color {
        if isWarn {
            return Theme.warningText
        }
        if isOn {
            return Theme.primaryText
        }
        return Theme.fg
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

/// A live progress rail rather than a todo card. The header has two jobs:
/// collapsed it is the "now playing" line — breathing node + current step
/// + its ticking elapsed time + n/N, no card chrome; expanded it switches
/// to the plan title and the timeline unfolds beneath, its left rail
/// doubling as the progress bar (done segments solid, the active segment
/// primary, upcoming dashed) with each node occluding the rail via an
/// opaque base. The current step lives in exactly one place per state;
/// a brief row flash guides the eye to it on unfold. The first appearance
/// shows the whole plan and folds into the rail after a few seconds;
/// completed plans linger briefly, then retire.
struct PlanPanel: View {
    let plan: PlanPayload

    @State private var expanded = true
    @State private var retiring = false
    @State private var retired = false
    @State private var hovered = false
    @State private var retirementTask: Task<Void, Never>?
    @State private var autoCollapseTask: Task<Void, Never>?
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
                // Chrome follows intent: none in the steady state (a soft
                // hover wash only), a stitched card while inspecting.
                .background {
                    if expanded {
                        RoundedRectangle(cornerRadius: Theme.radiusLg).fill(Theme.bg1)
                    } else if hovered {
                        RoundedRectangle(cornerRadius: Theme.radiusMd).fill(Theme.bg2.opacity(0.35))
                    }
                }
                .overlay {
                    if expanded {
                        RoundedRectangle(cornerRadius: Theme.radiusLg)
                            .strokeBorder(Theme.lineSoft, lineWidth: 1)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: expanded ? Theme.radiusLg : Theme.radiusMd))
                .opacity(retiring ? 0 : 1)
                .offset(y: retiring && !reduceMotion ? 3 : 0)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: retiring)
            }
        }
        .onAppear {
            if allDone {
                expanded = false
                finishedAt = Date()
            }
            scheduleAutoCollapse()
            updateRetirement()
        }
        .onChange(of: allDone) { _, done in
            if done {
                finishedAt = Date()
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { expanded = false }
            }
            updateRetirement()
        }
        .onChange(of: currentIndex) { _, _ in currentSince = Date() }
        .onChange(of: expanded) { _, isExpanded in
            autoCollapseTask?.cancel()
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
            autoCollapseTask?.cancel()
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
            return title.isEmpty ? "Plan" : title
        }
        if allDone {
            return "All done · \(items.count) steps"
        }
        if let currentIndex {
            return items[currentIndex].goal
        }
        return items.first?.goal ?? "Plan"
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
                if !expanded, currentIndex != nil, !allDone {
                    PlanElapsedText(since: currentSince)
                }
                if !expanded, allDone, let finishedAt {
                    Text("Total \(mazeFormatDur(max(0, finishedAt.timeIntervalSince(startedAt))))")
                        .font(.system(size: Theme.textXs, design: .monospaced))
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
                    .rotationEffect(.degrees(expanded ? 0 : -90))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover {
            hovered = $0
            if $0 {
                autoCollapseTask?.cancel() // reading the plan: don't fold it away
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: currentIndex)
        .accessibilityLabel("\(headerText), \(doneCount) of \(items.count) steps complete")
        .accessibilityHint(expanded ? "Collapse plan" : "Show plan steps")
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

    /// The first appearance shows the full plan so the user can vet what
    /// the agent intends to do, then folds into the single-line rail.
    private func scheduleAutoCollapse() {
        guard !allDone else { return }
        autoCollapseTask?.cancel()
        autoCollapseTask = Task {
            do {
                try await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled, !hovered, !allDone else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { expanded = false }
            } catch {
                // Toggled or hovered first: the user owns the state now.
            }
        }
    }

    private func updateRetirement() {
        retirementTask?.cancel()
        retirementTask = nil
        guard allDone, !expanded else {
            retiring = false
            retired = false
            return
        }
        guard !retired else { return }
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
            Text(mazeFormatDur(max(0, context.date.timeIntervalSince(since))))
                .font(.system(size: Theme.textXs, design: .monospaced))
                .foregroundStyle(Theme.muted)
                .monospacedDigit()
        }
    }
}

// MARK: - Context gauge (.ctx-gauge)

/// Instant hover card for the ctx-gauge: occupancy plus the
/// compaction schedule, without the system tooltip's 1–2s delay.
private struct GaugeDetailCard: View {
    let facts: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(facts.enumerated()), id: \.offset) { index, fact in
                Text(fact)
                    .font(.system(size: Theme.textXs, weight: index == 0 ? .semibold : .regular))
                    .foregroundStyle(index == 0 ? Theme.fg : Theme.muted)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Theme.bg1, in: RoundedRectangle(cornerRadius: Theme.radiusMd))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radiusMd)
                .strokeBorder(Theme.bg2, lineWidth: 1),
        )
        .shadow(color: .black.opacity(0.3), radius: 8, y: 2)
        .fixedSize()
    }
}

/// A quiet 28px ring (in a 32px layout frame, so hit/hover area and
/// bar geometry don't move) that starts showing the percentage inside
/// at 40%, warms to amber at 60% and to red at the compact-trigger
/// ratio (≈80%). The ring is deliberately smaller than the 32px send
/// button: it is ambient information, not a peer action, and a
/// twin-sized circle would claim equal visual rank.
struct CtxGauge: View {
    let fraction: Double
    var hotThreshold = 0.8

    private static let warm = 0.6
    /// Below this the arc alone carries the value (a number would be
    /// noise at 2% anyway); from here up the percentage rides inside
    /// the ring — earlier than the amber level, so the exact figure
    /// is on screen before compaction looms.
    private static let showPercent = 0.4
    /// Ring geometry: 28px outer diameter, 2.5px stroke. SwiftUI
    /// strokes CENTER on the shape's path, so the circle itself is
    /// drawn at (outer - lineWidth) to land the stroke's outer edge
    /// exactly on 28px instead of spilling 1.25px past it.
    private static let ringOuter: CGFloat = 28
    private static let ringLine: CGFloat = 2.5
    /// Below this the arc would be sub-pixel noise; the bare track
    /// already says "gauge, idle".
    private static let arcFloor = 0.005
    /// Below this the arc draws with a BUTT cap — a short tick flush
    /// with the track, a deliberate "dial just started" mark. A round
    /// cap at these trims renders as a stray floating DOT instead
    /// (a loading-artifact look, not information).
    private static let tickCeiling = 0.06
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            // bg3, not bg2: the track must read as "a dial, currently
            // empty" even with no arc — bg2 on the composer's bg1 is
            // nearly invisible and the gauge reads as missing.
            Circle()
                .stroke(Theme.bg3, lineWidth: Self.ringLine)
            // Near-zero occupancy: hide the arc outright (see arcFloor);
            // tiny occupancy draws as a tick (see tickCeiling).
            if fraction >= Self.arcFloor {
                Circle()
                    .trim(from: 0, to: min(max(fraction, 0), 1))
                    .stroke(ringColor, style: StrokeStyle(
                        lineWidth: Self.ringLine,
                        lineCap: fraction < Self.tickCeiling ? .butt : .round,
                    ))
                    .rotationEffect(.degrees(-90))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.35), value: fraction)
            }
            if fraction >= Self.showPercent {
                Text("\(Int(fraction * 100))%")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(ringColor)
                    // Ø21 inner: "100%" only fits scaled down a notch.
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
            }
        }
        .frame(width: Self.ringOuter - Self.ringLine, height: Self.ringOuter - Self.ringLine)
        .frame(width: 32, height: 32)
    }

    private var ringColor: Color {
        if fraction >= hotThreshold {
            return Theme.error
        }
        if fraction >= Self.warm {
            return Theme.warning
        }
        return Theme.gaugeIdle
    }
}
