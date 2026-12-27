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
        VStack(alignment: .leading, spacing: Theme.moduleGap) {
            HStack(spacing: 8) {
                Label("Loom 提问", systemImage: "questionmark.circle")
                    .font(Theme.sectionTitleFont)
                    .foregroundStyle(Theme.heading)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if allowMultiple {
                    StatusPill(title: "可多选", foreground: Theme.muted)
                }
            }

            Text(question.text)
                .font(Theme.proseFont)
                .foregroundStyle(Theme.fg)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if !question.options.isEmpty {
                options
                    .disabled(submitting)
            }

            let answerPrompt = Text("自定义回答（选填）").foregroundStyle(Theme.muted)
            TextField("自定义回答（选填）", text: $answer.customText, prompt: answerPrompt, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1 ... 5)
                .font(.system(size: inputFontSize))
                .foregroundStyle(Theme.fg)
                .focused($customFocused)
                .padding(.horizontal, Theme.chromeInset)
                .padding(.vertical, 8)
                .background(Theme.fieldSurface, in: .rect(cornerRadius: Theme.radiusSm))
                .controlOutline(in: .rect(cornerRadius: Theme.radiusSm), focused: customFocused, border: Theme.borderStrong)
                .onSubmit(submit)
                .disabled(submitting)

            if let error {
                Label("回答提交失败：\(error)", systemImage: "exclamationmark.circle")
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.errorText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Hairline(axis: .horizontal)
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
                    InlineProgressLabel(title: LoomCopy.submitting)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(Theme.moduleInset)
        .frame(maxWidth: Theme.requestCardWidth, alignment: .leading)
        .outlinedSurface(Theme.cardSurface, radius: Theme.radiusLg, border: Theme.borderStrong)
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
                if index > 0 {
                    Hairline(axis: .horizontal)
                }
                optionRow(option)
            }
        }
    }

    private func optionRow(_ option: QuestionAskedPayload.Option) -> some View {
        let selected = isSelected(option.label)
        return RowButton(highlighted: selected, action: { toggle(option.label) }) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: selected
                    ? (allowMultiple ? "checkmark.square.fill" : "checkmark.circle.fill")
                    : (allowMultiple ? "square" : "circle"))
                    .foregroundStyle(selected ? Theme.primaryText : Theme.muted)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label)
                        .font(.system(size: Theme.textMd, weight: selected ? .medium : .regular))
                        .foregroundStyle(Theme.fg)
                    if let description = option.description, !description.isEmpty {
                        Text(description)
                            .font(.system(size: Theme.textSm))
                            .foregroundStyle(Theme.muted)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(minHeight: ControlDensity.toolbar.minHeight)
        }
        .accessibilityLabel(option.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(option.description ?? (allowMultiple ? "选中或取消此项" : "选择此项"))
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
