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
                    .font(.system(size: Theme.textMd, weight: .semibold))
                    .foregroundStyle(Theme.primaryText)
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
                    let selected = isSelected(option.label)
                    RowButton(action: { toggle(option.label) }) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: selected
                                ? (allowMultiple ? "checkmark.square.fill" : "checkmark.circle.fill")
                                : (allowMultiple ? "square" : "circle"))
                                .foregroundStyle(selected ? Theme.primaryText : Theme.muted)
                            optionLabel(option)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                    }
                    .accessibilityLabel(option.label)
                    .accessibilityAddTraits(selected ? .isSelected : [])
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
                .controlOutline(in: .rect(cornerRadius: Theme.radiusSm), focused: customFocused, border: Theme.borderStrong)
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
        .padding(Theme.requestCardInset)
        .frame(maxWidth: Theme.requestCardWidth, alignment: .leading)
        .outlinedSurface(Theme.bg0, border: Theme.primary.opacity(0.65))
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
