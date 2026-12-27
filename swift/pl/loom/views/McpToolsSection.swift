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

/// Read-only runtime tools + schemas for one MCP server, with interactive
/// per-tool switches for `auto_review_tools` (replacing manual name entry
/// for connected servers while keeping a collapsible manual text editor
/// for offline/unlisted names). Placed at the top of an expanded MCP card.
struct McpToolsSection: View {
    @Bindable var store: SettingsStore
    let card: McpDraft
    let status: McpServerStatus?
    /// Trimmed draft server name (status is looked up by the same key).
    let serverName: String

    @State private var query = ""
    @State private var onlySelected = false
    @State private var manualEditOpen = false

    private var tools: [McpServerStatus.McpTool] {
        status?.tools ?? []
    }

    private var isConnected: Bool {
        status?.connected == true
    }

    private var selectedNames: [String] {
        mcpListTextItems(card.common["auto_review_tools"]?.textValue ?? "")
    }

    private var selectedSet: Set<String> {
        Set(selectedNames)
    }

    private var disabledSet: Set<String> {
        Set(mcpListTextItems(card.common["disabled_tools"]?.textValue ?? ""))
    }

    private var isServerSaved: Bool {
        store.isMcpServerSaved(serverName)
    }

    private var hasUnsavedServerConfig: Bool {
        store.mcpServerConfigChangedFromSaved(card)
    }

    private var isReconnecting: Bool {
        store.mcpReconnecting.contains(serverName)
    }

    /// Saved baseline's auto_review_tools set (nil when server not in saved config).
    private var savedSelection: Set<String>? {
        guard case let .object(servers)? = store.origCfg["mcp_servers"],
              case let .object(srv)? = servers[serverName]
        else { return nil }
        let state = fillValue(mcpAutoReviewField, srv["auto_review_tools"])
        return Set(mcpListTextItems(state.textValue))
    }

    private var hasPendingChanges: Bool {
        guard let savedSelection else { return !selectedSet.isEmpty }
        return selectedSet != savedSelection
    }

    private var eligibleLocalNames: [String] {
        tools.compactMap { tool in
            guard (tool.autoReviewBlocker ?? "").isEmpty, tool.destructive != true else { return nil }
            return mcpToolLocalName(tool, serverName: serverName)
        }
    }

    private var unmatchedNames: [String] {
        let liveLocal = Set(tools.map { mcpToolLocalName($0, serverName: serverName) })
        return selectedNames.filter { !liveLocal.contains($0) }
    }

