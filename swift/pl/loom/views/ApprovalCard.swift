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

struct ToolApprovalActions {
    let shortcutsEnabled: Bool
    let resolvingIds: Set<String>
    let resolve: (ApprovalRequestedPayload, ApprovalDecision) -> Void
}

/// One-time approval request card: risk, tool, consequence, target, and decision.
///
/// Resolutions are one-shot: the first client to decide wins, everyone
/// else gets 409 binding_mismatch (SERVE_DESIGN §4.6).
struct ApprovalCard: View {
    let approval: ApprovalRequestedPayload
    var shortcutsEnabled = true
    var resolving = false
    let onResolve: (ApprovalDecision) -> Void

    /// Mirrors domain.RiskLevel (render.RiskDescription): R0 none,
    /// R1 read-only, R2 write, R3 destructive, R4 critical.
    private var riskLabel: String {
        switch approval.risk {
        case 0: "无风险"
        case 1: "只读"
        case 2: "写入"
        case 3: "破坏性操作"
        case 4: "极高风险"
        default: LoomCopy.unknown
        }
    }

    /// Destructive-and-above operations escalate the pill to error red.
    private var riskColor: Color {
        approval.risk >= 3 ? Theme.errorText : Theme.warningText
    }

    /// run_cmd approval descriptions always end with a display-only
    /// "; args_hash=<prefix>" suffix (buildApprovalDesc): strip it.
    /// The full signed hash lives in the permission audit events;
    /// showing a prefix here is noise.
    private static func stripArgsHash(_ text: String) -> String {
        guard let range = text.range(of: #"; args_hash=\S+$"#, options: .regularExpression) else {
            return text
        }
        return String(text[..<range.lowerBound])
    }

    private var displayDescription: String {
        Self.stripArgsHash(approval.description)
    }

