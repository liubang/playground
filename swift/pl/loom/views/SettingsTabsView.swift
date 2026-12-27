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

// The custom-rendered settings tabs (WebUI ProvidersTab / McpTab /
// SkillsTab) plus the system tab's sections (client appearance, workspaces,
// and dev-environment report). Collapsible cards take the place of the
// WebUI's CSS-driven overview/detail navigation — same draft, same summaries
// (collectFields-based), same validation anchors.

// MARK: - Providers

struct ProvidersTabView: View {
    @Bindable var store: SettingsStore

    @State private var advancedOpen: Set<UUID> = []

    private static let reasoningLevelOptions: [(value: String, label: String)] = [
        ("off", "off"),
        ("low", "low"),
        ("medium", "medium"),
        ("high", "high"),
    ]

    var body: some View {
        Group {
            SettingsSection("默认模型") {
                // Single-field section: the section title already says
                // "默认模型", so the row drops its (duplicated) label and
                // the control spans the full card width.
                FieldRow(
                    spec: defaultModelRowSpec,
                    value: store.draft.globals[defaultModelField.key] ?? .text(""),
                    invalid: store.invalid == defaultModelField.key,
                    errorMessage: store.invalid == defaultModelField.key ? store.invalidMessage : nil,
                    highlighted: store.searchHighlightFieldId == defaultModelField.key,
                    suggestions: store.draftModelRefs,
                    onChange: { store.setGlobal(defaultModelField.key, $0) },
                )
                .id(defaultModelField.key)
            }

            SettingsSection("模型提供方（至少一个）") {
                if store.draft.providers.isEmpty {
                    emptyProviderGuide
                } else {
                    ForEach(Array(store.draft.providers.enumerated()), id: \.element.id) { index, card in
                        providerCard(card, index: index, total: store.draft.providers.count)
                    }
                }
                HStack(spacing: 8) {
                    SettingsAddButton(title: "添加模型提供方") { store.addProvider() }
                        .id("add-provider")
                    presetMenu
                }
            }
        }
        .onAppear { revealTargetedAdvanced() }
        .onChange(of: store.locateNonce) { _, _ in revealTargetedAdvanced() }
        .onChange(of: store.searchHighlightNonce) { _, _ in revealTargetedAdvanced() }
    }