    private var filteredTools: [McpServerStatus.McpTool] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return tools.filter { tool in
            if onlySelected, !selectedSet.contains(mcpToolLocalName(tool, serverName: serverName)) {
                return false
            }
            guard !q.isEmpty else { return true }
            let local = mcpToolLocalName(tool, serverName: serverName)
            let desc = mcpToolCleanDescription(tool, serverName: serverName)
            return local.lowercased().contains(q)
                || desc.lowercased().contains(q)
                || tool.name.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            if serverName.isEmpty {
                Text("填写服务器名称并保存后展示该服务器的工具列表与 Schema。")
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let status {
                if isConnected {
                    connectedBody
                } else {
                    disconnectedBody(status)
                }
            } else {
                unknownStatusBody
            }

            if !unmatchedNames.isEmpty {
                unmatchedBlock
            }

            manualEditor
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .id("\(card.id.uuidString):tools")
        .onAppear { revealManualEditorIfTargeted() }
        .onChange(of: store.locateNonce) { _, _ in revealManualEditorIfTargeted() }
        .onChange(of: store.searchHighlightNonce) { _, _ in revealManualEditorIfTargeted() }
    }

    private func revealManualEditorIfTargeted() {
        let targetId = "\(card.id.uuidString):auto_review_tools"
        if store.invalid == targetId || store.searchHighlightFieldId == targetId {
            manualEditOpen = true
        }
    }

    // MARK: Header + reconnect

    private var header: some View {
        HStack(spacing: 8) {
            Text("已注册工具")
                .font(.system(size: Theme.textSm, weight: .semibold))
                .foregroundStyle(Theme.heading)
            if isConnected {
                Text("（\(tools.count) 个）")
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
            } else if status != nil {
                Text("（未连接）")
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
            }
            if hasPendingChanges {
                StatusPill(title: "待保存", foreground: Theme.warningText)
                    .help("auto_review_tools 有未保存修改，点击底部「保存设置」后生效")
            } else if isServerSaved, hasUnsavedServerConfig {
                StatusPill(title: "配置待保存", foreground: Theme.warningText)
                    .help("服务器配置已修改，点击底部「保存设置」后再重连可按新配置生效")
            }
            Spacer(minLength: 8)
            Button {
                Task { await store.reconnectMcpServer(serverName) }
            } label: {
                if isReconnecting {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.mini)
                            .accessibilityHidden(true)
                        Text("重连中…")
                    }
                } else {
                    Label("重新连接", systemImage: "arrow.clockwise")
                }
            }
            .buttonStyle(OutlineButtonStyle(compact: true))
            .disabled(serverName.isEmpty || !isServerSaved || isReconnecting)
            .help(isServerSaved
                ? "按已保存的配置重新连接该服务器并刷新工具与 Schema"
                : "新增或改名后请先点击底部「保存设置」，再重新连接")
            .accessibilityLabel("重新连接 MCP 服务器 \(serverName)")
        }
    }

    // MARK: States

    private var connectedBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("实时状态 · 白/黑名单过滤后的生效集。开关控制 auto_review_tools（参数是否交给审批模型自动审核），保存后立即生效，仅在「自动审批」模式下生效。点击工具行查看参数与 Schema。")
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)

            if !tools.isEmpty {
                autoReviewToolbar
                if tools.count >= 5 || !query.isEmpty || onlySelected {
                    filterBar
                }
                if filteredTools.isEmpty {
                    HStack(spacing: 8) {
                        Text("没有匹配当前筛选条件的工具。")
                            .font(.system(size: Theme.textXs))
                            .foregroundStyle(Theme.muted)
                        Button("清除筛选") {
                            query = ""
                            onlySelected = false
                        }
                        .buttonStyle(OutlineButtonStyle(compact: true))
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(filteredTools) { tool in
                            toolRow(tool)
                        }
                    }
                }
            } else {
                Text("该服务器未暴露工具（或已被白/黑名单全部过滤）。")
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.muted)
            }
        }
    }

    private var autoReviewToolbar: some View {
        HStack(spacing: 10) {
            Text("自动审批已选 \(selectedSet.count) 个工具")
                .font(.system(size: Theme.textXs, weight: .medium))
                .foregroundStyle(Theme.fg)
            Spacer(minLength: 8)
            let allEligibleSelected = eligibleLocalNames.allSatisfy { selectedSet.contains($0) }
            Button("全选可审工具") {
                store.setMcpAutoReviewSelection(card.id, tools: eligibleLocalNames, enabled: true)
            }
            .buttonStyle(.borderless)
            .font(.system(size: Theme.textXs, weight: .medium))
            .foregroundStyle(allEligibleSelected ? Theme.muted : Theme.primaryText)
            .disabled(allEligibleSelected)
            .help("选中所有支持自动审批的工具（自动排除声明破坏性或无描述的工具）")
            Button("清空") {
                store.setMcpAutoReviewSelection(card.id, tools: [], enabled: false)
            }
            .buttonStyle(.borderless)
            .font(.system(size: Theme.textXs, weight: .medium))
            .foregroundStyle(Theme.muted)
            .disabled(selectedNames.isEmpty)
            .help("清空 auto_review_tools，所有 MCP 工具恢复人工审批（保存后生效）")
        }
    }

    private var filterBar: some View {
        HStack(spacing: 10) {
            MiniSearchField(placeholder: "搜索工具名或描述", text: $query, width: nil)
            Toggle("仅看已选", isOn: $onlySelected)
                .toggleStyle(.checkbox)
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
                .fixedSize()
        }
    }

    private func toolRow(_ tool: McpServerStatus.McpTool) -> some View {
        let local = mcpToolLocalName(tool, serverName: serverName)
        return McpToolRow(
            tool: tool,
            localName: local,
            cleanDescription: mcpToolCleanDescription(tool, serverName: serverName),
            isSelected: selectedSet.contains(local),
            isDisabled: disabledSet.contains(local),
            onToggleAutoReview: { enabled in
                store.setMcpToolAutoReview(card.id, tool: local, enabled: enabled)
            },
            onToggleDisabled: { disabled in
                store.setMcpToolDisabled(card.id, tool: local, disabled: disabled)
                ToastCenter.shared.post(
                    disabled ? "已将 \(local) 加入拒绝列表（保存后生效）" : "已从拒绝列表移除 \(local)（保存后生效）",
                    info: true,
                )
            },
        )
    }

    private func disconnectedBody(_ status: McpServerStatus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("连接失败", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: Theme.textXs, weight: .medium))
                .foregroundStyle(Theme.errorText)
            if let error = status.error, !error.isEmpty {
                Text(error)
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.errorText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("修复配置并保存后，点击上方「重新连接」查看实时工具列表与 Schema。你也可以展开下方手动编辑工具名。")
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .outlinedSurface(Theme.error.opacity(0.06), radius: Theme.radiusMd, border: Theme.error.opacity(0.25))
    }

    @ViewBuilder
    private var unknownStatusBody: some View {
        if store.mcpStatusLoading {
            InlineProgressLabel(title: "正在获取工具与连接状态…")
        } else if let error = store.mcpStatusError, !error.isEmpty {
            HStack(spacing: 8) {
                Text("状态获取失败：\(error)")
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.warningText)
                    .fixedSize(horizontal: false, vertical: true)
                Button("重试") { Task { await store.loadMcpStatus() } }
                    .buttonStyle(OutlineButtonStyle(compact: true))
            }
        } else {
            Text("尚未获取到该服务器的连接状态（新增或改名后请先「保存设置」完成连接）。")
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var unmatchedBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(isConnected
                ? "已配置但当前未暴露的工具名（可能被白/黑名单过滤或服务器已移除，当前不会生效）："
                : "已写入 auto_review_tools 的工具名（未连接状态按原样保留，连接成功后按名称匹配）：")
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
            McpFlowLayout(spacing: 6, rowSpacing: 6) {
                ForEach(unmatchedNames, id: \.self) { name in
                    HStack(spacing: 4) {
                        Text(name)
                            .font(Theme.monoXs)
                            .foregroundStyle(Theme.fg)
                        Button {
                            store.setMcpToolAutoReview(card.id, tool: name, enabled: false)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Theme.muted)
                                .padding(2)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("移除 \(name)")
                        .accessibilityLabel("从自动审批移除 \(name)")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .outlinedSurface(Theme.bg2, radius: Theme.radiusSm)
                }
            }
        }
    }

    private var manualEditor: some View {
        let fieldId = "\(card.id.uuidString):auto_review_tools"
        return DisclosureGroup(isExpanded: $manualEditOpen) {
            FieldRow(
                spec: mcpAutoReviewField,
                value: card.common["auto_review_tools"] ?? .text(""),
                invalid: store.invalid == fieldId,
                errorMessage: store.invalid == fieldId ? store.invalidMessage : nil,
                highlighted: store.searchHighlightFieldId == fieldId,
                onChange: { store.patchMcpCommon(card.id, key: mcpAutoReviewField.key, $0) },
            )
            .id(fieldId)
            .padding(.top, 6)
        } label: {
            Text("手动编辑工具名列表（auto_review_tools）")
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
        }
    }
}

