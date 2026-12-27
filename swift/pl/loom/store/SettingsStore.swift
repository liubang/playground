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

import Foundation

// MARK: - Draft model (settings/draft.ts)

struct CardDraft: Identifiable, Equatable, Sendable {
    let id = UUID()
    var fields: [String: ControlState] = [:]
}

struct ProviderDraft: Identifiable, Equatable, Sendable {
    let id = UUID()
    var fields: [String: ControlState] = [:]
    var models: [CardDraft] = []
}

struct McpDraft: Identifiable, Equatable, Sendable {
    enum Transport: String, Sendable {
        case stdio, http
    }

    let id = UUID()
    var name = ""
    var transport: Transport = .stdio
    var stdio: [String: ControlState] = [:]
    var http: [String: ControlState] = [:]
    var common: [String: ControlState] = [:]
}

struct SettingsDraft: Equatable, Sendable {
    var globals: [String: ControlState] = [:]
    var providers: [ProviderDraft] = []
    var mcpServers: [McpDraft] = []
    var workspaces: [CardDraft] = []
}

/// Validation failure location (SettingsPanel InvalidTarget): the panel
/// switches tab, enters the card, and highlights the field.
struct InvalidTarget: Sendable {
    let msg: String
    let tab: String
    let fieldId: String
    var providerCardId: UUID?
    var modelCardId: UUID?
    var mcpCardId: UUID?
}

/// One searchable entry across all settings tabs and dynamic draft cards (⌘F).
struct SettingsSearchItem: Identifiable, Equatable, Sendable {
    let id: String
    let tabId: String
    let tabLabel: String
    let sectionTitle: String
    let title: String
    let subtitle: String
    let fieldId: String
    var providerCardId: UUID?
    var modelCardId: UUID?
    var mcpCardId: UUID?
}

/// Quick-start templates for adding common model providers without typing boilerplate URLs.
enum ProviderPreset: String, CaseIterable, Identifiable, Sendable {
    case deepseek
    case openai
    case anthropic
    case openrouter
    case ollama

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .deepseek: "DeepSeek"
        case .openai: "OpenAI"
        case .anthropic: "Anthropic"
        case .openrouter: "OpenRouter"
        case .ollama: "Ollama（本地）"
        }
    }

    var defaultName: String {
        rawValue
    }

    var protocolType: String {
        self == .anthropic ? "anthropic" : "openai"
    }

    var baseURL: String {
        switch self {
        case .deepseek: "https://api.deepseek.com/v1"
        case .openai: "https://api.openai.com/v1"
        case .anthropic: "https://api.anthropic.com"
        case .openrouter: "https://openrouter.ai/api/v1"
        case .ollama: "http://127.0.0.1:11434/v1"
        }
    }

    var apiKeyEnv: String {
        switch self {
        case .deepseek: "DEEPSEEK_API_KEY"
        case .openai: "OPENAI_API_KEY"
        case .anthropic: "ANTHROPIC_API_KEY"
        case .openrouter: "OPENROUTER_API_KEY"
        case .ollama: ""
        }
    }

    var starterModels: [String] {
        switch self {
        case .deepseek: ["deepseek-chat", "deepseek-reasoner"]
        case .openai: ["gpt-4.1", "o4-mini"]
        case .anthropic: ["claude-sonnet-4-5"]
        case .openrouter: ["anthropic/claude-sonnet-4.5"]
        case .ollama: ["qwen2.5-coder:32b"]
        }
    }
}

/// Validates Go `time.ParseDuration` syntax (plus `"0"` to disable).
func isValidGoDuration(_ raw: String) -> Bool {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty || text == "0" {
        return true
    }
    var index = text.startIndex
    if text[index] == "+" || text[index] == "-" {
        index = text.index(after: index)
        guard index < text.endIndex else { return false }
    }
    var matchedUnit = false
    let validUnits: Set = ["ns", "us", "µs", "μs", "ms", "s", "m", "h"]
    while index < text.endIndex {
        let numStart = index
        var hasDigit = false
        var hasDot = false
        while index < text.endIndex {
            let ch = text[index]
            if ch.isASCII, ch.isNumber {
                hasDigit = true
                index = text.index(after: index)
            } else if ch == ".", !hasDot {
                hasDot = true
                index = text.index(after: index)
            } else {
                break
            }
        }
        guard hasDigit, index > numStart, index < text.endIndex else { return false }
        let unitStart = index
        while index < text.endIndex {
            let ch = text[index]
            if ch.isASCII && ch.isNumber || ch == "." {
                break
            }
            index = text.index(after: index)
        }
        let unit = String(text[unitStart ..< index])
        guard validUnits.contains(unit) else { return false }
        matchedUnit = true
    }
    return matchedUnit
}

// MARK: - Settings store (SettingsPanel.tsx state machine)

/// The config.yaml graphical editor: fill once on load, edits write the
/// draft directly, collect on save — fields of tabs never opened are
/// never lost by construction. Secrets stay masked in the draft; the
/// server restores them from the file on PUT.
@MainActor
@Observable
final class SettingsStore {
    enum LoadState: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    private let api: APIClient

    private(set) var loadState: LoadState = .idle
    private(set) var revision = ""
    private(set) var origCfg: [String: JSONValue] = [:]
    private(set) var cfgPath = ""
    /// Unadorned filesystem path for Finder reveal / clipboard copy.
    private(set) var cfgRawPath = ""
    private(set) var cfgExists = false
    /// Clean draft snapshot at the last load or save; used to detect true
    /// dirty state, per-tab dirty badges, and instant local discard.
    private(set) var baselineDraft: SettingsDraft?
    var draft = SettingsDraft() {
        didSet {
            if !replacingDraft {
                searchHighlightFieldId = nil
                markDirty()
            }
        }
    }

    // Direct bindings and explicit markDirty calls both advance this version.
    private var editVersion: UInt64 = 0
    private var replacingDraft = false
    private var loadGeneration: UInt64 = 0
    private var mcpStatusGeneration: UInt64 = 0
    private var loadFallbackState: LoadState = .idle
    var dirty = false
    var saving = false
    /// Footer status line (WebUI settings-msg).
    private(set) var msg = ""
    private(set) var msgIsError = false
    /// Fields reported by the server as requiring a service restart after save.
    private(set) var restartPendingFields: [String] = []
    /// Green flash on the save button after a successful save.
    var flashSave = false
    /// Currently highlighted field after a failed validation
    /// (globals: spec.key; cards: "cardId:key").
    var invalid: String?
    /// Human-readable validation message rendered inline beneath the failing field.
    private(set) var invalidMessage: String?
    /// Monotonic counter incremented on every `locate(_:)` call so views
    /// re-scroll even when the same field fails validation twice in a row.
    private(set) var locateNonce: Int = 0
    /// Field briefly highlighted after jumping from cross-tab ⌘F search.
    private(set) var searchHighlightFieldId: String?
    private(set) var searchHighlightNonce: Int = 0
    var activeTab = "providers"
    /// Accordion state survives tab switches (WebUI keeps it in the
    /// panel, which stays mounted while open).
    var openProviderId: UUID?
    var openModelId: UUID?
    var openMcpId: UUID?

    // Runtime (non-config) data for the custom tabs.
    private(set) var skills: SkillsOverview?
    private(set) var skillsLoaded = false
    private(set) var skillsError: String?
    private(set) var mcpStatus: [McpServerStatus] = []
    private(set) var mcpStatusLoading = false
    private(set) var mcpStatusError: String?
    private(set) var mcpReconnecting: Set<String> = []
    private(set) var environment: EnvironmentReport?
    private(set) var environmentError: String?