    private var emptyProviderGuide: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("尚未配置模型提供方，可从常用预设快速开始：")
                .font(.system(size: Theme.textSm, weight: .medium))
                .foregroundStyle(Theme.fg)
            HStack(spacing: 8) {
                ForEach(ProviderPreset.allCases) { preset in
                    Button(preset.title) {
                        store.addProvider(preset: preset)
                    }
                    .buttonStyle(OutlineButtonStyle(compact: true))
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsCardSurface()
    }

    private var presetMenu: some View {
        Menu {
            ForEach(ProviderPreset.allCases) { preset in
                Button {
                    store.addProvider(preset: preset)
                } label: {
                    Text("\(preset.title)（\(preset.protocolType)）")
                }
            }
        } label: {
            Label("从预设添加", systemImage: "sparkles")
                .font(.system(size: Theme.textSm, weight: .medium))
                .foregroundStyle(Theme.fg)
                .padding(.horizontal, 10)
                .frame(minHeight: ControlDensity.compact.minHeight)
                .outlinedSurface(Theme.bg2, radius: Theme.radiusMd, border: Theme.borderStrong)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("一键预填常见模型提供方的接口地址、环境变量名与默认模型")
    }

    private func revealTargetedAdvanced() {
        for target in [store.invalid, store.searchHighlightFieldId].compactMap(\.self) {
            guard let colon = target.firstIndex(of: ":") else { continue }
            let idPrefix = String(target[..<colon])
            let key = String(target[target.index(after: colon)...])
            guard providerAdvFields.contains(where: { $0.key == key }),
                  let cardId = UUID(uuidString: idPrefix)
            else { continue }
            advancedOpen.insert(cardId)
        }
    }

    /// defaultModelField minus the label (the section title covers it).
    private var defaultModelRowSpec: FieldSpec {
        var spec = defaultModelField
        spec.label = nil
        return spec
    }

    private var explicitDefaultRef: String {
        store.draft.globals[defaultModelField.key]?.textValue
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var effectiveDefaultRef: String? {
        if !explicitDefaultRef.isEmpty {
            return explicitDefaultRef
        }
        return store.draftModelRefs.first
    }

    // MARK: Delete confirmations (ConfirmCenter)

    private func confirmDeleteProvider(_ card: ProviderDraft) {
        let name = card.fields["name"]?.textValue.trimmingCharacters(in: .whitespaces)
        let label = name?.isEmpty == false ? name! : "未命名"
        let message = card.models.isEmpty
            ? "保存后生效；保存前重新加载可恢复。"
            : "将同时删除其 \(card.models.count) 个模型的配置；保存后生效，保存前重新加载可恢复。"
        ConfirmCenter.shared.ask(ConfirmRequest(
            title: "删除模型提供方「\(label)」？",
            message: message,
            confirmTitle: "删除",
            cancelTitle: "取消",
        ) {
            store.deleteProvider(card)
        })
    }

    private func confirmDeleteModel(_ card: ProviderDraft, modelId: UUID) {
        ConfirmCenter.shared.ask(ConfirmRequest(
            title: "删除该模型？",
            message: "将删除该模型的配置，保存后生效；保存前重新加载可恢复。",
            confirmTitle: "删除",
            cancelTitle: "取消",
        ) {
            store.deleteModel(card, modelId: modelId)
        })
    }

    // MARK: Provider card

    private func providerCard(_ card: ProviderDraft, index: Int, total: Int) -> some View {
        let isOpen = store.openProviderId == card.id
        let summary = providerSummary(card)
        let providerType = card.fields["type"]?.textValue.trimmingCharacters(in: .whitespaces) ?? "openai"
        let isAnthropic = providerType == "anthropic"
        let hasApiKey = !(card.fields["api_key"]?.textValue.isEmpty ?? true)
        let hasApiKeyEnv = !(card.fields["api_key_env"]?.textValue.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
        let bothKeysConfigured = hasApiKey && hasApiKeyEnv
        let nameFieldId = "\(card.id.uuidString):name"
        return SettingsCard(
            isOpen: isOpen,
            onToggle: {
                store.openProviderId = isOpen ? nil : card.id
                if !isOpen {
                    store.openModelId = nil
                }
            },
        ) {
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.name)
                    .font(.system(size: Theme.textMd, weight: .semibold))
                    .foregroundStyle(summary.named ? Theme.fg : Theme.muted)
                Text(summary.meta)
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        } trailing: {
            HStack(spacing: 2) {
                if total > 1 {
                    GhostButton(.compact) { store.moveProvider(card.id, by: -1) } label: {
                        Image(systemName: "arrow.up")
                    }
                    .disabled(index == 0)
                    .help("上移提供方")
                    .accessibilityLabel("上移提供方：\(summary.name)")

                    GhostButton(.compact) { store.moveProvider(card.id, by: 1) } label: {
                        Image(systemName: "arrow.down")
                    }
                    .disabled(index == total - 1)
                    .help("下移提供方")
                    .accessibilityLabel("下移提供方：\(summary.name)")
                }
                GhostButton(.compact) { store.duplicateProvider(card) } label: {
                    Image(systemName: "doc.on.doc")
                }
                .help("复制此提供方配置")
                .accessibilityLabel("复制提供方：\(summary.name)")

                SettingsRemoveButton(title: "删除模型提供方：\(summary.name)") { confirmDeleteProvider(card) }
            }
        } content: {
            FieldRow(
                spec: FieldSpec(
                    "name", label: "名称", ph: "提供方名称（全局唯一，必填）", required: true,
                ),
                value: card.fields["name"] ?? .text(""),
                invalid: store.invalid == nameFieldId,
                errorMessage: store.invalid == nameFieldId ? store.invalidMessage : nil,
                highlighted: store.searchHighlightFieldId == nameFieldId,
                onChange: { store.patchProvider(card.id, key: "name", $0) },
            )
            .id(nameFieldId)
            ForEach(providerBaseFields, id: \.key) { spec in
                let fieldId = "\(card.id.uuidString):\(spec.key)"
                FieldRow(
                    spec: spec,
                    value: card.fields[spec.key] ?? spec.emptyState,
                    invalid: store.invalid == fieldId,
                    errorMessage: store.invalid == fieldId ? store.invalidMessage : nil,
                    highlighted: store.searchHighlightFieldId == fieldId,
                    onChange: { store.patchProvider(card.id, key: spec.key, $0) },
                    onReveal: spec.key == "api_key"
                        ? {
                            await store.reveal(SecretRef(
                                kind: "provider",
                                name: card.fields["name"]?.textValue
                                    .trimmingCharacters(in: .whitespaces) ?? "",
                            ))
                        }
                        : nil,
                )
                .id(fieldId)
            }

            if bothKeysConfigured {
                Label("API 密钥与密钥环境变量互斥，保存前请清空其中一项。", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: Theme.textXs, weight: .medium))
                    .foregroundStyle(Theme.warningText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .outlinedSurface(Theme.warning.opacity(0.08), radius: Theme.radiusMd, border: Theme.warning.opacity(0.3))
            }

            DisclosureGroup(
                isExpanded: Binding(
                    get: { advancedOpen.contains(card.id) },
                    set: { open in
                        if open {
                            advancedOpen.insert(card.id)
                        } else {
                            advancedOpen.remove(card.id)
                        }
                    },
                ),
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(visibleAdvancedFields(for: card, isAnthropic: isAnthropic), id: \.key) { spec in
                        let fieldId = "\(card.id.uuidString):\(spec.key)"
                        FieldRow(
                            spec: spec,
                            value: card.fields[spec.key] ?? spec.emptyState,
                            invalid: store.invalid == fieldId,
                            errorMessage: store.invalid == fieldId ? store.invalidMessage : nil,
                            highlighted: store.searchHighlightFieldId == fieldId,
                            quickChips: SettingsQuickChips.forKey(spec.key),
                            onChange: { store.patchProvider(card.id, key: spec.key, $0) },
                        )
                        .id(fieldId)
                    }
                }
                .padding(.top, 8)
            } label: {
                Text("高级")
                    .font(.system(size: Theme.textSm, weight: .medium))
                    .foregroundStyle(Theme.muted)
            }

            Text("模型目录")
                .font(Theme.sectionLabelFont)
                .foregroundStyle(Theme.muted)
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(card.models.enumerated()), id: \.element.id) { mIndex, model in
                modelCard(card, model, index: mIndex, total: card.models.count)
            }
            SettingsAddButton(title: "添加模型") { store.addModel(card) }
                .id("\(card.id.uuidString):add-model")
        }
    }

    private func visibleAdvancedFields(for card: ProviderDraft, isAnthropic: Bool) -> [FieldSpec] {
        providerAdvFields.compactMap { spec in
            if !isAnthropic, spec.key == "auth_type" || spec.key == "api_version" {
                let existing = card.fields[spec.key]?.textValue.trimmingCharacters(in: .whitespaces) ?? ""
                return existing.isEmpty ? nil : spec
            }
            if !isAnthropic, spec.key == "wire_api" {
                let existing = card.fields[spec.key]?.textValue ?? ""
                if existing != "messages" {
                    var adjusted = spec
                    adjusted.options = spec.options?.filter { $0.0 != "messages" }
                    return adjusted
                }
            }
            return spec
        }
    }

    // MARK: Model card (nested)

    private func modelCard(_ card: ProviderDraft, _ model: CardDraft, index: Int, total: Int) -> some View {
        let isOpen = store.openModelId == model.id
        let summary = modelSummary(model)
        let providerName = card.fields["name"]?.textValue.trimmingCharacters(in: .whitespaces) ?? ""
        let modelName = model.fields["name"]?.textValue.trimmingCharacters(in: .whitespaces) ?? ""
        let fullRef = (!providerName.isEmpty && !modelName.isEmpty) ? "\(providerName)/\(modelName)" : nil
        let isDefault = fullRef != nil && effectiveDefaultRef == fullRef
        let isExplicitDefault = fullRef != nil && explicitDefaultRef == fullRef
        let isMultimodal = model.fields["modalities"]?.flagValue == true
        return SettingsCard(
            isOpen: isOpen,
            nested: true,
            onToggle: { store.openModelId = isOpen ? nil : model.id },
        ) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(summary.name)
                        .font(.system(size: Theme.textSm, weight: .semibold))
                        .foregroundStyle(summary.named ? Theme.fg : Theme.muted)
                    Text(summary.meta)
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if isDefault {
                    StatusPill(title: "默认", foreground: Theme.primaryText)
                }
                if isMultimodal {
                    StatusPill(title: "多模态", foreground: Theme.infoText)
                }
            }
        } trailing: {
            HStack(spacing: 2) {
                if let fullRef, !isExplicitDefault {
                    GhostButton(.compact) {
                        store.setGlobal(defaultModelField.key, .text(fullRef))
                        ToastCenter.shared.post("已将默认模型设为 \(fullRef)（保存后生效）", info: true)
                    } label: {
                        Image(systemName: "star")
                    }
                    .help("设为默认模型（\(fullRef)）")
                    .accessibilityLabel("将 \(fullRef) 设为默认模型")
                }
                if total > 1 {
                    GhostButton(.compact) { store.moveModel(card, modelId: model.id, by: -1) } label: {
                        Image(systemName: "arrow.up")
                    }
                    .disabled(index == 0)
                    .help("上移模型")
                    .accessibilityLabel("上移模型：\(summary.name)")

                    GhostButton(.compact) { store.moveModel(card, modelId: model.id, by: 1) } label: {
                        Image(systemName: "arrow.down")
                    }
                    .disabled(index == total - 1)
                    .help("下移模型")
                    .accessibilityLabel("下移模型：\(summary.name)")
                }
                GhostButton(.compact) { store.duplicateModel(card, modelId: model.id) } label: {
                    Image(systemName: "doc.on.doc")
                }
                .help("复制此模型配置")
                .accessibilityLabel("复制模型：\(summary.name)")

                SettingsRemoveButton(title: "删除模型：\(summary.name)") { confirmDeleteModel(card, modelId: model.id) }
            }
        } content: {
            ForEach(modelFields, id: \.key) { spec in
                let fieldId = "\(model.id.uuidString):\(spec.key)"
                FieldRow(
                    spec: spec,
                    value: model.fields[spec.key] ?? spec.emptyState,
                    invalid: store.invalid == fieldId,
                    errorMessage: store.invalid == fieldId ? store.invalidMessage : nil,
                    highlighted: store.searchHighlightFieldId == fieldId,
                    multiSelectOptions: spec.key == "reasoning_levels" ? Self.reasoningLevelOptions : [],
                    onChange: { store.patchModel(card.id, modelId: model.id, key: spec.key, $0) },
                )
                .id(fieldId)
            }
        }
    }
}