// MARK: - Single tool row (expandable schema + auto-review switch)

private struct McpToolRow: View {
    private enum DetailTab: String {
        case params, json
    }

    let tool: McpServerStatus.McpTool
    let localName: String
    let cleanDescription: String
    let isSelected: Bool
    let isDisabled: Bool
    let onToggleAutoReview: (Bool) -> Void
    let onToggleDisabled: (Bool) -> Void

    @State private var isExpanded = false
    @State private var detailTab: DetailTab = .params
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var params: [McpToolParam] {
        mcpSchemaParams(tool.inputSchema)
    }

    private var blocker: String? {
        guard let text = tool.autoReviewBlocker, !text.isEmpty else { return nil }
        return text
    }

    private var switchHelp: String {
        var lines = [
            "\(isSelected ? "从" : "加入") auto_review_tools \(isSelected ? "移除" : "选中")：\(localName)（保存后生效）",
        ]
        if let blocker {
            lines.append("注意：\(blocker)")
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Theme.muted)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(localName)
                                    .font(.system(size: Theme.textSm, weight: .medium, design: .monospaced))
                                    .foregroundStyle(Theme.fg)
                                    .lineLimit(1)
                                    .help(tool.name)
                                if tool.readOnly == true {
                                    StatusPill(title: "只读", foreground: Theme.infoText)
                                }
                                if tool.destructive == true {
                                    StatusPill(title: "破坏性", foreground: Theme.errorText)
                                }
                                if isDisabled {
                                    StatusPill(title: "待禁用", foreground: Theme.warningText)
                                        .help("已加入 disabled_tools，保存设置后将不再注册该工具")
                                }
                                if blocker != nil {
                                    Image(systemName: "exclamationmark.circle")
                                        .font(.system(size: 11))
                                        .foregroundStyle(Theme.warningText)
                                        .help(blocker ?? "")
                                        .accessibilityLabel(blocker ?? "")
                                }
                            }
                            if !cleanDescription.isEmpty {
                                Text(cleanDescription)
                                    .font(.system(size: Theme.textXs))
                                    .foregroundStyle(Theme.muted)
                                    .lineLimit(isExpanded ? nil : 2)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 8)
                        Text(isExpanded ? "收起" : "Schema")
                            .font(.system(size: Theme.textXs))
                            .foregroundStyle(Theme.muted)
                    }
                    .frame(minHeight: ControlDensity.inline.minHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isExpanded ? "收起参数与 Schema" : "展开查看参数列表与 JSON Schema")

                GhostButton(
                    .compact,
                    hoverColor: isDisabled ? Theme.primaryText : Theme.errorText,
                ) {
                    onToggleDisabled(!isDisabled)
                } label: {
                    Image(systemName: isDisabled ? "arrow.uturn.backward" : "nosign")
                }
                .help(isDisabled ? "从工具拒绝列表移除 \(localName)（保存后生效）" : "将 \(localName) 加入工具拒绝列表（保存后生效）")
                .accessibilityLabel(isDisabled ? "恢复工具 \(localName)" : "禁用工具 \(localName)")

                Toggle("自动审批", isOn: Binding(
                    get: { isSelected },
                    set: { onToggleAutoReview($0) },
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
                .tint(Theme.primaryText)
                .disabled(isDisabled)
                .fixedSize()
                .help(switchHelp)
                .accessibilityLabel("允许 \(localName) 自动审批")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            if isExpanded {
                Hairline(axis: .horizontal)
                    .padding(.horizontal, 10)
                detail
                    .padding(10)
            }
        }
        .outlinedSurface(Theme.bg0, radius: Theme.radiusMd, border: Theme.borderSubtle)
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("完整工具名")
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.muted)
                Text(tool.name)
                    .font(Theme.monoXs)
                    .foregroundStyle(Theme.fg)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(tool.name)
                Spacer(minLength: 8)
                Button("复制工具名") { copy(localName, label: "工具名") }
                    .buttonStyle(OutlineButtonStyle(compact: true))
                    .help("复制服务器端工具名 \(localName)（也可用于工具允许/拒绝列表）")
                Button("复制完整名") { copy(tool.name, label: "完整工具名") }
                    .buttonStyle(OutlineButtonStyle(compact: true))
            }

            Text("写入 auto_review_tools 的名称是服务器端工具名「\(localName)」，不是带 mcp__ 前缀的完整名。")
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if isSelected, let blocker {
                Label(blocker, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Picker("Schema 视图", selection: $detailTab) {
                Text("参数说明（\(params.count)）").tag(DetailTab.params)
                Text("JSON Schema").tag(DetailTab.json)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 260)

            if detailTab == .params {
                paramsView
            } else {
                rawSchemaView
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var paramsView: some View {
        if params.isEmpty {
            Text("未声明参数属性（properties 为空），可切换「JSON Schema」查看完整定义。")
                .font(.system(size: Theme.textXs))
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(params) { param in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(param.name)
                                .font(.system(size: Theme.textXs, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Theme.fg)
                            Text(param.typeLabel)
                                .font(Theme.monoXs)
                                .foregroundStyle(Theme.infoText)
                            if param.required {
                                StatusPill(title: "必填", foreground: Theme.warningText)
                            }
                            Spacer(minLength: 0)
                        }
                        if !param.description.isEmpty {
                            Text(param.description)
                                .font(.system(size: Theme.textXs))
                                .foregroundStyle(Theme.muted)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        if !param.enumValues.isEmpty {
                            Text("可选值：" + param.enumValues.joined(separator: ", "))
                                .font(Theme.monoXs)
                                .foregroundStyle(Theme.muted)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        if let defaultText = param.defaultText {
                            Text("默认值：\(defaultText)")
                                .font(Theme.monoXs)
                                .foregroundStyle(Theme.muted)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .outlinedSurface(Theme.codeSurface, radius: Theme.radiusSm, border: Theme.borderSubtle)
        }
    }

    private var rawSchemaView: some View {
        let json = mcpPrettySchema(tool.inputSchema)
        return ZStack(alignment: .topTrailing) {
            ScrollView([.vertical, .horizontal]) {
                Text(json)
                    .font(Theme.monoXs)
                    .foregroundStyle(Theme.fg)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(10)
            }
            .frame(maxHeight: 260)
            .background(Theme.codeSurface, in: .rect(cornerRadius: Theme.radiusSm))

            GhostButton(.compact, hoverBackground: Theme.bg2) {
                copy(json, label: "JSON Schema")
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .background(Theme.bg1.opacity(0.9), in: .rect(cornerRadius: Theme.radiusSm))
            .padding(6)
            .help("复制 JSON Schema")
            .accessibilityLabel("复制 \(localName) 的 JSON Schema")
        }
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusSm)
                .strokeBorder(Theme.borderSubtle)
                .allowsHitTesting(false)
        }
    }

    private func copy(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        ToastCenter.shared.post("已复制\(label)", info: true)
    }
}

// MARK: - Flow layout for unmatched tool chips

private struct McpFlowLayout: Layout {
    var spacing: CGFloat = 6
    var rowSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? CGFloat.infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                maxRowWidth = max(maxRowWidth, x - spacing)
                x = 0
                y += lineHeight + rowSpacing
                lineHeight = 0
            }
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        maxRowWidth = max(maxRowWidth, max(x - spacing, 0))
        return CGSize(width: proposal.width ?? maxRowWidth, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x - bounds.minX + size.width > bounds.width {
                x = bounds.minX
                y += lineHeight + rowSpacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: size.width, height: size.height))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
