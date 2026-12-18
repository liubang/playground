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

import SwiftUI

/// The ask_user card supports radio/checkbox options and an optional free-text answer.
struct QuestionCard: View {
    let question: PendingRequest.Question
    @Binding var answer: QuestionAnswerDraft
    let submitting: Bool
    let error: String?
    let onAnswer: (_ selected: [String], _ customText: String?, _ skipped: Bool) -> Void
    @State private var hoveredOption: String?
    @FocusState private var customFocused: Bool
    @ScaledMetric(relativeTo: .body) private var inputFontSize: CGFloat = Theme.textMd

    private var allowMultiple: Bool {
        question.allowMultiple ?? false
    }

    private var canSubmit: Bool {
        !answer.selected.isEmpty || !answer.customText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // .card-title
            HStack(spacing: 6) {
                Label("Loom 提问", systemImage: "questionmark.circle")
                    .font(.system(size: Theme.textMd, weight: .bold))
                    .foregroundStyle(Theme.primary)
                if allowMultiple {
                    Text("（可多选）")
                        .font(.system(size: Theme.textSm))
                        .foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 0)
            }

            // .q-text
            Text(question.text)
                .font(.system(size: Theme.textMd))
                .foregroundStyle(Theme.fg)
                .textSelection(.enabled)
                .padding(.top, 8)
                .padding(.bottom, 10)

            // .opt rows
            VStack(alignment: .leading, spacing: 6) {
                ForEach(question.options, id: \.label) { option in
                    Button {
                        toggle(option.label)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: isSelected(option.label)
                                ? (allowMultiple ? "checkmark.square.fill" : "checkmark.circle.fill")
                                : (allowMultiple ? "square" : "circle"))
                                .foregroundStyle(isSelected(option.label) ? Theme.primary : Theme.muted)
                            optionLabel(option)
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                        .background(
                            hoveredOption == option.label ? Theme.bg2.opacity(0.6) : Color.clear,
                            in: RoundedRectangle(cornerRadius: Theme.radiusSm),
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        hoveredOption = hovering ? option.label : (hoveredOption == option.label ? nil : hoveredOption)
                    }
                    .accessibilityLabel(option.label)
                    .accessibilityValue(isSelected(option.label) ? "已选中" : "未选中")
                    .accessibilityHint(option.description ?? (allowMultiple ? "选中或取消此项" : "选择此项"))
                }
            }
            .disabled(submitting)

            TextField("自定义回答（选填）", text: $answer.customText)
                .textFieldStyle(.plain)
                .font(.system(size: inputFontSize))
                .foregroundStyle(Theme.fg)
                .focused($customFocused)
                .accessibilityLabel("自定义回答")
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Theme.bg1, in: RoundedRectangle(cornerRadius: Theme.radiusSm))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.radiusSm)
                        .strokeBorder(customFocused ? Theme.primary : Theme.muted, lineWidth: 1),
                )
                .shadow(color: customFocused ? Theme.ring : .clear, radius: 2)
                .padding(.top, 8)
                .padding(.bottom, 4)
                .onSubmit(submit)
                .disabled(submitting)

            if let error {
                Label("回答提交失败：\(error)", systemImage: "exclamationmark.circle")
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.errorText)
                    .textSelection(.enabled)
                    .padding(.top, 6)
            }

            HStack(spacing: 10) {
                Button(error == nil ? "提交回答" : "重新提交", action: submit)
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(!canSubmit || submitting)
                // Multiple pending cards can be enabled at once; Return belongs
                // only to the focused custom-answer field above.

                Button("跳过") { onAnswer([], nil, true) }
                    .buttonStyle(OutlineButtonStyle())
                    .disabled(submitting)

                if submitting {
                    ProgressView().controlSize(.small)
                    Text(LoomCopy.submitting)
                        .font(.system(size: Theme.textSm))
                        .foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 12)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        // Same 720 cap as ApprovalCard: the two cards share the
        // pending area and must align when both are pending at once.
        .frame(maxWidth: 720, alignment: .leading)
        .background(Theme.bg0, in: RoundedRectangle(cornerRadius: Theme.radiusMd))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radiusMd)
                .strokeBorder(Theme.primary, lineWidth: 2),
        )
    }

    /// label + optional inline " — description" (desc: muted, text-sm).
    private func optionLabel(_ option: QuestionAskedPayload.Option) -> some View {
        var text = Text(option.label)
            .font(.system(size: Theme.textMd))
            .foregroundStyle(Theme.fg)
        if let description = option.description, !description.isEmpty {
            text = text + Text(" — \(description)")
                .font(.system(size: Theme.textSm))
                .foregroundStyle(Theme.muted)
        }
        return text
    }

    private func isSelected(_ label: String) -> Bool {
        answer.selected.contains(label)
    }

    private func toggle(_ label: String) {
        if allowMultiple {
            if isSelected(label) {
                answer.selected.remove(label)
            } else {
                answer.selected.insert(label)
            }
        } else {
            // Clearing a radio selection is local only; Skip is the explicit skipped answer.
            answer.selected = isSelected(label) ? [] : [label]
        }
    }

    private func submit() {
        guard canSubmit, !submitting else { return }
        let custom = answer.customText.trimmingCharacters(in: .whitespacesAndNewlines)
        let orderedSelection = question.options.map(\.label).filter(isSelected)
        onAnswer(orderedSelection, custom.isEmpty ? nil : custom, false)
    }
}