// MARK: - MCP

struct McpTabView: View {
    @Bindable var store: SettingsStore

    var body: some View {
        SettingsSection("MCP 服务器") {
            ForEach(store.draft.mcpServers) { card in
                mcpCard(card)
            }
            SettingsAddButton(title: "添加 MCP 服务器") { store.addMcpServer() }
        } trailing: {
            HStack(spacing: 8) {
                if !store.mcpStatus.isEmpty {
                    if store.mcpConnectedCount > 0 {
                        StatusPill(title: "已连接 \(store.mcpConnectedCount)", foreground: Theme.successText)
                    }
                    if store.mcpFailureCount > 0 {
                        StatusPill(title: "失败 \(store.mcpFailureCount)", foreground: Theme.errorText)
                    }
                }
                GhostButton {
                    Task { await store.loadMcpStatus() }
                } label: {
                    if store.mcpStatusLoading {
                        ProgressView().controlSize(.mini).frame(width: 12, height: 12)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(store.mcpStatusLoading)
                .help("刷新所有 MCP 服务器连接状态")
                .accessibilityLabel("刷新所有 MCP 服务器连接状态")
            }
        }
        .task { await store.loadMcpStatus() }
    }

    private func confirmDelete(_ card: McpDraft) {
        ConfirmCenter.shared.ask(ConfirmRequest(
            title: "删除该 MCP 服务器？",
            message: "将删除该服务器的配置，保存后生效；保存前重新加载可恢复。",
            confirmTitle: "删除",
            cancelTitle: "取消",
        ) {
            store.deleteMcpServer(card)
        })
    }

    private func mcpCard(_ card: McpDraft) -> some View {
        let isOpen = store.openMcpId == card.id
        let trimmedName = card.name.trimmingCharacters(in: .whitespaces)
        let status = store.mcpStatus.first { $0.name == trimmedName }
        let autoReviewCount = mcpListTextItems(card.common["auto_review_tools"]?.textValue ?? "").count
        let nameFieldId = "\(card.id.uuidString):name"
        return SettingsCard(
            isOpen: isOpen,
            onToggle: { store.openMcpId = isOpen ? nil : card.id },
        ) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(trimmedName.isEmpty ? "（未命名服务器）" : trimmedName)
                        .font(.system(size: Theme.textMd, weight: .semibold))
                        .foregroundStyle(trimmedName.isEmpty ? Theme.muted : Theme.fg)
                    SettingsCardTag(card.transport.rawValue)
                    statusBadge(status)
                    if autoReviewCount > 0 {
                        StatusPill(title: "自动审批 \(autoReviewCount)", foreground: Theme.successText)
                            .help("auto_review_tools 已配置 \(autoReviewCount) 个工具名（展开卡片可勾选管理）")
                    }
                }
                Text(mcpSummaryMeta(card))
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        } trailing: {
            let name = trimmedName.isEmpty ? "未命名服务器" : trimmedName
            SettingsRemoveButton(title: "删除 MCP 服务器：\(name)") { confirmDelete(card) }
        } content: {
            McpToolsSection(
                store: store,
                card: card,
                status: status,
                serverName: trimmedName,
            )

            Hairline(axis: .horizontal)
            Text("服务器配置")
                .font(Theme.sectionLabelFont)
                .foregroundStyle(Theme.muted)
                .accessibilityAddTraits(.isHeader)

            FieldRow(
                spec: FieldSpec("name", label: "名称", ph: "服务器名称（全局唯一，必填）", required: true),
                value: .text(card.name),
                invalid: store.invalid == nameFieldId,
                errorMessage: store.invalid == nameFieldId ? store.invalidMessage : nil,
                highlighted: store.searchHighlightFieldId == nameFieldId,
                onChange: { store.patchMcpName(card.id, $0.textValue) },
            )
            .id(nameFieldId)

            HStack(spacing: FieldRow.columnSpacing) {
                Text("传输方式")
                    .font(.system(size: Theme.textMd))
                    .foregroundStyle(Theme.fg)
                    .frame(width: FieldRow.labelWidth, alignment: .leading)
                Picker("传输方式", selection: Binding(
                    get: { card.transport },
                    set: { store.patchMcpTransport(card.id, $0) },
                )) {
                    Text("stdio（本地命令）").tag(McpDraft.Transport.stdio)
                    Text("http（远程服务）").tag(McpDraft.Transport.http)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 280)
            }

            let transportFields = card.transport == .http ? mcpHTTPFields : mcpStdioFields
            ForEach(transportFields, id: \.key) { spec in
                let fieldId = "\(card.id.uuidString):\(spec.key)"
                FieldRow(
                    spec: spec,
                    value: (card.transport == .http ? card.http : card.stdio)[spec.key]
                        ?? spec.emptyState,
                    invalid: store.invalid == fieldId,
                    errorMessage: store.invalid == fieldId ? store.invalidMessage : nil,
                    highlighted: store.searchHighlightFieldId == fieldId,
                    pathPicker: spec.key == "cwd" ? .directory : nil,
                    onChange: { store.patchMcp(card.id, key: spec.key, $0) },
                )
                .id(fieldId)
            }
            // auto_review_tools is rendered interactively in McpToolsSection
            // (per-tool switches + collapsible manual editor).
            ForEach(mcpCommonFields.filter { $0.key != mcpAutoReviewField.key }, id: \.key) { spec in
                let fieldId = "\(card.id.uuidString):\(spec.key)"
                FieldRow(
                    spec: spec,
                    value: card.common[spec.key] ?? spec.emptyState,
                    invalid: store.invalid == fieldId,
                    errorMessage: store.invalid == fieldId ? store.invalidMessage : nil,
                    highlighted: store.searchHighlightFieldId == fieldId,
                    onChange: { store.patchMcpCommon(card.id, key: spec.key, $0) },
                )
                .id(fieldId)
            }
        }
    }