    /// Config-dependent UI refresh hook (WebUI controller.refreshModelCatalog):
    /// wired by the caller to reload the composer's model catalog.
    var onConfigSaved: (@MainActor () -> Void)?

    init(api: APIClient) {
        self.api = api
    }

    private func showMsg(_ text: String, isError: Bool = false) {
        msg = text
        msgIsError = isError
    }

    func markDirty() {
        editVersion &+= 1
        dirty = true
        invalid = nil
        invalidMessage = nil
    }

    /// True when the draft actually differs from the loaded/saved baseline.
    /// Reverting an edit back to its baseline value clears this automatically
    /// while preserving the low-level `dirty` flag for edit-version tracking.
    var hasUnsavedChanges: Bool {
        guard let baseline = baselineDraft else { return dirty }
        return draft != baseline
    }

    func dismissRestartBanner() {
        restartPendingFields = []
    }

    /// Reverts all unsaved edits locally back to the last loaded/saved baseline.
    func discardDraftChanges() {
        guard !saving, let baseline = baselineDraft else { return }
        replacingDraft = true
        draft = baseline
        replacingDraft = false
        editVersion &+= 1
        dirty = false
        invalid = nil
        invalidMessage = nil
        searchHighlightFieldId = nil
        showMsg("已撤销未保存的修改")
        ToastCenter.shared.post("已撤销未保存的修改", info: true)
    }

    /// Tabs whose draft currently differs from the loaded/saved baseline.
    var dirtyTabs: Set<String> {
        guard let baseline = baselineDraft else { return [] }
        var tabs: Set<String> = []
        if draft.globals[defaultModelField.key] != baseline.globals[defaultModelField.key]
            || draft.providers != baseline.providers
        {
            tabs.insert("providers")
        }
        if draft.mcpServers != baseline.mcpServers {
            tabs.insert("mcp")
        }
        if skillsConfigFields.contains(where: { draft.globals[$0.key] != baseline.globals[$0.key] }) {
            tabs.insert("skills")
        }
        for tab in settingsTabs {
            guard let sections = tab.sections else { continue }
            let globalsChanged = sections.contains { section in
                section.1.contains { draft.globals[$0.key] != baseline.globals[$0.key] }
            }
            if globalsChanged {
                tabs.insert(tab.id)
            }
        }
        if draft.workspaces != baseline.workspaces {
            tabs.insert("system")
        }
        return tabs
    }

    /// All `"provider/model"` references currently configured in the draft, in order.
    var draftModelRefs: [String] {
        var seen = Set<String>()
        var refs: [String] = []
        for card in draft.providers {
            let provider = card.fields["name"]?.textValue.trimmingCharacters(in: .whitespaces) ?? ""
            guard !provider.isEmpty else { continue }
            for model in card.models {
                let modelName = model.fields["name"]?.textValue.trimmingCharacters(in: .whitespaces) ?? ""
                guard !modelName.isEmpty else { continue }
                let ref = "\(provider)/\(modelName)"
                if seen.insert(ref).inserted {
                    refs.append(ref)
                }
            }
        }
        return refs
    }

    /// Provider names in the draft that use the OpenAI protocol (eligible for `image.provider`).
    var draftOpenAIProviderNames: [String] {
        var seen = Set<String>()
        var names: [String] = []
        for card in draft.providers {
            let type = card.fields["type"]?.textValue.trimmingCharacters(in: .whitespaces) ?? ""
            guard type.isEmpty || type == "openai" else { continue }
            let name = card.fields["name"]?.textValue.trimmingCharacters(in: .whitespaces) ?? ""
            if !name.isEmpty, seen.insert(name).inserted {
                names.append(name)
            }
        }
        return names
    }