    private var displayTarget: String? {
        guard let target = approval.target, !target.isEmpty else { return nil }
        return Self.stripArgsHash(target)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            titleRow

            // When the backend embeds the full command in BOTH the
            // description and the target, suppress the prose copy and
            // show it only in the mono block below: the command is the
            // thing being approved, and it must stay monospaced and
            // selectable, never reflowed as body text.
            let target = displayTarget

            if let consequence = approval.consequence, !consequence.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("可能的影响")
                        .font(.system(size: Theme.textXs, weight: .semibold))
                        .foregroundStyle(riskColor)
                    Text(consequence)
                        .font(.system(size: Theme.textMd))
                        .foregroundStyle(Theme.fg)
                        .textSelection(.enabled)
                }
                .padding(.top, 10)
            }

            // Why this specific call needs a human decision.
            // Hide it when the consequence row already carries the same text.
            if let askReason = approval.askReason, !askReason.isEmpty,
               !(approval.consequence ?? "").contains(askReason)
            {
                Label {
                    Text(askReason)
                } icon: {
                    Image(systemName: "questionmark.circle")
                }
                .font(.system(size: Theme.textSm))
                .foregroundStyle(Theme.warningText)
                .textSelection(.enabled)
                .padding(.top, 6)
                .help("此工具调用需要审批的原因")
            }

            if let target {
                Text(target)
                    .font(Theme.monoSm)
                    .foregroundStyle(Theme.fg)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Theme.bg1, in: RoundedRectangle(cornerRadius: Theme.radiusSm))
                    .padding(.vertical, 10)
            }

            if !displayDescription.isEmpty, displayDescription != target,
               displayDescription != approval.consequence
            {
                Text(displayDescription)
                    .font(.system(size: target == nil ? Theme.textMd : Theme.textSm))
                    .foregroundStyle(target == nil ? Theme.fg : Theme.muted)
                    .textSelection(.enabled)
                    .padding(.top, target == nil ? 6 : 0)
            }

            pathsView

            actionsRow
                .padding(.top, 12)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(riskColor.opacity(0.07), in: .rect(cornerRadius: Theme.radiusSm))
        .overlay(alignment: .leading) {
            UnevenRoundedRectangle(topLeadingRadius: 2, bottomLeadingRadius: 2)
                .fill(riskColor.opacity(0.7))
                .frame(width: 2)
                .allowsHitTesting(false)
        }
    }

    // MARK: Title (.card-title)

    private var titleRow: some View {
        HStack(spacing: 8) {
            Label(LoomCopy.awaitingApproval, systemImage: "exclamationmark.shield")
                .font(.system(size: Theme.textMd, weight: .bold))

            // .risk pill: text-xs 600, 1px border, full radius. The
            // label spells out the level so the pill is
            // self-explanatory; >= R3 escalates to error red.
            Text("R\(approval.risk) · \(riskLabel)")
                .font(.system(size: Theme.textXs, weight: .semibold))
                .foregroundStyle(riskColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .overlay(Capsule().strokeBorder(riskColor, lineWidth: 1))
                .help("风险等级 R\(approval.risk)：\(riskLabel)")

            Spacer(minLength: 0)
        }
        .foregroundStyle(riskColor)
    }

    // MARK: Paths (read/write)

    @ViewBuilder private var pathsView: some View {
        let reads = approval.readPaths ?? []
        let writes = approval.writePaths ?? []
        if !reads.isEmpty || !writes.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(reads, id: \.self) { path in
                    Label(path, systemImage: "doc.text")
                        .font(Theme.monoXs)
                        .foregroundStyle(Theme.muted)
                }
                ForEach(writes, id: \.self) { path in
                    Label(path, systemImage: "pencil.line")
                        .font(Theme.monoXs)
                        .foregroundStyle(Theme.highlight)
                }
            }
            .padding(.top, 6)
        }
    }

    // MARK: Actions (.actions)

    private var actionsRow: some View {
        HStack(spacing: 10) {
            allowButton
            denyButton
            if resolving {
                Text(LoomCopy.submitting)
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.muted)
            }
            Spacer(minLength: 0)
        }
        .disabled(resolving)
    }

    private var allowButton: some View {
        // ⌥Return, NOT ⌘Return: the composer's send button owns
        // ⌘Return window-wide, and a ⌘Return here would shadow
        // (or be shadowed by) it whenever the card and the
        // composer are both visible.
        let button = Button("仅允许这次") { onResolve(.allow) }
            .lineLimit(1)
            .keyboardShortcut(shortcutsEnabled && !resolving ? KeyboardShortcut(.return, modifiers: .option) : nil)
            .help("仅允许这次（⌥↩）")
        return Group {
            if approval.risk >= 3 {
                button.buttonStyle(OutlineButtonStyle())
            } else {
                button.buttonStyle(PrimaryButtonStyle())
            }
        }
    }

    private var denyButton: some View {
        Button("拒绝") { onResolve(.deny) }
            .lineLimit(1)
            .buttonStyle(OutlineButtonStyle(color: Theme.errorText))
            .keyboardShortcut(shortcutsEnabled && !resolving ? KeyboardShortcut(.delete, modifiers: .option) : nil)
            .help("拒绝（⌥⌫）")
    }
}

/// An approval verdict is distinct from the tool's execution result.
struct ToolApprovalReceipt: View {
    let result: ApprovalResolvedPayload

    private var allowed: Bool {
        result.decision == "allow"
    }

    private var reviewer: String {
        if result.reviewer == .autoReview {
            return LoomCopy.autoReview
        }
        if let actor = result.actor?.trimmingCharacters(in: .whitespacesAndNewlines), !actor.isEmpty {
            return actor
        }
        return result.reviewer == .human ? "人工审批" : "未记录审批人"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Label(allowed ? LoomCopy.approvalAllowed : LoomCopy.approvalDenied, systemImage: allowed ? "checkmark.shield" : "xmark.shield")
                    .fontWeight(.semibold)
                    .foregroundStyle(allowed ? Theme.successText : Theme.errorText)
                Text("· \(reviewer)")
            }
            if let reason = result.reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
                Text(verbatim: reason)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .font(.system(size: Theme.textSm))
        .foregroundStyle(Theme.muted)
        .padding(.leading, 2)
        .accessibilityElement(children: .combine)
    }
}