    @ViewBuilder private func statusBadge(_ status: McpServerStatus?) -> some View {
        if let status {
            if status.connected == true {
                Label("已连接 · \(status.tools?.count ?? 0) 个工具", systemImage: "circle.fill")
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.successText)
            } else if let error = status.error, !error.isEmpty {
                Label("连接失败", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.errorText)
                    .help(error)
            } else {
                Text("未连接")
                    .font(.system(size: Theme.textXs))
                    .foregroundStyle(Theme.muted)
            }
        }
    }
}

// MARK: - Skills

struct SkillsTabView: View {
    private enum Filter: String, CaseIterable {
        case all = "全部"
        case enabled = "已启用"
        case disabled = "已禁用"
    }

    @Bindable var store: SettingsStore
    @State private var busySkills: Set<String> = []
    @State private var query = ""
    @State private var filter: Filter = .all

    private var skillsSystemOff: Bool {
        store.draft.globals["skills.enabled"]?.textValue == "false"
    }

    private var allSkills: [SkillsOverview.SkillInfo] {
        (store.skills?.groups ?? []).flatMap { $0.skills ?? [] }
    }

    private func matchesFilter(_ skill: SkillsOverview.SkillInfo) -> Bool {
        switch filter {
        case .all: break
        case .enabled:
            if skill.disabled == true {
                return false
            }
        case .disabled:
            if skill.disabled != true {
                return false
            }
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        return skill.name.lowercased().contains(q)
            || (skill.description?.lowercased().contains(q) ?? false)
            || skill.path.lowercased().contains(q)
    }

    var body: some View {
        SettingsSection("技能设置") {
            ForEach(skillsConfigFields, id: \.key) { spec in
                let inactive = spec.key == "skills.extra_roots" && skillsSystemOff ? "技能系统已关闭，此项当前不生效" : nil
                FieldRow(
                    spec: spec,
                    value: store.draft.globals[spec.key] ?? spec.emptyState,
                    invalid: store.invalid == spec.key,
                    errorMessage: store.invalid == spec.key ? store.invalidMessage : nil,
                    highlighted: store.searchHighlightFieldId == spec.key,
                    pathPicker: spec.key == "skills.extra_roots" ? .appendDirectoryLine : nil,
                    inactiveNotice: inactive,
                    onChange: { store.setGlobal(spec.key, $0) },
                )
                .opacity(inactive == nil ? 1 : 0.62)
                .id(spec.key)
            }
        }

        SettingsSection("已发现的技能") {
            runtimeContent
        } trailing: {
            HStack(spacing: 8) {
                if !allSkills.isEmpty {
                    let enabledCount = allSkills.count { $0.disabled != true }
                    StatusPill(title: "共 \(allSkills.count) · 已启用 \(enabledCount)", foreground: Theme.muted)
                }
                GhostButton {
                    Task { await store.loadSkills(force: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("重新扫描")
                .accessibilityLabel("重新扫描技能")
            }
        }
        .task { await store.loadSkills() }
    }

    private func confirmDelete(_ skill: SkillsOverview.SkillInfo) {
        ConfirmCenter.shared.ask(ConfirmRequest(
            title: "删除技能 \"\(skill.name)\"？",
            message: "将从磁盘删除该技能的目录，此操作不可撤销。",
            confirmTitle: "删除",
            cancelTitle: "取消",
        ) {
            Task { await store.deleteSkill(path: skill.path, name: skill.name) }
        })
    }

    @ViewBuilder private var runtimeContent: some View {
        if let error = store.skillsError {
            Label("技能加载失败：\(error)", systemImage: "exclamationmark.triangle")
                .font(.system(size: Theme.textSm))
                .foregroundStyle(Theme.errorText)
            Button("重试") { Task { await store.loadSkills() } }
                .buttonStyle(OutlineButtonStyle())
        }
        if let overview = store.skills {
            if overview.enabled == false {
                Label(overview.reason ?? "技能已禁用", systemImage: "exclamationmark.triangle")
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.warningText)
            }
            let groups = overview.groups ?? []
            let anySkill = groups.contains { !($0.skills ?? []).isEmpty }
            if !anySkill {
                Text(skillsEmptyHint)
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.muted)
            } else {
                HStack(spacing: 10) {
                    MiniSearchField(placeholder: "搜索技能名称、说明或路径", text: $query, width: nil)
                    Picker("筛选技能", selection: $filter) {
                        ForEach(Filter.allCases, id: \.self) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }
            }
            let visibleGroups = groups.compactMap { group -> (SkillsOverview.SkillGroup, [SkillsOverview.SkillInfo])? in
                let matched = (group.skills ?? []).filter(matchesFilter)
                let hasIssues = !(group.issues ?? []).isEmpty
                guard !matched.isEmpty || (hasIssues && query.isEmpty && filter == .all) else { return nil }
                return (group, matched)
            }
            if anySkill, visibleGroups.isEmpty {
                HStack(spacing: 8) {
                    Text("没有匹配当前筛选条件的技能。")
                        .font(.system(size: Theme.textSm))
                        .foregroundStyle(Theme.muted)
                    Button("清除筛选") {
                        query = ""
                        filter = .all
                    }
                    .buttonStyle(OutlineButtonStyle(compact: true))
                }
            }
            ForEach(Array(visibleGroups.enumerated()), id: \.offset) { _, pair in
                let (group, skills) = pair
                VStack(alignment: .leading, spacing: 6) {
                    Text(group.shared == true ? "用户级（共享）" : group.workspaceName)
                        .font(.system(size: Theme.textSm, weight: .semibold))
                        .foregroundStyle(Theme.fg)
                    ForEach(Array((group.issues ?? []).enumerated()), id: \.offset) { _, issue in
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .font(.system(size: Theme.textXs))
                            .foregroundStyle(Theme.warningText)
                    }
                    ForEach(skills) { skill in
                        skillRow(skill)
                    }
                }
            }
        } else if store.skillsError == nil {
            Text(store.skillsLoaded ? skillsEmptyHint : "加载中…")
                .font(.system(size: Theme.textSm))
                .foregroundStyle(Theme.muted)
        }
    }

    private func revealSkillInFinder(_ path: String) {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            ToastCenter.shared.post("目录不存在：\(path)")
        }
    }

    private func skillRow(_ skill: SkillsOverview.SkillInfo) -> some View {
        let enabled = skill.disabled != true
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(skill.name)
                        .font(.system(size: Theme.textMd, weight: .medium))
                        .foregroundStyle(enabled ? Theme.fg : Theme.muted)
                    if let scope = skill.scope, !scope.isEmpty {
                        StatusPill(title: scope, foreground: Theme.muted)
                    }
                    if !enabled {
                        StatusPill(title: "已禁用", foreground: Theme.warningText)
                    }
                }
                if let description = skill.description, !description.isEmpty {
                    Text(description)
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                        .lineLimit(2)
                }
                Text(skill.path)
                    .font(Theme.monoXs)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(skill.path)
            }
            .opacity(enabled ? 1 : 0.72)
            Spacer()
            GhostButton(.compact) {
                revealSkillInFinder(skill.path)
            } label: {
                Image(systemName: "folder")
            }
            .help("在 Finder 中显示技能目录")
            .accessibilityLabel("在 Finder 中显示技能 \(skill.name)")

            Toggle("启用", isOn: Binding(
                get: { enabled },
                set: { nextEnabled in
                    guard !busySkills.contains(skill.name) else { return }
                    busySkills.insert(skill.name)
                    Task {
                        defer { busySkills.remove(skill.name) }
                        await store.setSkillDisabled(skill.name, disabled: !nextEnabled)
                    }
                },
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .tint(Theme.primaryText)
            .disabled(busySkills.contains(skill.name))
            .help(enabled ? "已启用，关闭将立即禁用该技能" : "已禁用，开启将立即重新启用该技能")
            .accessibilityLabel("启用技能：\(skill.name)")
            SettingsRemoveButton(title: "删除技能：\(skill.name)（不可撤销）") { confirmDelete(skill) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .settingsCardSurface()
    }
}

// MARK: - Client appearance preference (local to the desktop app)

struct SystemAppearanceSection: View {
    var highlighted = false
    @AppStorage(LoomAppearance.storageKey) private var appearance = LoomAppearance.defaultAppearance

    var body: some View {
        SettingsSection("外观") {
            HStack(alignment: .top, spacing: FieldRow.columnSpacing) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("客户端外观主题")
                        .font(.system(size: Theme.textMd, weight: .medium))
                        .foregroundStyle(Theme.fg)
                    Text("默认：深色")
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                }
                .frame(width: FieldRow.labelWidth, alignment: .leading)
                .padding(.top, 6)

                VStack(alignment: .leading, spacing: 5) {
                    Picker("客户端外观主题", selection: $appearance) {
                        ForEach(LoomAppearance.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                    Text("客户端本地偏好，切换后立即生效，不写入 config.yaml。")
                        .font(.system(size: Theme.textXs))
                        .foregroundStyle(Theme.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, highlighted ? 6 : 0)
            .padding(.horizontal, highlighted ? 8 : 0)
            .background(highlighted ? Theme.selection.opacity(0.6) : .clear, in: .rect(cornerRadius: Theme.radiusMd))
            .overlay {
                if highlighted {
                    RoundedRectangle(cornerRadius: Theme.radiusMd)
                        .strokeBorder(Theme.focusRing, lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
            .onChange(of: appearance) { _, next in
                NSApp?.appearance = next.nsAppearance
            }
        }
    }
}

// MARK: - System workspaces (moved near top of System tab)

struct SystemWorkspacesSection: View {
    @Bindable var store: SettingsStore

    var body: some View {
        SettingsSection("工作区") {
            ForEach(store.draft.workspaces) { card in
                workspaceCard(card)
            }
            SettingsAddButton(title: "添加工作区") { store.addWorkspaceCard() }
        }
    }

    private func workspaceCard(_ card: CardDraft) -> some View {
        let name = card.fields["name"]?.textValue ?? ""
        let root = card.fields["root"]?.textValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = name.isEmpty ? "（未命名工作区）" : name
        let rootFieldId = "\(card.id.uuidString):root"
        let rootExists = directoryExists(root)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: Theme.textMd, weight: .semibold))
                    .foregroundStyle(Theme.fg)
                if !root.isEmpty, !rootExists {
                    StatusPill(title: "目录不存在", foreground: Theme.warningText)
                }
                Spacer()
                if !root.isEmpty, rootExists {
                    GhostButton(.compact) {
                        let expanded = (root as NSString).expandingTildeInPath
                        NSWorkspace.shared.open(URL(fileURLWithPath: expanded))
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                    }
                    .help("在 Finder 中打开工作区目录")
                    .accessibilityLabel("在 Finder 中打开 \(title)")
                }
                Button {
                    pickWorkspaceDirectory(for: card)
                } label: {
                    Label("选择目录…", systemImage: "folder")
                }
                .buttonStyle(OutlineButtonStyle(compact: true))
                .help("从 Finder 选择工作区根目录")
                SettingsRemoveButton(title: "移除工作区：\(title)（保存后生效）") {
                    ConfirmCenter.shared.ask(ConfirmRequest(
                        title: "移除工作区「\(title)」？",
                        message: "该工作区将从配置中移除（不会删除本地目录，保存设置后生效）。",
                        confirmTitle: "移除",
                    ) {
                        store.deleteWorkspaceCard(card)
                    })
                }
            }
            FieldRow(
                spec: FieldSpec("name", label: "名称"),
                value: card.fields["name"] ?? .text(""),
                onChange: { store.patchWorkspace(card.id, key: "name", $0) },
            )
            FieldRow(
                spec: FieldSpec("root", label: "根目录", ph: "/path/to/project", required: true),
                value: card.fields["root"] ?? .text(""),
                invalid: store.invalid == rootFieldId,
                errorMessage: store.invalid == rootFieldId ? store.invalidMessage : nil,
                highlighted: store.searchHighlightFieldId == rootFieldId,
                warningNotice: !root.isEmpty && !rootExists ? "本地未找到该目录，请检查路径拼写或点击右上角「选择目录…」。" : nil,
                onChange: { store.patchWorkspace(card.id, key: "root", $0) },
            )
            .id(rootFieldId)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .settingsCardSurface()
    }

    private func directoryExists(_ raw: String) -> Bool {
        guard !raw.isEmpty else { return false }
        let expanded = (raw as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) && isDir.boolValue
    }

    private func pickWorkspaceDirectory(for card: CardDraft) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择工作区目录"
        let currentRoot = card.fields["root"]?.textValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !currentRoot.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (currentRoot as NSString).expandingTildeInPath)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        store.patchWorkspace(card.id, key: "root", .text(url.path))
        let currentName = card.fields["name"]?.textValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if currentName.isEmpty, !url.lastPathComponent.isEmpty {
            store.patchWorkspace(card.id, key: "name", .text(url.lastPathComponent))
        }
    }
}

// MARK: - System dev environment report

struct SystemEnvironmentSection: View {
    @Bindable var store: SettingsStore

    private let envToolColumns = [
        GridItem(.flexible(), spacing: 12, alignment: .leading),
        GridItem(.flexible(), spacing: 12, alignment: .leading),
    ]

    var body: some View {
        SettingsSection("开发环境") {
            if let error = store.environmentError {
                Label("环境检测失败：\(error)", systemImage: "exclamationmark.triangle")
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.errorText)
                Button("重试") { Task { await store.loadEnvironment() } }
                    .buttonStyle(OutlineButtonStyle())
            }
            if let env = store.environment {
                if let tools = env.tools, !tools.isEmpty {
                    LazyVGrid(columns: envToolColumns, alignment: .leading, spacing: 6) {
                        ForEach(tools) { tool in
                            HStack(spacing: 8) {
                                Image(systemName: tool.found == true
                                    ? "checkmark.circle.fill" : "xmark.circle")
                                    .font(.system(size: 11))
                                    .foregroundStyle(tool.found == true ? Theme.successText : Theme.muted)
                                Text(tool.name)
                                    .font(.system(size: Theme.textSm, weight: .medium, design: .monospaced))
                                    .foregroundStyle(Theme.fg)
                                    .frame(minWidth: 74, alignment: .leading)
                                Text(tool.found == true ? (tool.path ?? "") : "未找到")
                                    .font(.system(size: Theme.textXs, design: .monospaced))
                                    .foregroundStyle(Theme.muted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(tool.path ?? "未找到")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .outlinedSurface(Theme.cardSurface, radius: Theme.radiusSm, border: Theme.borderSubtle)
                        }
                    }
                }
                if let dirs = env.dirs, !dirs.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("PATH 来源")
                            .font(.system(size: Theme.textSm, weight: .semibold))
                            .foregroundStyle(Theme.fg)
                        ForEach(dirs) { dir in
                            HStack(spacing: 8) {
                                Text(dir.path)
                                    .font(.system(size: Theme.textXs, design: .monospaced))
                                    .foregroundStyle(Theme.fg)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text([dir.source, dir.status].compactMap(\.self).joined(separator: " · "))
                                    .font(.system(size: Theme.textXs))
                                    .foregroundStyle(Theme.muted)
                            }
                        }
                    }
                }
                if let path = env.effectivePath, !path.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("生效的 PATH")
                                .font(.system(size: Theme.textSm, weight: .semibold))
                                .foregroundStyle(Theme.fg)
                            Spacer()
                            GhostButton(.compact) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(path, forType: .string)
                                ToastCenter.shared.post("已复制生效的 PATH", info: true)
                            } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .help("复制生效的 PATH")
                            .accessibilityLabel("复制生效的 PATH")
                        }
                        Text(path)
                            .font(.system(size: Theme.textXs, design: .monospaced))
                            .foregroundStyle(Theme.muted)
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .outlinedSurface(Theme.bg0, radius: Theme.radiusSm)
                    }
                }
            } else if store.environmentError == nil {
                Text("加载中…")
                    .font(.system(size: Theme.textSm))
                    .foregroundStyle(Theme.muted)
            }
        } trailing: {
            GhostButton {
                Task { await store.loadEnvironment(force: true) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("重新检测")
            .accessibilityLabel("重新检测开发环境")
        }
        .task { await store.loadEnvironment() }
    }
}