    var hasConfiguredProvider: Bool {
        draft.providers.contains {
            !($0.fields["name"]?.textValue.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
        }
    }

    var mcpFailureCount: Int {
        mcpStatus.count { $0.connected != true && !($0.error ?? "").isEmpty }
    }

    var mcpConnectedCount: Int {
        mcpStatus.count { $0.connected == true }
    }

    /// Parsed collection names from `knowledge_base.collections` (`name: description` lines).
    var draftKBCollectionNames: [String] {
        let raw = draft.globals["knowledge_base.collections"]?.textValue ?? ""
        var seen = Set<String>()
        var names: [String] = []
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let name = trimmed.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)[0]
                .trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, seen.insert(name).inserted {
                names.append(name)
            }
        }
        return names
    }

    /// True if `name` exists in the last loaded/saved `origCfg["mcp_servers"]`.
    func isMcpServerSaved(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, case let .object(servers)? = origCfg["mcp_servers"] else { return false }
        return servers[trimmed] != nil
    }

    /// True when the MCP card's current draft differs from the saved config on disk.
    func mcpServerConfigChangedFromSaved(_ card: McpDraft) -> Bool {
        let trimmed = card.name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              case let .object(servers)? = origCfg["mcp_servers"],
              case let .object(saved)? = servers[trimmed]
        else { return true }
        var collected: [String: JSONValue] = [:]
        collectFields(mcpCommonFields, card.common, into: &collected)
        collectFields(
            card.transport == .http ? mcpHTTPFields : mcpStdioFields,
            card.transport == .http ? card.http : card.stdio,
            into: &collected,
        )
        return collected != saved
    }

    /// Navigates to a cross-tab search hit, opening its parent card(s) and highlighting it.
    func jumpToSearchItem(_ item: SettingsSearchItem) {
        activeTab = item.tabId
        if let providerCardId = item.providerCardId {
            openModelId = nil
            openProviderId = providerCardId
        }
        if let modelCardId = item.modelCardId {
            openModelId = modelCardId
        }
        if let mcpCardId = item.mcpCardId {
            openMcpId = mcpCardId
        }
        searchHighlightFieldId = item.fieldId
        searchHighlightNonce += 1
        let nonce = searchHighlightNonce
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1800))
            guard let self, searchHighlightNonce == nonce else { return }
            searchHighlightFieldId = nil
        }
    }

    /// Pure cross-tab search across static field specs and dynamic draft cards.
    static func searchItems(query rawQuery: String, draft: SettingsDraft) -> [SettingsSearchItem] {
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        var results: [SettingsSearchItem] = []

        func matches(_ texts: String?...) -> Bool {
            texts.compactMap(\.self).contains { $0.lowercased().contains(q) }
        }

        // Default model on Providers tab.
        if matches(defaultModelField.label, defaultModelField.key, defaultModelField.hint, "模型", "default") {
            results.append(SettingsSearchItem(
                id: "global:\(defaultModelField.key)",
                tabId: "providers", tabLabel: "模型", sectionTitle: "默认模型",
                title: defaultModelField.label ?? defaultModelField.key,
                subtitle: defaultModelField.key,
                fieldId: defaultModelField.key,
            ))
        }

        // Dynamic providers & models.
        for card in draft.providers {
            let provName = card.fields["name"]?.textValue.trimmingCharacters(in: .whitespaces) ?? ""
            let baseURL = card.fields["base_url"]?.textValue.trimmingCharacters(in: .whitespaces) ?? ""
            let displayProv = provName.isEmpty ? "（未命名的提供方）" : provName
            if matches(provName, baseURL, card.fields["type"]?.textValue, "提供方", "provider") {
                results.append(SettingsSearchItem(
                    id: "provider:\(card.id.uuidString)",
                    tabId: "providers", tabLabel: "模型", sectionTitle: "模型提供方",
                    title: displayProv,
                    subtitle: baseURL.isEmpty ? "提供方配置" : baseURL,
                    fieldId: "\(card.id.uuidString):name",
                    providerCardId: card.id,
                ))
            }
            for model in card.models {
                let modelName = model.fields["name"]?.textValue.trimmingCharacters(in: .whitespaces) ?? ""
                guard !modelName.isEmpty else { continue }
                if matches(modelName, "\(provName)/\(modelName)", "model", "模型") {
                    results.append(SettingsSearchItem(
                        id: "model:\(model.id.uuidString)",
                        tabId: "providers", tabLabel: "模型", sectionTitle: displayProv,
                        title: modelName,
                        subtitle: provName.isEmpty ? "模型配置" : "\(provName)/\(modelName)",
                        fieldId: "\(model.id.uuidString):name",
                        providerCardId: card.id,
                        modelCardId: model.id,
                    ))
                }
            }
        }

        // Skills config fields.
        for spec in skillsConfigFields {
            if matches(spec.label, spec.key, spec.hint, "技能", "skills") {
                results.append(SettingsSearchItem(
                    id: "global:\(spec.key)",
                    tabId: "skills", tabLabel: "技能", sectionTitle: "技能设置",
                    title: spec.label ?? spec.key,
                    subtitle: spec.key,
                    fieldId: spec.key,
                ))
            }
        }

        // Dynamic MCP servers.
        for card in draft.mcpServers {
            let name = card.name.trimmingCharacters(in: .whitespaces)
            let target = card.transport == .http
                ? (card.http["url"]?.textValue ?? "")
                : (card.stdio["command"]?.textValue ?? "")
            let display = name.isEmpty ? "（未命名服务器）" : name
            if matches(name, target, card.transport.rawValue, "mcp") {
                results.append(SettingsSearchItem(
                    id: "mcp:\(card.id.uuidString)",
                    tabId: "mcp", tabLabel: "MCP", sectionTitle: "MCP 服务器",
                    title: display,
                    subtitle: target.isEmpty ? card.transport.rawValue : target,
                    fieldId: "\(card.id.uuidString):name",
                    mcpCardId: card.id,
                ))
            }
        }

        // All spec-driven sections.
        for tab in settingsTabs {
            guard let sections = tab.sections else { continue }
            for (sectionTitle, fields) in sections {
                for spec in fields {
                    let optionText = spec.options?.map(\.1).joined(separator: " ")
                    if matches(spec.label, spec.key, spec.hint, sectionTitle, tab.label, optionText) {
                        results.append(SettingsSearchItem(
                            id: "global:\(spec.key)",
                            tabId: tab.id, tabLabel: tab.label, sectionTitle: sectionTitle,
                            title: spec.label ?? spec.key,
                            subtitle: spec.key,
                            fieldId: spec.key,
                        ))
                    }
                }
            }
        }

        // Client-side appearance in System tab.
        if matches("外观", "主题", "深色", "浅色", "appearance", "theme", "dark", "light", "系统") {
            results.append(SettingsSearchItem(
                id: "client:appearance",
                tabId: "system", tabLabel: "系统", sectionTitle: "外观",
                title: "客户端外观主题",
                subtitle: "跟随系统 / 浅色 / 深色（本地偏好）",
                fieldId: "client.appearance",
            ))
        }

        // Workspaces in System tab.
        for card in draft.workspaces {
            let name = card.fields["name"]?.textValue.trimmingCharacters(in: .whitespaces) ?? ""
            let root = card.fields["root"]?.textValue.trimmingCharacters(in: .whitespaces) ?? ""
            let display = name.isEmpty ? (root.isEmpty ? "（未命名工作区）" : root) : name
            if matches(name, root, "工作区", "workspace") {
                results.append(SettingsSearchItem(
                    id: "workspace:\(card.id.uuidString)",
                    tabId: "system", tabLabel: "系统", sectionTitle: "工作区",
                    title: display,
                    subtitle: root.isEmpty ? "工作区配置" : root,
                    fieldId: "\(card.id.uuidString):root",
                ))
            }
        }

        return results
    }

    // MARK: Load (fill)

    /// manual: the user clicked 重新加载 — the result is toasted
    /// (WebUI: '已是最新，配置无变化' / '配置已重新加载').
    func load(manual: Bool = false) async {
        // Saving owns the config baseline; reloads during a save are no-ops.
        guard !saving, !Task.isCancelled else { return }
        loadGeneration &+= 1
        let generation = loadGeneration
        let version = editVersion
        if loadState != .loaded {
            if loadState != .loading {
                loadFallbackState = loadState
            }
            loadState = .loading
        }
        defer {
            if generation == loadGeneration, loadState == .loading {
                loadState = loadFallbackState
            }
        }
        let prevRevision = revision
        let wasDirty = dirty
        do {
            let envelope = try await api.getConfig()
            // Never pair a new baseline with edits made against an older one.
            guard generation == loadGeneration, !saving, !Task.isCancelled,
                  version == editVersion, revision == prevRevision
            else { return }
            let config: [String: JSONValue] = if case let .object(map) = envelope.config {
                map
            } else {
                [:]
            }
            revision = envelope.revision
            origCfg = config
            cfgRawPath = envelope.path
            cfgExists = envelope.exists
            cfgPath = envelope.exists ? envelope.path : "\(envelope.path)（尚未创建，保存时写入）"
            dirty = false
            invalid = nil
            invalidMessage = nil
            if manual || envelope.revision != prevRevision {
                restartPendingFields = []
            }
            showMsg(envelope.exists ? "" : "首次配置：请先在「模型」页添加至少一个模型提供方")
            // Skip rebuilding the draft when nothing changed: scroll
            // position and expansion state survive a no-op reload.
            if loadState != .loaded || wasDirty || envelope.revision != prevRevision {
                replacingDraft = true
                draft = Self.buildDraft(from: config)
                replacingDraft = false
                baselineDraft = draft
                loadState = .loaded
            } else if baselineDraft == nil {
                baselineDraft = draft
            }
            if activeTab == "mcp", manual || envelope.revision != prevRevision {
                await loadMcpStatus()
            }
            guard generation == loadGeneration, !Task.isCancelled else { return }
            if manual {
                ToastCenter.shared.post(
                    envelope.revision == prevRevision ? "已是最新，配置无变化" : "配置已重新加载",
                    info: true,
                )
            }
        } catch {
            guard generation == loadGeneration, !saving, !Task.isCancelled,
                  version == editVersion, revision == prevRevision
            else { return }
            showMsg("配置加载失败：\(error.localizedDescription)", isError: true)
            if manual {
                ToastCenter.shared.post("配置加载失败：\(error.localizedDescription)")
            }
            if loadState != .loaded {
                loadState = .failed(error.localizedDescription)
            }
        }
    }

    /// Internal (not private) so the convert tests can pin the card fill.
    static func buildDraft(from config: [String: JSONValue]) -> SettingsDraft {
        var draft = SettingsDraft()
        for spec in globalFieldSpecs() {
            draft.globals[spec.key] = fillValue(spec, getPath(config, spec.key))
        }
        if case let .array(providers) = config["providers"] {
            draft.providers = providers.compactMap { value in
                guard case let .object(p) = value else { return nil }
                var fields: [String: ControlState] = [:]
                // Dotted keys (reasoning.effort/...) must resolve through
                // the nested object — a literal subscript never finds them
                // and the next save would drop the configured values.
                for spec in providerAllFields {
                    fields[spec.key] = fillValue(spec, getPath(p, spec.key))
                }
                var models: [CardDraft] = []
                if case let .array(items) = p["models"] {
                    models = items.compactMap { item in
                        guard case let .object(m) = item else { return nil }
                        var mf: [String: ControlState] = [:]
                        for spec in modelFields {
                            mf[spec.key] = fillValue(spec, getPath(m, spec.key))
                        }
                        return CardDraft(fields: mf)
                    }
                }
                return ProviderDraft(fields: fields, models: models)
            }
        }
        if case let .object(servers) = config["mcp_servers"] {
            draft.mcpServers = servers
                .sorted { $0.key < $1.key }
                .map { name, value in
                    let srv: [String: JSONValue] = if case let .object(map) = value {
                        map
                    } else {
                        [:]
                    }
                    let fill = { (specs: [FieldSpec]) in
                        specs.reduce(into: [String: ControlState]()) { out, spec in
                            out[spec.key] = fillValue(spec, srv[spec.key])
                        }
                    }
                    return McpDraft(
                        name: name,
                        transport: srv["url"] != nil ? .http : .stdio,
                        stdio: fill(mcpStdioFields),
                        http: fill(mcpHTTPFields),
                        common: fill(mcpCommonFields),
                    )
                }
        }
        if case let .array(workspaces) = config["workspaces"] {
            draft.workspaces = workspaces.compactMap { value in
                guard case let .object(ws) = value else { return nil }
                return CardDraft(fields: [
                    "name": fillValue(FieldSpec("name"), ws["name"]),
                    "root": fillValue(FieldSpec("root"), ws["root"]),
                ])
            }
        }
        return draft
    }

    // MARK: Draft editing helpers (mutating `draft` updates dirty via didSet)

    func setGlobal(_ key: String, _ value: ControlState) {
        draft.globals[key] = value
    }

    func patchProvider(_ cardId: UUID, key: String, _ value: ControlState) {
        guard let index = draft.providers.firstIndex(where: { $0.id == cardId }) else { return }
        draft.providers[index].fields[key] = value
    }

    func patchModel(_ cardId: UUID, modelId: UUID, key: String, _ value: ControlState) {
        guard let card = draft.providers.firstIndex(where: { $0.id == cardId }),
              let model = draft.providers[card].models.firstIndex(where: { $0.id == modelId })
        else { return }
        draft.providers[card].models[model].fields[key] = value
    }

    func addProvider() {
        let card = ProviderDraft(fields: ["type": .text("openai")])
        draft.providers.append(card)
        openProviderId = card.id
        openModelId = nil
    }

    func addProvider(preset: ProviderPreset) {
        let existing = Set(draft.providers.compactMap {
            $0.fields["name"]?.textValue.trimmingCharacters(in: .whitespaces)
        })
        let uniqueName = Self.uniqueName(base: preset.defaultName, existing: existing)
        var fields: [String: ControlState] = [
            "name": .text(uniqueName),
            "type": .text(preset.protocolType),
            "base_url": .text(preset.baseURL),
        ]
        if !preset.apiKeyEnv.isEmpty {
            fields["api_key_env"] = .text(preset.apiKeyEnv)
        }
        let models = preset.starterModels.map { CardDraft(fields: ["name": .text($0)]) }
        let card = ProviderDraft(fields: fields, models: models)
        draft.providers.append(card)
        openProviderId = card.id
        openModelId = nil
    }

    func duplicateProvider(_ card: ProviderDraft) {
        guard let index = draft.providers.firstIndex(where: { $0.id == card.id }) else { return }
        let existing = Set(draft.providers.compactMap {
            $0.fields["name"]?.textValue.trimmingCharacters(in: .whitespaces)
        })
        let baseName = card.fields["name"]?.textValue.trimmingCharacters(in: .whitespaces) ?? ""
        var copiedFields = card.fields
        if !baseName.isEmpty {
            copiedFields["name"] = .text(Self.uniqueName(base: "\(baseName)-copy", existing: existing))
        }
        let copiedModels = card.models.map { CardDraft(fields: $0.fields) }
        let copy = ProviderDraft(fields: copiedFields, models: copiedModels)
        draft.providers.insert(copy, at: index + 1)
        openProviderId = copy.id
        openModelId = nil
    }

    func moveProvider(_ cardId: UUID, by delta: Int) {
        guard let index = draft.providers.firstIndex(where: { $0.id == cardId }) else { return }
        let target = index + delta
        guard draft.providers.indices.contains(target) else { return }
        draft.providers.swapAt(index, target)
    }

    func deleteProvider(_ card: ProviderDraft) {
        if openProviderId == card.id {
            openModelId = nil
            openProviderId = nil
        }
        draft.providers.removeAll { $0.id == card.id }
    }

    func addModel(_ card: ProviderDraft) {
        guard let index = draft.providers.firstIndex(where: { $0.id == card.id }) else { return }
        let model = CardDraft()
        draft.providers[index].models.append(model)
        openProviderId = card.id
        openModelId = model.id
    }

    func duplicateModel(_ card: ProviderDraft, modelId: UUID) {
        guard let pIndex = draft.providers.firstIndex(where: { $0.id == card.id }),
              let mIndex = draft.providers[pIndex].models.firstIndex(where: { $0.id == modelId })
        else { return }
        let source = draft.providers[pIndex].models[mIndex]
        let existing = Set(draft.providers[pIndex].models.compactMap {
            $0.fields["name"]?.textValue.trimmingCharacters(in: .whitespaces)
        })
        let baseName = source.fields["name"]?.textValue.trimmingCharacters(in: .whitespaces) ?? ""
        var copiedFields = source.fields
        if !baseName.isEmpty {
            copiedFields["name"] = .text(Self.uniqueName(base: "\(baseName)-copy", existing: existing))
        }
        let copy = CardDraft(fields: copiedFields)
        draft.providers[pIndex].models.insert(copy, at: mIndex + 1)
        openProviderId = card.id
        openModelId = copy.id
    }

    func moveModel(_ card: ProviderDraft, modelId: UUID, by delta: Int) {
        guard let pIndex = draft.providers.firstIndex(where: { $0.id == card.id }),
              let mIndex = draft.providers[pIndex].models.firstIndex(where: { $0.id == modelId })
        else { return }
        let target = mIndex + delta
        guard draft.providers[pIndex].models.indices.contains(target) else { return }
        draft.providers[pIndex].models.swapAt(mIndex, target)
    }

    private static func uniqueName(base: String, existing: Set<String>) -> String {
        if !existing.contains(base) {
            return base
        }
        var suffix = 2
        while existing.contains("\(base)-\(suffix)") {
            suffix += 1
        }
        return "\(base)-\(suffix)"
    }

    func deleteModel(_ card: ProviderDraft, modelId: UUID) {
        if openModelId == modelId {
            openModelId = nil
        }
        guard let index = draft.providers.firstIndex(where: { $0.id == card.id }) else { return }
        draft.providers[index].models.removeAll { $0.id == modelId }
    }

    func addMcpServer() {
        let card = McpDraft()
        draft.mcpServers.append(card)
        openMcpId = card.id
    }

    func deleteMcpServer(_ card: McpDraft) {
        if openMcpId == card.id {
            openMcpId = nil
        }
        draft.mcpServers.removeAll { $0.id == card.id }
    }

    func patchMcpName(_ cardId: UUID, _ name: String) {
        guard let index = draft.mcpServers.firstIndex(where: { $0.id == cardId }) else { return }
        draft.mcpServers[index].name = name
    }

    /// Switching transport keeps both sides' fields (WebUI McpDraft).
    func patchMcpTransport(_ cardId: UUID, _ transport: McpDraft.Transport) {
        guard let index = draft.mcpServers.firstIndex(where: { $0.id == cardId }) else { return }
        draft.mcpServers[index].transport = transport
    }

    func patchMcp(_ cardId: UUID, key: String, _ value: ControlState) {
        guard let index = draft.mcpServers.firstIndex(where: { $0.id == cardId }) else { return }
        if draft.mcpServers[index].transport == .http {
            draft.mcpServers[index].http[key] = value
        } else {
            draft.mcpServers[index].stdio[key] = value
        }
    }

    func patchMcpCommon(_ cardId: UUID, key: String, _ value: ControlState) {
        guard let index = draft.mcpServers.firstIndex(where: { $0.id == cardId }) else { return }
        draft.mcpServers[index].common[key] = value
    }

    func addWorkspaceCard() {
        draft.workspaces.append(CardDraft())
    }

    func deleteWorkspaceCard(_ card: CardDraft) {
        draft.workspaces.removeAll { $0.id == card.id }
    }

    func patchWorkspace(_ cardId: UUID, key: String, _ value: ControlState) {
        guard let index = draft.workspaces.firstIndex(where: { $0.id == cardId }) else { return }
        draft.workspaces[index].fields[key] = value
    }

    // MARK: Validation (SettingsPanel firstInvalid)

    func firstInvalid() -> InvalidTarget? {
        for tab in settingsTabs {
            for (_, fields) in tab.sections ?? [] {
                for spec in fields {
                    if let error = invalidInput(spec, draft.globals[spec.key] ?? .text("")) {
                        return InvalidTarget(msg: "\(spec.label ?? spec.key)：\(error)", tab: tab.id, fieldId: spec.key)
                    }
                }
            }
        }
        for spec in [defaultModelField] + skillsConfigFields {
            if let error = invalidInput(spec, draft.globals[spec.key] ?? .text("")) {
                return InvalidTarget(
                    msg: "\(spec.label ?? spec.key)：\(error)",
                    tab: spec.key == defaultModelField.key ? "providers" : "skills", fieldId: spec.key,
                )
            }
        }
        for card in draft.providers {
            for spec in providerAllFields {
                if let error = invalidInput(spec, card.fields[spec.key] ?? .text("")) {
                    return InvalidTarget(
                        msg: "\(spec.label ?? spec.key)：\(error)", tab: "providers",
                        fieldId: "\(card.id.uuidString):\(spec.key)", providerCardId: card.id,
                    )
                }
            }
            for model in card.models {
                for spec in modelFields {
                    if let error = invalidInput(spec, model.fields[spec.key] ?? .text("")) {
                        return InvalidTarget(
                            msg: "\(spec.label ?? spec.key)：\(error)", tab: "providers",
                            fieldId: "\(model.id.uuidString):\(spec.key)",
                            providerCardId: card.id, modelCardId: model.id,
                        )
                    }
                }
            }
        }
        for card in draft.mcpServers {
            let fields = card.transport == .http ? mcpHTTPFields : mcpStdioFields
            let states = card.transport == .http ? card.http : card.stdio
            for spec in mcpCommonFields + fields {
                let state = card.common[spec.key] ?? states[spec.key] ?? .text("")
                if let error = invalidInput(spec, state) {
                    return InvalidTarget(
                        msg: "\(spec.label ?? spec.key)：\(error)", tab: "mcp",
                        fieldId: "\(card.id.uuidString):\(spec.key)", mcpCardId: card.id,
                    )
                }
            }
        }
        // Cross-field global checks (catches obvious configuration mistakes before PUT).
        let globalDurationKeys: [(key: String, tab: String, label: String)] = [
            ("runaway.stall_timeout", "limits", "停滞看门狗"),
            ("memory.run_interval", "agent", "流水线间隔"),
            ("memory.min_session_idle", "agent", "会话空闲阈值"),
            ("memory.max_session_age", "agent", "会话最大保留时长"),
            ("sessions.auto_archive_after", "agent", "自动归档"),
            ("sessions.gc_archived_after", "agent", "归档保留时长"),
            ("knowledge_base.timeout", "kb", "请求超时"),
            ("browser.idle_ttl", "system", "空闲 TTL"),
            ("browser.nav_timeout", "system", "导航超时"),
        ]
        for entry in globalDurationKeys {
            let value = draft.globals[entry.key]?.textValue ?? ""
            if !isValidGoDuration(value) {
                return InvalidTarget(
                    msg: "\(entry.label)：请输入合法的 Go 时长（如 30s、15m、1h30m 或 0）",
                    tab: entry.tab,
                    fieldId: entry.key,
                )
            }
        }
        for card in draft.providers {
            for key in ["response_header_timeout", "stream_idle_timeout", "attempt_timeout"] {
                let value = card.fields[key]?.textValue ?? ""
                if !isValidGoDuration(value) {
                    let label = providerAdvFields.first { $0.key == key }?.label ?? key
                    return InvalidTarget(
                        msg: "\(label)：请输入合法的 Go 时长（如 60s、2m 或 0）",
                        tab: "providers",
                        fieldId: "\(card.id.uuidString):\(key)",
                        providerCardId: card.id,
                    )
                }
            }
        }
        for card in draft.mcpServers {
            for key in ["startup_timeout", "tool_timeout"] {
                let value = card.common[key]?.textValue ?? ""
                if !isValidGoDuration(value) {
                    let label = mcpCommonFields.first { $0.key == key }?.label ?? key
                    return InvalidTarget(
                        msg: "\(label)：请输入合法的 Go 时长（如 30s、5m）",
                        tab: "mcp",
                        fieldId: "\(card.id.uuidString):\(key)",
                        mcpCardId: card.id,
                    )
                }
            }
        }
        let triggerText = draft.globals["context.compact_trigger_ratio"]?.textValue
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetText = draft.globals["context.compact_target_ratio"]?.textValue
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !triggerText.isEmpty, !targetText.isEmpty,
           let trigger = Double(triggerText), let target = Double(targetText),
           target >= trigger
        {
            return InvalidTarget(
                msg: "压缩目标比例（\(targetText)）必须低于压缩触发比例（\(triggerText)）",
                tab: "limits",
                fieldId: "context.compact_target_ratio",
            )
        }
        let noticesRaw = draft.globals["context.notice_levels"]?.textValue
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !noticesRaw.isEmpty {
            let levels = noticesRaw
                .split { $0 == "," || $0.isWhitespace }
                .compactMap(Double.init)
            let effectiveTrigger = Double(triggerText) ?? 0.80
            var previous: Double = 0
            for level in levels {
                if level <= previous || level >= effectiveTrigger {
                    return InvalidTarget(
                        msg: "占用提醒档位必须严格递增且低于压缩触发比例（\(effectiveTrigger)）",
                        tab: "limits",
                        fieldId: "context.notice_levels",
                    )
                }
                previous = level
            }
        }
        if draft.globals["knowledge_base.enabled"]?.textValue.trimmingCharacters(in: .whitespacesAndNewlines) == "true" {
            let kbURL = draft.globals["knowledge_base.base_url"]?.textValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if kbURL.isEmpty {
                return InvalidTarget(
                    msg: "启用知识库时必须填写服务地址",
                    tab: "kb",
                    fieldId: "knowledge_base.base_url",
                )
            }
            let kbCollections = draft.globals["knowledge_base.collections"]?.textValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if kbCollections.isEmpty {
                return InvalidTarget(
                    msg: "启用知识库时至少需要配置一个集合",
                    tab: "kb",
                    fieldId: "knowledge_base.collections",
                )
            }
        }
        var namedProviders = 0
        var providerNames = Set<String>()
        for card in draft.providers {
            var p: [String: JSONValue] = [:]
            collectFields(providerAllFields, card.fields, into: &p)
            guard let name = p["name"]?.stringValue, !name.isEmpty else {
                if !p.isEmpty || !card.models.isEmpty {
                    return InvalidTarget(
                        msg: "有一个模型提供方未填写名称", tab: "providers",
                        fieldId: "\(card.id.uuidString):name", providerCardId: card.id,
                    )
                }
                continue
            }
            namedProviders += 1
            if !providerNames.insert(name).inserted {
                return InvalidTarget(
                    msg: "模型提供方「\(name)」名称重复，请修改后再保存", tab: "providers",
                    fieldId: "\(card.id.uuidString):name", providerCardId: card.id,
                )
            }
            if p["base_url"]?.stringValue?.isEmpty != false {
                return InvalidTarget(
                    msg: "模型提供方「\(name)」未填写 API 基础地址", tab: "providers",
                    fieldId: "\(card.id.uuidString):base_url", providerCardId: card.id,
                )
            }
            if p["api_key"] != nil, p["api_key_env"] != nil {
                return InvalidTarget(
                    msg: "模型提供方「\(name)」：API 密钥与密钥环境变量不能同时设置", tab: "providers",
                    fieldId: "\(card.id.uuidString):api_key_env", providerCardId: card.id,
                )
            }
            var namedModels = 0
            var modelNames = Set<String>()
            for modelCard in card.models {
                var m: [String: JSONValue] = [:]
                collectFields(modelFields, modelCard.fields, into: &m)
                if let modelName = m["name"]?.stringValue, !modelName.isEmpty {
                    if !modelNames.insert(modelName).inserted {
                        return InvalidTarget(
                            msg: "模型提供方「\(name)」中模型「\(modelName)」名称重复，请修改后再保存",
                            tab: "providers",
                            fieldId: "\(modelCard.id.uuidString):name",
                            providerCardId: card.id,
                            modelCardId: modelCard.id,
                        )
                    }
                    namedModels += 1
                } else if !m.isEmpty {
                    return InvalidTarget(
                        msg: "模型提供方「\(name)」有一个模型未填写名称", tab: "providers",
                        fieldId: "\(modelCard.id.uuidString):name",
                        providerCardId: card.id, modelCardId: modelCard.id,
                    )
                }
            }
            if namedModels == 0 {
                return InvalidTarget(
                    msg: "模型提供方「\(name)」至少需要配置一个模型", tab: "providers",
                    fieldId: "\(card.id.uuidString):add-model", providerCardId: card.id,
                )
            }
        }
        if namedProviders == 0 {
            return InvalidTarget(
                msg: "请先在「模型」页添加至少一个模型提供方", tab: "providers",
                fieldId: "add-provider",
            )
        }
        var mcpNames = Set<String>()
        for card in draft.mcpServers {
            var srv: [String: JSONValue] = [:]
            collectFields(mcpCommonFields, card.common, into: &srv)
            collectFields(
                card.transport == .http ? mcpHTTPFields : mcpStdioFields,
                card.transport == .http ? card.http : card.stdio,
                into: &srv,
            )
            let name = card.name.trimmingCharacters(in: .whitespaces)
            if name.isEmpty {
                if !srv.isEmpty {
                    return InvalidTarget(
                        msg: "有一个 MCP 服务器缺少名称", tab: "mcp",
                        fieldId: "\(card.id.uuidString):name", mcpCardId: card.id,
                    )
                }
                continue
            }
            if !mcpNames.insert(name).inserted {
                return InvalidTarget(
                    msg: "MCP 服务器 \"\(name)\" 名称重复，请修改名称后再保存", tab: "mcp",
                    fieldId: "\(card.id.uuidString):name", mcpCardId: card.id,
                )
            }
            if card.transport == .stdio, srv["command"]?.stringValue?.isEmpty != false {
                return InvalidTarget(
                    msg: "MCP 服务器 \"\(name)\" 缺少命令", tab: "mcp",
                    fieldId: "\(card.id.uuidString):command", mcpCardId: card.id,
                )
            }
            if card.transport == .http, srv["url"]?.stringValue?.isEmpty != false {
                return InvalidTarget(
                    msg: "MCP 服务器 \"\(name)\" 缺少 URL", tab: "mcp",
                    fieldId: "\(card.id.uuidString):url", mcpCardId: card.id,
                )
            }
        }
        for card in draft.workspaces {
            var ws: [String: JSONValue] = [:]
            collectFields([FieldSpec("name"), FieldSpec("root")], card.fields, into: &ws)
            if ws["root"] == nil, let name = ws["name"]?.stringValue {
                return InvalidTarget(
                    msg: "工作区 \"\(name)\" 缺少根目录", tab: "system",
                    fieldId: "\(card.id.uuidString):root",
                )
            }
        }
        return nil
    }

    /// Locate the failing field: switch tab + enter the card (WebUI
    /// locate); the view scrolls the field into view by its anchor id.
    func locate(_ target: InvalidTarget) {
        activeTab = target.tab
        if let providerCardId = target.providerCardId {
            openModelId = nil
            openProviderId = providerCardId
        }
        if let modelCardId = target.modelCardId {
            openModelId = modelCardId
        }
        if let mcpCardId = target.mcpCardId {
            openMcpId = mcpCardId
        }
        invalid = target.fieldId
        invalidMessage = target.msg
        locateNonce += 1
    }

    // MARK: Save

    /// A provider rename strands every name-based reference (default
    /// model, image provider) on the old name. Detect renames by
    /// endpoint — the same rule the server uses to restore masked keys
    /// — and rewrite the references in the draft before validation and
    /// collection, so the save cannot dangle them. Returns the labels
    /// of the references it rewrote.
    private func cascadeProviderRenames() -> [String] {
        var old: [(name: String, baseURL: String)] = []
        if case let .array(providers) = origCfg["providers"] {
            for value in providers {
                guard case let .object(p) = value, let name = p["name"]?.stringValue
                else { continue }
                old.append((name, p["base_url"]?.stringValue ?? ""))
            }
        }
        let new: [(name: String, baseURL: String)] = draft.providers.compactMap { card in
            let name = card.fields["name"]?.textValue.trimmingCharacters(in: .whitespaces) ?? ""
            guard !name.isEmpty else { return nil }
            return (name, card.fields["base_url"]?.textValue.trimmingCharacters(in: .whitespaces) ?? "")
        }
        let renames = detectProviderRenames(old: old, new: new)
        guard !renames.isEmpty else { return [] }
        var touched: [String] = []
        let modelRefKeys: [(key: String, label: String)] = [
            (defaultModelField.key, defaultModelField.label ?? defaultModelField.key),
            (reviewModelField.key, reviewModelField.label ?? reviewModelField.key),
            ("subagent.model", "子代理模型"),
            ("memory.extract_model", "记忆提取模型"),
            ("memory.consolidation_model", "记忆整理模型"),
            ("sessions.title_model", "会话标题模型"),
        ]
        replacingDraft = true
        defer { replacingDraft = false }
        for field in modelRefKeys {
            guard let ref = draft.globals[field.key]?.textValue else { continue }
            let updated = cascadeModelRef(ref, renames: renames)
            if updated != ref {
                draft.globals[field.key] = .text(updated)
                touched.append(field.label)
            }
        }
        if let imageProvider = draft.globals["image.provider"]?.textValue,
           let updated = renames[imageProvider]
        {
            draft.globals["image.provider"] = .text(updated)
            touched.append("图像凭证提供方")
        }
        return touched
    }

    private func applyMsg(_ result: PutConfigResult) -> String {
        guard let applied = result.applied else { return "已保存" }
        var parts: [String] = []
        if let immediate = applied.immediate, !immediate.isEmpty {
            parts.append("立即生效：" + immediate.joined(separator: ", "))
        }
        if let nextTurn = applied.nextTurn, !nextTurn.isEmpty {
            parts.append("下一轮生效：" + nextTurn.joined(separator: ", "))
        }
        if let restart = applied.restart, !restart.isEmpty {
            parts.append("重启后生效：" + restart.joined(separator: ", "))
        }
        return parts.isEmpty ? "已保存（无变更）" : "已保存 — " + parts.joined(separator: "；")
    }

    func save() async {
        if saving || Task.isCancelled {
            return
        } // Repeated saves are ignored, not queued with an obsolete revision.
        saving = true
        defer { saving = false }
        let globalsBeforeCascade = draft.globals
        let cascaded = cascadeProviderRenames()
        func restoreCascadedGlobalsIfUnedited(_ expectedVersion: UInt64) {
            guard !cascaded.isEmpty, editVersion == expectedVersion else { return }
            replacingDraft = true
            draft.globals = globalsBeforeCascade
            replacingDraft = false
        }
        if let bad = firstInvalid() {
            restoreCascadedGlobalsIfUnedited(editVersion)
            locate(bad)
            showMsg(bad.msg, isError: true)
            ToastCenter.shared.post(bad.msg)
            return
        }
        // Capture after rename cascading and validation, before any suspension.
        let submittedDraft = draft
        let submittedVersion = editVersion
        let submittedRevision = revision
        let baseline = origCfg
        var cfg: [String: JSONValue] = [:]
        var skippedCards = 0
        for spec in globalFieldSpecs() {
            let state = submittedDraft.globals[spec.key]
                ?? (spec.type == .bool || spec.type == .flagList ? .flag(false) : .text(""))
            collectValue(spec, state, into: &cfg)
        }
        var providers: [JSONValue] = []
        for card in submittedDraft.providers {
            var p: [String: JSONValue] = [:]
            collectFields(providerAllFields, card.fields, into: &p)
            var models: [JSONValue] = []
            for modelCard in card.models {
                var m: [String: JSONValue] = [:]
                collectFields(modelFields, modelCard.fields, into: &m)
                if m["name"] != nil {
                    models.append(.object(m))
                } else if !m.isEmpty {
                    skippedCards += 1
                }
            }
            if !models.isEmpty {
                p["models"] = .array(models)
            }
            if p["name"] != nil {
                providers.append(.object(p))
            } else if !p.isEmpty {
                skippedCards += 1
            }
        }
        if !providers.isEmpty {
            cfg["providers"] = .array(providers)
        }
        var servers: [String: JSONValue] = [:]
        for card in submittedDraft.mcpServers {
            let name = card.name.trimmingCharacters(in: .whitespaces)
            if name.isEmpty {
                continue
            }
            var srv: [String: JSONValue] = [:]
            collectFields(mcpCommonFields, card.common, into: &srv)
            collectFields(
                card.transport == .http ? mcpHTTPFields : mcpStdioFields,
                card.transport == .http ? card.http : card.stdio,
                into: &srv,
            )
            if servers[name] != nil {
                skippedCards += 1
            }
            servers[name] = .object(srv)
        }
        if !servers.isEmpty {
            cfg["mcp_servers"] = .object(servers)
        }
        var wss: [JSONValue] = []
        for card in submittedDraft.workspaces {
            var ws: [String: JSONValue] = [:]
            collectFields([FieldSpec("name"), FieldSpec("root")], card.fields, into: &ws)
            if ws["root"] != nil {
                wss.append(.object(ws))
            } else if ws["name"] != nil {
                skippedCards += 1
            }
        }
        if !wss.isEmpty {
            cfg["workspaces"] = .array(wss)
        }
        preserveUnmanaged(&cfg, orig: baseline)
        // A PUT invalidates every earlier GET, regardless of completion order.
        loadGeneration &+= 1
        if loadState == .loading {
            loadState = loadFallbackState
        }
        if skippedCards > 0 {
            ToastCenter.shared.post("\(skippedCards) 张卡片因缺少必填字段（名称/根目录）未被保存")
        }
        showMsg("正在保存…（MCP 变更需要建立连接，可能需要几秒）")
        do {
            let result = try await api.putConfig(revision: submittedRevision, config: .object(cfg))
            try Task.checkCancellation()
            revision = result.revision ?? submittedRevision
            let pathExtraChanged = getPath(cfg, "tools.path_extra") != getPath(baseline, "tools.path_extra")
            let mcpChanged = cfg["mcp_servers"] != baseline["mcp_servers"]
            origCfg = cfg
            baselineDraft = submittedDraft
            cfgExists = true
            if !cfgRawPath.isEmpty {
                cfgPath = cfgRawPath
            }
            loadState = .loaded
            dirty = skippedCards > 0 || editVersion != submittedVersion
            restartPendingFields = result.applied?.restart ?? []
            var success = applyMsg(result)
            if !cascaded.isEmpty {
                success += "；已同步更新引用：" + cascaded.joined(separator: "、")
            }
            showMsg(
                skippedCards > 0 ? "\(success)；\(skippedCards) 张卡片未保存（缺少必填字段或名称重复）" : success,
                isError: skippedCards > 0,
            )
            ToastCenter.shared.post(success, info: true)
            flashSave = true
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1300))
                self?.flashSave = false
            }
            if mcpChanged || activeTab == "mcp" {
                await loadMcpStatus()
            }
            if pathExtraChanged {
                await loadEnvironment()
            }
            onConfigSaved?()
        } catch let LoomAPIError.http(_, code, _) where code == "config_conflict" {
            guard !Task.isCancelled else { return }
            restoreCascadedGlobalsIfUnedited(submittedVersion)
            showMsg("配置文件已被外部修改——请重新加载后再保存", isError: true)
            ToastCenter.shared.post("配置文件已被外部修改——请重新加载后再保存")
        } catch {
            guard !Task.isCancelled else { return }
            restoreCascadedGlobalsIfUnedited(submittedVersion)
            showMsg("保存失败：\(error.localizedDescription)", isError: true)
            ToastCenter.shared.post("保存失败：\(error.localizedDescription)")
        }
    }

    // MARK: Secrets

    /// Reveal one stored secret (WebUI ctx.reveal): the plaintext is
    /// fetched on demand; failures surface on the footer status line.
    func reveal(_ ref: SecretRef) async -> String? {
        if (ref.name ?? "").isEmpty,
           ref.kind == "provider" || ref.kind == "mcp_header" || ref.kind == "mcp_env"
        {
            showMsg("请先填写名称并保存配置后再查看", isError: true)
            ToastCenter.shared.post("请先填写名称并保存配置后再查看")
            return nil
        }
        do {
            return try await api.revealSecret(ref)
        } catch let LoomAPIError.http(status, _, _) where status == 404 {
            showMsg("此处没有已保存的密钥（请先保存配置）", isError: true)
            ToastCenter.shared.post("此处没有已保存的密钥（请先保存配置）")
            return nil
        } catch {
            showMsg("查看密钥失败：\(error.localizedDescription)", isError: true)
            ToastCenter.shared.post("查看密钥失败：\(error.localizedDescription)")
            return nil
        }
    }

    // MARK: Runtime data (skills / mcp / packs / environment)

    /// force: the user clicked the rescan button — the discovery
    /// result is toasted (WebUI SkillsTab force load).
    func loadSkills(force: Bool = false) async {
        skillsError = nil
        do {
            let overview = try await api.listSkills()
            skills = overview
            skillsLoaded = true
            if force {
                let groups = overview.groups ?? []
                let total = groups.reduce(0) { $0 + ($1.skills ?? []).count }
                let issues = groups.reduce(0) { $0 + ($1.issues ?? []).count }
                ToastCenter.shared.post(
                    "发现 \(total) 个 skill" + (issues > 0 ? "，\(issues) 个加载失败" : ""),
                    info: issues == 0,
                )
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            skillsError = error.localizedDescription
            showMsg("技能加载失败：\(error.localizedDescription)", isError: true)
            if force {
                ToastCenter.shared.post("技能扫描失败：\(error.localizedDescription)")
            }
        }
    }

    /// The disable endpoint rewrote the config file: sync revision and
    /// skills.disabled into the baseline, or a later settings save will
    /// 409-conflict / roll the disabled list back (WebUI onDisabledChanged).
    func setSkillDisabled(_ name: String, disabled: Bool) async {
        do {
            let result = try await api.setSkillDisabled(name, disabled: disabled)
            if let rev = result.revision {
                revision = rev
            }
            if let disabled = result.disabled {
                setPath(&origCfg, "skills.disabled", .array(disabled.map { .string($0) }))
            }
            ToastCenter.shared.post(disabled ? "已禁用 \(name)（立即生效）" : "已启用 \(name)", info: true)
            await loadSkills()
        } catch {
            showMsg("更新技能状态失败：\(error.localizedDescription)", isError: true)
            ToastCenter.shared.post((disabled ? "禁用失败：" : "启用失败：") + error.localizedDescription)
        }
    }

    func deleteSkill(path: String, name: String) async {
        do {
            try await api.deleteSkill(path: path)
            // Deleting a skill removes its directory, not config.yaml. Keep
            // the unsaved draft and revision intact while refreshing the list.
            await loadSkills()
            if skillsError == nil {
                ToastCenter.shared.post("已删除 \(name)", info: true)
            }
        } catch {
            showMsg("删除技能失败：\(error.localizedDescription)", isError: true)
            ToastCenter.shared.post("删除技能失败：\(error.localizedDescription)")
        }
    }

    func loadMcpStatus() async {
        mcpStatusGeneration &+= 1
        let generation = mcpStatusGeneration
        mcpStatusLoading = true
        mcpStatusError = nil
        defer {
            if mcpStatusGeneration == generation {
                mcpStatusLoading = false
            }
        }
        do {
            let servers = try await api.listMcpServers()
            guard mcpStatusGeneration == generation, !Task.isCancelled else { return }
            mcpStatus = servers
        } catch is CancellationError {
            return
        } catch {
            // Switching away from the MCP tab cancels .task (surfaced by
            // URLSession as transport "cancelled"); ignore stale/cancelled loads.
            guard mcpStatusGeneration == generation, !Task.isCancelled else { return }
            mcpStatusError = error.localizedDescription
        }
    }

    // MARK: MCP auto-review allowlist editing (auto_review_tools listText)

    func setMcpToolAutoReview(_ cardId: UUID, tool: String, enabled: Bool) {
        guard let index = draft.mcpServers.firstIndex(where: { $0.id == cardId }) else { return }
        let current = draft.mcpServers[index].common["auto_review_tools"]?.textValue ?? ""
        draft.mcpServers[index].common["auto_review_tools"] = .text(
            togglingMcpAutoReview(current, tool: tool, enabled: enabled),
        )
    }

    func setMcpToolDisabled(_ cardId: UUID, tool: String, disabled: Bool) {
        guard let index = draft.mcpServers.firstIndex(where: { $0.id == cardId }) else { return }
        let current = draft.mcpServers[index].common["disabled_tools"]?.textValue ?? ""
        draft.mcpServers[index].common["disabled_tools"] = .text(
            togglingMcpAutoReview(current, tool: tool, enabled: disabled),
        )
    }

    /// enabled=true adds `tools` to the allowlist; enabled=false clears it.
    func setMcpAutoReviewSelection(_ cardId: UUID, tools: [String], enabled: Bool) {
        guard let index = draft.mcpServers.firstIndex(where: { $0.id == cardId }) else { return }
        let current = mcpListTextItems(draft.mcpServers[index].common["auto_review_tools"]?.textValue ?? "")
        let next: [String]
        if enabled {
            var seen = Set(current)
            next = current + tools.filter { !$0.isEmpty && seen.insert($0).inserted }
        } else {
            next = []
        }
        let nextText = next.joined(separator: "\n")
        let currentText = draft.mcpServers[index].common["auto_review_tools"]?.textValue ?? ""
        guard next != current || nextText != currentText else { return }
        draft.mcpServers[index].common["auto_review_tools"] = .text(nextText)
    }

    func reconnectMcpServer(_ name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !mcpReconnecting.contains(trimmed) else { return }
        let wasLoadingAll = mcpStatusLoading
        mcpReconnecting.insert(trimmed)
        // Invalidate any in-flight status GET so a pre-reconnect snapshot
        // cannot overwrite the fresh status returned by reconnect below.
        mcpStatusGeneration &+= 1
        mcpStatusLoading = false
        mcpStatusError = nil
        defer { mcpReconnecting.remove(trimmed) }
        do {
            let status = try await api.reconnectMcpServer(trimmed)
            if let index = mcpStatus.firstIndex(where: { $0.name == trimmed }) {
                mcpStatus[index] = status
            } else {
                mcpStatus.append(status)
                mcpStatus.sort { $0.name < $1.name }
            }
            if status.connected == true {
                ToastCenter.shared.post("MCP 服务器 \(trimmed) 已连接", info: true)
            } else {
                ToastCenter.shared.post("MCP 服务器 \(trimmed) 连接失败：\(status.error ?? "原因未知")")
            }
        } catch {
            let message = error.localizedDescription
            if message.contains("unknown mcp server") {
                ToastCenter.shared.post("该服务器不在已保存的配置中（改名或新增后请先保存）")
            } else {
                showMsg("重新连接失败：\(message)", isError: true)
                ToastCenter.shared.post("重新连接失败：\(message)")
            }
        }
        // If we cancelled an in-flight full status fetch, reload sibling servers regardless of outcome.
        if wasLoadingAll, draft.mcpServers.count > 1 {
            await loadMcpStatus()
        }
    }

    /// force: the user clicked 重新检测 — failures are toasted (WebUI
    /// SectionsTab force load).
    func loadEnvironment(force: Bool = false) async {
        environmentError = nil
        do {
            environment = try await api.metaEnvironment()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            environmentError = error.localizedDescription
            showMsg("环境检测失败：\(error.localizedDescription)", isError: true)
            if force {
                ToastCenter.shared.post("环境报告加载失败：\(error.localizedDescription)")
            }
        }
    }
}
