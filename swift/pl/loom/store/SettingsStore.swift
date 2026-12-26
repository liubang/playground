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
    var draft = SettingsDraft() {
        didSet {
            if !replacingDraft {
                markDirty()
            }
        }
    }

    // Direct bindings and explicit markDirty calls both advance this version.
    // No draft comparison or serialization is needed on the input path.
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
    /// Green flash on the save button after a successful save.
    var flashSave = false
    /// Currently highlighted field after a failed validation
    /// (globals: spec.key; cards: "cardId:key").
    var invalid: String?
    /// Monotonic counter incremented on every `locate(_:)` call so views
    /// re-scroll even when the same field fails validation twice in a row.
    private(set) var locateNonce: Int = 0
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
            cfgPath = envelope.exists ? envelope.path : "\(envelope.path)（尚未创建，保存时写入）"
            dirty = false
            showMsg(envelope.exists ? "" : "首次配置：请先在「模型」页添加至少一个模型提供方")
            // Skip rebuilding the draft when nothing changed: scroll
            // position and expansion state survive a no-op reload.
            if loadState != .loaded || wasDirty || envelope.revision != prevRevision {
                replacingDraft = true
                draft = Self.buildDraft(from: config)
                replacingDraft = false
                loadState = .loaded
            } else {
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

    // MARK: Draft editing helpers (all mark dirty, like setGlobal)

    func setGlobal(_ key: String, _ value: ControlState) {
        draft.globals[key] = value
        markDirty()
    }

    func patchProvider(_ cardId: UUID, key: String, _ value: ControlState) {
        guard let index = draft.providers.firstIndex(where: { $0.id == cardId }) else { return }
        draft.providers[index].fields[key] = value
        markDirty()
    }

    func patchModel(_ cardId: UUID, modelId: UUID, key: String, _ value: ControlState) {
        guard let card = draft.providers.firstIndex(where: { $0.id == cardId }),
              let model = draft.providers[card].models.firstIndex(where: { $0.id == modelId })
        else { return }
        draft.providers[card].models[model].fields[key] = value
        markDirty()
    }

    func addProvider() {
        let card = ProviderDraft(fields: ["type": .text("openai")])
        draft.providers.append(card)
        markDirty()
        openProviderId = card.id
        openModelId = nil
    }

    func deleteProvider(_ card: ProviderDraft) {
        if openProviderId == card.id {
            openModelId = nil
            openProviderId = nil
        }
        draft.providers.removeAll { $0.id == card.id }
        markDirty()
    }

    func addModel(_ card: ProviderDraft) {
        guard let index = draft.providers.firstIndex(where: { $0.id == card.id }) else { return }
        let model = CardDraft()
        draft.providers[index].models.append(model)
        markDirty()
        openProviderId = card.id
        openModelId = model.id
    }

    func deleteModel(_ card: ProviderDraft, modelId: UUID) {
        if openModelId == modelId {
            openModelId = nil
        }
        guard let index = draft.providers.firstIndex(where: { $0.id == card.id }) else { return }
        draft.providers[index].models.removeAll { $0.id == modelId }
        markDirty()
    }

    func addMcpServer() {
        let card = McpDraft()
        draft.mcpServers.append(card)
        markDirty()
        openMcpId = card.id
    }

    func deleteMcpServer(_ card: McpDraft) {
        if openMcpId == card.id {
            openMcpId = nil
        }
        draft.mcpServers.removeAll { $0.id == card.id }
        markDirty()
    }

    func patchMcpName(_ cardId: UUID, _ name: String) {
        guard let index = draft.mcpServers.firstIndex(where: { $0.id == cardId }) else { return }
        draft.mcpServers[index].name = name
        markDirty()
    }

    /// Switching transport keeps both sides' fields (WebUI McpDraft).
    func patchMcpTransport(_ cardId: UUID, _ transport: McpDraft.Transport) {
        guard let index = draft.mcpServers.firstIndex(where: { $0.id == cardId }) else { return }
        draft.mcpServers[index].transport = transport
        markDirty()
    }

    func patchMcp(_ cardId: UUID, key: String, _ value: ControlState) {
        guard let index = draft.mcpServers.firstIndex(where: { $0.id == cardId }) else { return }
        if draft.mcpServers[index].transport == .http {
            draft.mcpServers[index].http[key] = value
        } else {
            draft.mcpServers[index].stdio[key] = value
        }
        markDirty()
    }

    func patchMcpCommon(_ cardId: UUID, key: String, _ value: ControlState) {
        guard let index = draft.mcpServers.firstIndex(where: { $0.id == cardId }) else { return }
        draft.mcpServers[index].common[key] = value
        markDirty()
    }

    func addWorkspaceCard() {
        draft.workspaces.append(CardDraft())
        markDirty()
    }

    func deleteWorkspaceCard(_ card: CardDraft) {
        draft.workspaces.removeAll { $0.id == card.id }
        markDirty()
    }

    func patchWorkspace(_ cardId: UUID, key: String, _ value: ControlState) {
        guard let index = draft.workspaces.firstIndex(where: { $0.id == cardId }) else { return }
        draft.workspaces[index].fields[key] = value
        markDirty()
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
            for modelCard in card.models {
                var m: [String: JSONValue] = [:]
                collectFields(modelFields, modelCard.fields, into: &m)
                if m["name"]?.stringValue?.isEmpty == false {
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
        for field in [defaultModelField, reviewModelField] {
            guard let ref = draft.globals[field.key]?.textValue else { continue }
            let updated = cascadeModelRef(ref, renames: renames)
            if updated != ref {
                draft.globals[field.key] = .text(updated)
                touched.append(field.label ?? field.key)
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
        let cascaded = cascadeProviderRenames()
        if let bad = firstInvalid() {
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
            loadState = .loaded
            dirty = skippedCards > 0 || editVersion != submittedVersion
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
            showMsg("配置文件已被外部修改——请重新加载后再保存", isError: true)
            ToastCenter.shared.post("配置文件已被外部修改——请重新加载后再保存")
        } catch {
            guard !Task.isCancelled else { return }
            showMsg("保存失败：\(error.localizedDescription)", isError: true)
            ToastCenter.shared.post("保存失败：\(error.localizedDescription)")
        }
    }

    // MARK: Secrets

    /// Reveal one stored secret (WebUI ctx.reveal): the plaintext is
    /// fetched on demand; failures surface on the footer status line.
    func reveal(_ ref: SecretRef) async -> String? {
        if (ref.name ?? "").isEmpty, ref.kind == "provider" || ref.kind == "mcp_header" {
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
        } catch {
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
        markDirty()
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
        draft.mcpServers[index].common["auto_review_tools"] = .text(next.joined(separator: "\n"))
        markDirty()
    }

    func reconnectMcpServer(_ name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !mcpReconnecting.contains(trimmed) else { return }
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
    }

    /// force: the user clicked 重新检测 — failures are toasted (WebUI
    /// SectionsTab force load).
    func loadEnvironment(force: Bool = false) async {
        environmentError = nil
        do {
            environment = try await api.metaEnvironment()
        } catch {
            environmentError = error.localizedDescription
            showMsg("环境检测失败：\(error.localizedDescription)", isError: true)
            if force {
                ToastCenter.shared.post("环境报告加载失败：\(error.localizedDescription)")
            }
        }
    }
}