private struct SettingsRemoveButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        GhostButton(.compact, hoverColor: Theme.errorText, hoverBackground: Theme.error.opacity(0.12), action: action) {
            Image(systemName: "trash")
        }
        .help(title)
        .accessibilityLabel(title)
    }
}

// MARK: - Summaries (WebUI providerSummary / modelSummary)

private func providerSummary(_ card: ProviderDraft) -> (name: String, meta: String, named: Bool) {
    var p: [String: JSONValue] = [:]
    collectFields(providerAllFields, card.fields, into: &p)
    let name = p["name"]?.stringValue
    let meta = [
        p["type"]?.stringValue ?? "openai",
        p["base_url"]?.stringValue ?? "未配置 API 基础地址",
        "\(card.models.count) 个模型",
    ].joined(separator: " · ")
    return (name ?? "（未命名的提供方）", meta, name != nil)
}

private func modelSummary(_ card: CardDraft) -> (name: String, meta: String, named: Bool) {
    var m: [String: JSONValue] = [:]
    collectFields(modelFields, card.fields, into: &m)
    var parts: [String] = []
    if let window = m["context_window"]?.numberText {
        parts.append("上下文 \(window)")
    }
    if let output = m["max_output_tokens"]?.numberText {
        parts.append("最大输出 \(output)")
    }
    let name = m["name"]?.stringValue
    return (
        name ?? "（未命名模型）",
        parts.isEmpty ? "沿用提供方或全局默认设置" : parts.joined(separator: " · "),
        name != nil,
    )
}
