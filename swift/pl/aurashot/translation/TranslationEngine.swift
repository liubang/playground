import AppKit
import CoreText
import Foundation
import NaturalLanguage
import Security

enum TranslationProvider: String, CaseIterable, Sendable {
    case local
    case openAICompatible

    init?(rawValue: String) {
        switch rawValue {
        case "local": self = .local
        case "openAICompatible", "deepSeek": self = .openAICompatible
        default: return nil
        }
    }

    var displayName: String {
        switch self {
        case .local: "本地 mllm（离线）"
        case .openAICompatible: "OpenAI 兼容 API（云端）"
        }
    }
}

enum TranslationTarget: String, CaseIterable, Sendable {
    case automatic
    case chinese
    case english
    case japanese
    case korean
    case french
    case german
    case spanish

    var displayName: String {
        switch self {
        case .automatic: "中英互译"
        case .chinese: "译为中文"
        case .english: "译为 English"
        case .japanese: "译为日本語"
        case .korean: "译为한국어"
        case .french: "译为 Français"
        case .german: "译为 Deutsch"
        case .spanish: "译为 Español"
        }
    }

    var languageNames: (english: String, chinese: String)? {
        switch self {
        case .automatic: nil
        case .chinese: ("Simplified Chinese", "简体中文")
        case .english: ("English", "英语")
        case .japanese: ("Japanese", "日语")
        case .korean: ("Korean", "韩语")
        case .french: ("French", "法语")
        case .german: ("German", "德语")
        case .spanish: ("Spanish", "西班牙语")
        }
    }

    var instruction: String {
        if let languageNames {
            return "Translate the source into \(languageNames.english)."
        }
        return "If the source is primarily Chinese, translate it into English. Otherwise translate it into Simplified Chinese."
    }
}

enum TranslationContentKind: Sendable {
    case plainText
    case markdownTable
}

enum TranslationError: LocalizedError {
    case emptyInput
    case emptyResult
    case missingAPIKey
    case cloudConsentRequired
    case invalidEndpoint(String)
    case missingModel(String)
    case missingEngine
    case serverStartFailed(String)
    case transport(String)
    case httpError(Int, String)
    case malformedResponse
    case outputTruncated
    case formatProtectionFailed
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .emptyInput: "没有可翻译的内容"
        case .emptyResult: "翻译服务返回了空内容"
        case .missingAPIKey: "请先在设置中填写云端 API Key"
        case .cloudConsentRequired: "请先确认允许将识别文本发送至云端 API"
        case let .invalidEndpoint(value): "翻译服务地址无效：\(value)"
        case let .missingModel(detail): "未找到本地翻译模型。\(detail)"
        case .missingEngine: "未找到 mllm_server，无法启动本地翻译服务"
        case let .serverStartFailed(detail): "本地翻译服务启动失败：\(detail)"
        case let .transport(detail): "翻译请求失败：\(detail)"
        case let .httpError(status, detail): "翻译服务返回 HTTP \(status)：\(detail)"
        case .malformedResponse: "翻译服务返回格式无效"
        case .outputTruncated: "译文超过长度上限，未使用不完整结果"
        case .formatProtectionFailed: "翻译结果破坏了 Markdown 表格结构，已保留原文"
        case let .keychain(status): "API Key 钥匙串操作失败（\(status)）"
        }
    }
}

/// The only secret storage used by the cloud backend. UserDefaults stores
/// provider/model preferences, never the API key itself.
enum TranslationAPIKeyStore {
    private static let defaultService = "cc.liubang.aurashot.translation"
    private static let defaultAccount = "openai-compatible.apiKey"
    private static let legacyAccount = "deepseek.apiKey"

    static func load(
        service: String = defaultService,
        account: String = defaultAccount,
    ) -> String? {
        if let key = read(service: service, account: account) {
            return key
        }
        // Existing users keep working without re-entering their secret. The
        // legacy item is replaced by the generic account on the next save.
        guard account == defaultAccount else { return nil }
        return read(service: service, account: legacyAccount)
    }

    static func save(
        _ key: String,
        service: String = defaultService,
        account: String = defaultAccount,
    ) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try delete(service: service, account: account)
            if account == defaultAccount {
                try delete(service: service, account: legacyAccount)
            }
            return
        }
        try delete(service: service, account: account)
        var attributes = query(service: service, account: account)
        attributes[kSecValueData as String] = Data(trimmed.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw TranslationError.keychain(status) }
        if account == defaultAccount {
            try? delete(service: service, account: legacyAccount)
        }
    }

    private static func read(service: String, account: String) -> String? {
        var request = Self.query(service: service, account: account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let key = String(data: data, encoding: .utf8),
              !key.isEmpty
        else { return nil }
        return key
    }

    private static func delete(service: String, account: String) throws {
        let status = SecItemDelete(query(service: service, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw TranslationError.keychain(status)
        }
    }

    private static func query(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

enum TranslationPrompt: Sendable {
    case standard
    case qwen3
    case hyMT(chineseSource: Bool)

    func messages(text: String, target: TranslationTarget, protected: Bool) -> [[String: String]] {
        switch self {
        case let .hyMT(chineseSource):
            let names = target.languageNames ?? (chineseSource ? ("English", "英语") : ("Simplified Chinese", "简体中文"))
            let instruction = if protected {
                "Translate only the text fields in the following JSON array into \(names.english). Return only the JSON array, preserving the same indices, order and keys. Do not add any fields or explanations."
            } else if chineseSource {
                "将以下文本翻译为\(names.chinese)，注意只需要输出翻译后的结果，不要额外解释："
            } else {
                "Translate the following text into \(names.english). Note that you should only output the translated result without any additional explanation:"
            }
            return [["role": "user", "content": instruction + "\n\n" + text]]
        case .standard, .qwen3:
            let userText = if case .qwen3 = self {
                "/no_think\n" + text
            } else {
                text
            }
            return [
                ["role": "system", "content": Self.system(target: target, protected: protected)],
                ["role": "user", "content": userText],
            ]
        }
    }

    static func isPrimarilyChinese(_ source: String) -> Bool {
        let sample = String(source.prefix(2048)).replacingOccurrences(
            of: #"https?://\S+"#, with: " ", options: [.caseInsensitive, .regularExpression],
        )
        guard sample.range(of: #"\p{Han}"#, options: .regularExpression) != nil else { return false }
        switch NLLanguageRecognizer.dominantLanguage(for: sample) {
        case .simplifiedChinese, .traditionalChinese: return true
        case nil, .undetermined:
            return sample.range(of: #"[\p{Hiragana}\p{Katakana}\p{Hangul}]"#, options: .regularExpression) == nil
        default: return false
        }
    }

    private static func system(target: TranslationTarget, protected: Bool) -> String {
        var prompt = """
        You are a professional translation engine. \(target.instruction)
        Return only the translation, without explanations, notes, or Markdown code fences.
        Preserve meaning, tone, numbers, URLs, identifiers, and line breaks.
        """
        if protected {
            prompt += """

            The user message is a JSON array of {"index": number, "text": string} table text segments.
            Return only a JSON array with the exact same schema, indices, count, and order.
            Translate each text value independently. Do not translate or change any index.
            Do not return Markdown, an object wrapper, explanations, or additional fields.
            """
        }
        return prompt
    }
}

/// One OpenAI-compatible implementation serves both cloud APIs and local mllm.
/// No request/response body is ever logged.
struct OpenAICompatibleTranslationClient: Sendable {
    let baseURL: URL
    let model: String
    let apiKey: String
    let timeout: TimeInterval
    private let prompt: TranslationPrompt

    init(baseURL: URL, model: String, apiKey: String, timeout: TimeInterval, prompt: TranslationPrompt = .standard) {
        self.baseURL = baseURL
        self.model = model
        self.apiKey = apiKey
        self.timeout = timeout
        self.prompt = prompt
    }

    struct LocalModel: Decodable {
        let id: String
        let architecture: String?

        func prompt(for source: String) -> TranslationPrompt {
            switch architecture {
            case "hunyuan-dense": .hyMT(chineseSource: TranslationPrompt.isPrimarilyChinese(source))
            case "qwen3": .qwen3
            // Older mllm servers provided the model ID but no architecture.
            case nil where id.localizedCaseInsensitiveContains("qwen3"): .qwen3
            default: .standard
            }
        }
    }

    private struct LocalModelList: Decodable {
        let data: [LocalModel]
    }

    static func local(baseURL: URL, source: String) async throws -> Self {
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/models"))
        request.timeoutInterval = 5
        let (data, response) = try await send(request)
        let model = try localModel(data: data, response: response)
        return Self(baseURL: baseURL, model: model.id, apiKey: "", timeout: 300, prompt: model.prompt(for: source))
    }

    static func localModel(data: Data, response: URLResponse) throws -> LocalModel {
        try checkStatus(data: data, response: response)
        guard let list = try? JSONDecoder().decode(LocalModelList.self, from: data),
              list.data.count == 1, let model = list.data.first, !model.id.isEmpty
        else { throw TranslationError.malformedResponse }
        return model
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 300
        config.urlCache = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    static func maxTokens(for text: String) -> Int {
        // A translation normally needs no more tokens than its source has
        // characters. Keep headroom for language expansion and JSON syntax,
        // without allowing a short request to generate thousands of tokens.
        min(4096, max(128, text.count + text.count / 2 + 64))
    }

    func translate(text: String, target: TranslationTarget, protected: Bool) async throws -> String {
        let request = try makeRequest(text: text, target: target, protected: protected)
        let (data, response) = try await Self.send(request)
        return try Self.parse(data: data, response: response, protected: protected)
    }

    func makeRequest(text: String, target: TranslationTarget, protected: Bool) throws -> URLRequest {
        var request = URLRequest(url: Self.endpoint(for: baseURL))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model,
            "messages": prompt.messages(text: text, target: target, protected: protected),
            "temperature": 0,
            "max_tokens": Self.maxTokens(for: text),
            "stream": false,
        ])
        return request
    }

    private static func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw TranslationError.transport(error.localizedDescription)
        }
    }

    private static func checkStatus(data: Data, response: URLResponse) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else {
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let message = (object?["error"] as? [String: Any])?["message"] as? String
                ?? String(data: data, encoding: .utf8).map { String($0.prefix(300)) }
                ?? "未知错误"
            throw TranslationError.httpError(status, message)
        }
    }

    static func parse(data: Data, response: URLResponse, protected: Bool = false) throws -> String {
        try checkStatus(data: data, response: response)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]], let choice = choices.first
        else { throw TranslationError.malformedResponse }
        if choice["finish_reason"] as? String == "length" {
            throw protected ? TranslationError.formatProtectionFailed : TranslationError.outputTruncated
        }
        guard let message = choice["message"] as? [String: Any], let content = message["content"] as? String
        else { throw TranslationError.malformedResponse }
        let cleaned = TranslationOutput.clean(content)
        guard !cleaned.isEmpty else { throw TranslationError.emptyResult }
        return cleaned
    }

    static func endpoint(for baseURL: URL) -> URL {
        let path = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path == "chat/completions" || path.hasSuffix("/chat/completions") {
            return baseURL
        }
        if baseURL.lastPathComponent == "v1" {
            return baseURL.appendingPathComponent("chat/completions")
        }
        return baseURL.appendingPathComponent("v1/chat/completions")
    }
}

extension OpenAICompatibleTranslationClient: TranslationEngine {}

private enum TranslationOutput {
    static func clean(_ text: String) -> String {
        var output = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if output.hasPrefix("<think>"), let end = output.range(of: "</think>") {
            output = String(output[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if output.hasPrefix("```"), output.hasSuffix("```"), let first = output.firstIndex(of: "\n") {
            output = String(output[output.index(after: first)...])
            if let end = output.range(of: "```", options: .backwards) {
                output = String(output[..<end.lowerBound])
            }
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Sends only cell text to the LLM. All Markdown syntax stays in a local
/// template, and numbered JSON items make missing/duplicated/reordered
/// translations rejectable before the original table is restored.
struct TranslationProtection {
    private static let structuralPattern = #"(?i)https?://[^\s|<]+|<br\s*/?>|\\\||\||\r\n|\n|\r|---|\d+(?:[.,]\d+)*"#

    private struct Segment {
        let token: String
        let text: String
        let leadingWhitespace: String
        let trailingWhitespace: String
    }

    private let template: String
    private let segments: [Segment]
    let payload: String
    private let signature: [String]
    private let isTable: Bool

    var hasTranslatableSegments: Bool {
        !segments.isEmpty
    }

    var sourceSegments: [String] {
        segments.map(\.text)
    }

    static func make(_ text: String, kind: TranslationContentKind) -> TranslationProtection {
        guard case .markdownTable = kind else {
            return TranslationProtection(
                template: text,
                segments: [],
                payload: text,
                signature: [],
                isTable: false,
            )
        }
        let regex = try! NSRegularExpression(pattern: Self.structuralPattern)
        let source = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: source.length))
        var template = ""
        var segments: [Segment] = []
        let appendText = { (range: NSRange) in
            guard range.length > 0 else { return }
            let raw = source.substring(with: range)
            let leading = raw.prefix(while: { $0.isWhitespace })
            let trailing = raw.reversed().prefix(while: { $0.isWhitespace })
            let core = String(raw.dropFirst(leading.count).dropLast(trailing.count))
            guard core.rangeOfCharacter(from: .letters) != nil else {
                template += raw
                return
            }
            let token = "[[AT\(segments.count)]]"
            segments.append(Segment(
                token: token,
                text: core,
                leadingWhitespace: String(leading),
                trailingWhitespace: String(trailing.reversed()),
            ))
            template += token
        }
        var cursor = 0
        for match in matches {
            appendText(NSRange(location: cursor, length: match.range.location - cursor))
            template += source.substring(with: match.range)
            cursor = NSMaxRange(match.range)
        }
        appendText(NSRange(location: cursor, length: source.length - cursor))
        let items = segments.enumerated().map { index, segment in
            ["index": index, "text": segment.text]
        }
        let data = try! JSONSerialization.data(withJSONObject: items, options: [.sortedKeys, .withoutEscapingSlashes])
        return TranslationProtection(
            template: template,
            segments: segments,
            payload: String(data: data, encoding: .utf8)!,
            signature: matches.map { source.substring(with: $0.range) },
            isTable: true,
        )
    }

    func restore(_ translated: String) throws -> String {
        let cleaned = TranslationOutput.clean(translated)
        guard isTable else {
            guard !cleaned.isEmpty else { throw TranslationError.emptyResult }
            return cleaned
        }
        // Models occasionally surround an otherwise valid array with a short
        // preface. Extract only the outermost array, then apply the same strict
        // index/count/schema and Markdown-structure checks as before.
        let json = if let first = cleaned.firstIndex(of: "["),
                      let last = cleaned.lastIndex(of: "]"),
                      first <= last
        {
            String(cleaned[first ... last])
        } else {
            cleaned
        }
        guard let data = json.data(using: .utf8),
              let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              items.count == segments.count
        else { throw TranslationError.formatProtectionFailed }

        let translations = try items.enumerated().map { position, item in
            guard item.count == 2,
                  let index = item["index"] as? NSNumber,
                  CFGetTypeID(index) != CFBooleanGetTypeID(), index == NSNumber(value: position),
                  let text = item["text"] as? String
            else { throw TranslationError.formatProtectionFailed }
            return text
        }
        return try restoreSegments(translations)
    }

    func restoreSegments(_ translations: [String]) throws -> String {
        guard isTable, translations.count == segments.count else {
            throw TranslationError.formatProtectionFailed
        }
        var restored = template
        for (position, text) in translations.enumerated() {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { throw TranslationError.emptyResult }
            let segment = segments[position]
            guard restored.components(separatedBy: segment.token).count == 2 else {
                throw TranslationError.formatProtectionFailed
            }
            restored = restored.replacingOccurrences(
                of: segment.token,
                with: segment.leadingWhitespace + value + segment.trailingWhitespace,
            )
        }
        guard restored.range(of: #"\[\[AT\d+\]\]"#, options: .regularExpression) == nil else {
            throw TranslationError.formatProtectionFailed
        }
        guard hasSameStructure(as: restored) else {
            throw TranslationError.formatProtectionFailed
        }
        guard !restored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TranslationError.emptyResult
        }
        return restored
    }

    func hasSameStructure(as text: String) -> Bool {
        let regex = try! NSRegularExpression(pattern: Self.structuralPattern)
        let matches = regex.matches(
            in: text,
            range: NSRange(location: 0, length: (text as NSString).length),
        )
        return matches.map { (text as NSString).substring(with: $0.range) } == signature
    }
}

@MainActor
protocol TranslationEngine {
    func translate(text: String, target: TranslationTarget, protected: Bool) async throws -> String
}

@MainActor
final class OpenAICompatibleTranslationEngine: TranslationEngine {
    func translate(text: String, target: TranslationTarget, protected: Bool) async throws -> String {
        let settings = Settings.shared
        guard settings.translationCloudConsent else { throw TranslationError.cloudConsentRequired }
        guard let key = TranslationAPIKeyStore.load(), !key.isEmpty else { throw TranslationError.missingAPIKey }
        guard let baseURL = URL(string: settings.openAIBaseURL),
              let scheme = baseURL.scheme?.lowercased(),
              let host = baseURL.host,
              scheme == "https" || scheme == "http" && ["127.0.0.1", "localhost"].contains(host)
        else { throw TranslationError.invalidEndpoint(settings.openAIBaseURL) }
        return try await OpenAICompatibleTranslationClient(
            baseURL: baseURL,
            model: settings.openAIModel,
            apiKey: key,
            timeout: 120,
        ).translate(text: text, target: target, protected: protected)
    }
}

@MainActor
final class MllmTranslationEngine {
    static let shared = MllmTranslationEngine()
    /// Translation prompts are bounded to small OCR chunks. Keeping the OCR
    /// server's 8192-token reservation here would waste 288 MiB of FP32 KV
    /// cache for Qwen2.5-3B before the first request. Plain-text chunks are
    /// capped separately so prompt + max_tokens stays within this budget.
    nonisolated static let serverContextSize = 4096

    private let server = MllmServerClient.translation
    private var idleTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var warmedModel: String?
    private var warmedTarget: TranslationTarget?
    private var activeRequestCount = 0
    private var memoryPressurePending = false
    private var memoryPressureSource: (any DispatchSourceMemoryPressure)?

    private init() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main,
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor in
                self?.handleMemoryPressure()
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    nonisolated static func shouldPrewarm(provider: TranslationProvider, task: OcrTask, text: String) -> Bool {
        provider == .local && task != .formula
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Starts loading while the user reads the OCR result, then performs one
    /// tiny completion to materialize Metal kernels and the FP16 prefill cache.
    /// A real translation joining an in-flight boot suppresses the extra warm-up
    /// request, so an early click never pays for two completions.
    func prewarm() {
        guard prewarmTask == nil else { return }
        idleTask?.cancel()
        idleTask = nil
        prewarmTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.prewarmTask = nil
                self.scheduleIdleShutdown()
            }
            do {
                try Task.checkCancellation()
                let model = try Self.resolveModel()
                let target = Settings.shared.translationTarget
                if warmedModel == model, warmedTarget == target, await server.isHealthy() {
                    return
                }
                guard !Task.isCancelled, activeRequestCount == 0 else { return }
                try await ensureServer(model: model)
                guard !Task.isCancelled, activeRequestCount == 0 else { return }
                activeRequestCount += 1
                defer { requestDidFinish() }
                let source = "Hello"
                let client = try await OpenAICompatibleTranslationClient.local(baseURL: server.baseURL, source: source)
                _ = try await client.translate(text: source, target: target, protected: false)
                warmedModel = model
                warmedTarget = target
            } catch {
                // Prewarming is opportunistic. The real translation path keeps
                // the existing user-visible model/server error handling.
            }
        }
    }

    /// Cancels an obsolete warm-up when the target changes. An in-flight HTTP
    /// request is disconnected, which also stops server-side generation.
    func cancelPrewarm() {
        let wasPrewarming = prewarmTask != nil
        prewarmTask?.cancel()
        warmedTarget = nil
        guard wasPrewarming, activeRequestCount == 0 else { return }
        idleTask?.cancel()
        idleTask = nil
        server.terminate()
    }

    /// Negotiate the running model once per OCR job, then reuse its request profile for every chunk.
    func withClient<T>(
        source: String,
        target: TranslationTarget,
        _ perform: (OpenAICompatibleTranslationClient) async throws -> T,
    ) async throws -> T {
        idleTask?.cancel()
        idleTask = nil
        // A real request has priority over the opportunistic tiny completion;
        // otherwise an early click can queue behind up to 128 warm-up tokens.
        prewarmTask?.cancel()
        activeRequestCount += 1
        defer { requestDidFinish() }
        let model = try Self.resolveModel()
        try await ensureServer(model: model)
        do {
            let client = try await OpenAICompatibleTranslationClient.local(baseURL: server.baseURL, source: source)
            let translated = try await perform(client)
            warmedModel = model
            warmedTarget = target
            return translated
        } catch let error as TranslationError {
            if case .transport = error {
                server.noteTransportFailure()
            }
            throw error
        }
    }

    private func ensureServer(model: String) async throws {
        let status = server.status
        if status.model != nil, status.model != model {
            warmedModel = nil
            warmedTarget = nil
            server.terminate()
        }
        if await !server.isHealthy() {
            guard let binary = MllmOcrEngine.resolveServer() else { throw TranslationError.missingEngine }
            let started = try await server.startCancellable(binary: binary, model: model, mmproj: "")
            guard started else {
                throw TranslationError.serverStartFailed(server.status.detail.isEmpty ? "未知错误" : server.status.detail)
            }
        }
    }

    static func resolveModel() throws -> String {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let directories = ["Library/Application Support/AuraShot/models", "Models", "models"]
            .map { home.appendingPathComponent($0) }
        return try resolveModel(configured: Settings.shared.translationModelPath, directories: directories)
    }

    nonisolated static func resolveModel(configured: String, directories: [URL]) throws -> String {
        func isModel(_ url: URL) -> Bool {
            guard url.pathExtension.lowercased() == "gguf",
                  !url.deletingPathExtension().lastPathComponent.lowercased().hasSuffix("-mmproj"),
                  FileManager.default.isReadableFile(atPath: url.path)
            else { return false }
            let resolved = url.resolvingSymlinksInPath()
            return (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }

        if !configured.isEmpty {
            guard isModel(URL(fileURLWithPath: configured)) else { throw TranslationError.missingModel(configured) }
            return configured
        }
        let recommended = "Hy-MT3-1.8B-Q8_0.gguf"
        for directory in directories {
            for location in [directory.appendingPathComponent("hy-mt3-1.8b"), directory] {
                let candidate = location.appendingPathComponent(recommended)
                if isModel(candidate) {
                    return candidate.path
                }
            }
        }
        for directory in directories {
            let location = directory.appendingPathComponent("qwen2.5-3b-instruct")
            let files = (try? FileManager.default.contentsOfDirectory(at: location, includingPropertiesForKeys: nil)) ?? []
            let models = files.filter(isModel).sorted { lhs, rhs in
                let a = lhs.lastPathComponent
                let b = rhs.lastPathComponent
                let aIsQ8 = a.localizedCaseInsensitiveContains("q8_0")
                let bIsQ8 = b.localizedCaseInsensitiveContains("q8_0")
                return aIsQ8 == bIsQ8 ? a < b : aIsQ8
            }
            if let model = models.first {
                return model.path
            }
        }
        throw TranslationError.missingModel("请在设置中选择 \(recommended) 或 Qwen2.5/Qwen3 Instruct 的 GGUF 文件")
    }

    private func scheduleIdleShutdown() {
        guard activeRequestCount == 0 else { return }
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000_000)
            guard !Task.isCancelled else { return }
            self?.warmedModel = nil
            self?.warmedTarget = nil
            self?.server.terminate()
            self?.idleTask = nil
        }
    }

    private func requestDidFinish() {
        activeRequestCount -= 1
        if activeRequestCount == 0, memoryPressurePending {
            handleMemoryPressure()
        } else {
            scheduleIdleShutdown()
        }
    }

    private func handleMemoryPressure() {
        prewarmTask?.cancel()
        guard activeRequestCount == 0 else {
            memoryPressurePending = true
            return
        }
        memoryPressurePending = false
        // Keep the cancelled task's identity until its defer clears it. A new
        // prewarm must not start before the old task has finished unwinding.
        idleTask?.cancel()
        idleTask = nil
        warmedModel = nil
        warmedTarget = nil
        server.terminate()
    }
}

@MainActor
enum TranslationService {
    static func translate(
        _ text: String,
        target: TranslationTarget,
        kind: TranslationContentKind,
        provider: TranslationProvider,
    ) async throws -> String {
        let protection = try prepare(text, kind: kind)
        if let protection, !protection.hasTranslatableSegments {
            return text
        }
        switch provider {
        case .local:
            return try await MllmTranslationEngine.shared.withClient(source: text, target: target) { client in
                try await translatePrepared(text, target: target, protection: protection, engine: client)
            }
        case .openAICompatible:
            return try await translatePrepared(
                text, target: target, protection: protection, engine: OpenAICompatibleTranslationEngine(),
            )
        }
    }

    static func translate(
        _ text: String,
        target: TranslationTarget,
        kind: TranslationContentKind,
        engine: any TranslationEngine,
    ) async throws -> String {
        try await translatePrepared(text, target: target, protection: prepare(text, kind: kind), engine: engine)
    }

    private static func prepare(_ text: String, kind: TranslationContentKind) throws -> TranslationProtection? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TranslationError.emptyInput
        }
        return kind == .markdownTable ? TranslationProtection.make(text, kind: kind) : nil
    }

    private static func translatePrepared(
        _ text: String,
        target: TranslationTarget,
        protection: TranslationProtection?,
        engine: any TranslationEngine,
    ) async throws -> String {
        guard let protection else {
            var output = ""
            for chunk in contextBoundedChunks(text) {
                try Task.checkCancellation()
                output += try await translatePlainChunk(chunk, target: target, engine: engine)
            }
            return output
        }

        // Keep the complete structural template local. Batch only extracted
        // text segments, sizing each request from its actual JSON payload so
        // index/escaping overhead cannot exceed the local context budget.
        guard protection.hasTranslatableSegments else { return text }
        var translations: [String] = []
        var group: [String] = []
        for source in protection.sourceSegments {
            try Task.checkCancellation()
            let single = TranslationProtection.make(source, kind: .markdownTable)
            guard requestFitsContext(single.payload) else {
                if !group.isEmpty {
                    translations += try await translateTableGroup(group, target: target, engine: engine)
                    group = []
                }
                var translated = ""
                for chunk in contextBoundedChunks(source) {
                    translated += try await translatePlainChunk(chunk, target: target, engine: engine)
                }
                translations.append(translated)
                continue
            }
            let candidate = group + [source]
            let payload = TranslationProtection.make(
                candidate.joined(separator: "\n"),
                kind: .markdownTable,
            ).payload
            if !group.isEmpty, !requestFitsContext(payload) {
                translations += try await translateTableGroup(group, target: target, engine: engine)
                group = [source]
            } else {
                group = candidate
            }
        }
        if !group.isEmpty {
            translations += try await translateTableGroup(group, target: target, engine: engine)
        }
        return try protection.restoreSegments(translations)
    }

    private static func translatePlainChunk(
        _ chunk: String,
        target: TranslationTarget,
        engine: any TranslationEngine,
    ) async throws -> String {
        let leading = chunk.prefix(while: { $0.isWhitespace })
        let trailing = chunk.reversed().prefix(while: { $0.isWhitespace })
        let core = chunk.dropFirst(leading.count).dropLast(trailing.count)
        guard !core.isEmpty else { return chunk }
        let translated = try await engine.translate(
            text: String(core),
            target: target,
            protected: false,
        )
        return String(leading) + translated + String(trailing.reversed())
    }

    private static func translateTableGroup(
        _ group: [String],
        target: TranslationTarget,
        engine: any TranslationEngine,
    ) async throws -> [String] {
        let recovery = TranslationProtection.make(
            group.joined(separator: "\n"),
            kind: .markdownTable,
        )
        do {
            let translated = try await engine.translate(
                text: recovery.payload,
                target: target,
                protected: true,
            )
            let lines = try recovery.restore(translated).components(separatedBy: "\n")
            guard lines.count == group.count else { throw TranslationError.formatProtectionFailed }
            return lines
        } catch TranslationError.formatProtectionFailed where group.count > 1 {
            // Recover in bounded groups rather than one request per cell.
            var translations: [String] = []
            let subgroupSize = group.count > 8 ? 8 : max(1, group.count / 2)
            for start in stride(from: 0, to: group.count, by: subgroupSize) {
                try Task.checkCancellation()
                let subgroup = Array(group[start ..< min(start + subgroupSize, group.count)])
                translations += try await translateTableGroup(subgroup, target: target, engine: engine)
            }
            return translations
        }
    }

    static func requestFitsContext(_ payload: String) -> Bool {
        // Keep ordinary Latin/CJK chunks large. Complex grapheme clusters can
        // contain many independently tokenized scalars, so use their UTF-8
        // byte count as a conservative upper bound instead of Character.count.
        let promptBudget = payload.unicodeScalars.count == payload.count
            ? payload.count : payload.utf8.count
        return promptBudget + OpenAICompatibleTranslationClient.maxTokens(for: payload) + 256
            <= MllmTranslationEngine.serverContextSize
    }

    private static func contextBoundedChunks(_ text: String) -> [String] {
        let initial = boundedChunks(text, limit: 1200)
        var result: [String] = []
        for chunk in initial {
            var rest = chunk[...]
            while !rest.isEmpty {
                if requestFitsContext(String(rest)) {
                    result.append(String(rest))
                    break
                }
                var low = 1
                var high = rest.count - 1
                var best = 1
                while low <= high {
                    let middle = (low + high) / 2
                    let end = rest.index(rest.startIndex, offsetBy: middle)
                    if requestFitsContext(String(rest[..<end])) {
                        best = middle
                        low = middle + 1
                    } else {
                        high = middle - 1
                    }
                }
                let end = rest.index(rest.startIndex, offsetBy: best)
                result.append(String(rest[..<end]))
                rest = rest[end...]
            }
        }
        return result
    }

    /// Translates Vision blocks as one indexed batch. Newlines and numeric
    /// tokens stay in the local structural template, so the response can be
    /// mapped back to the original geometry without trusting placeholder text.
    static func translateBlocks(
        _ blocks: [String],
        target: TranslationTarget,
        provider: TranslationProvider,
    ) async throws -> [String] {
        guard !blocks.isEmpty else { throw TranslationError.emptyInput }
        let lineCounts = blocks.map { $0.components(separatedBy: "\n").count }
        let translated = try await translate(
            blocks.joined(separator: "\n"),
            target: target,
            kind: .markdownTable,
            provider: provider,
        )
        let lines = translated.components(separatedBy: "\n")
        guard lines.count == lineCounts.reduce(0, +) else {
            throw TranslationError.formatProtectionFailed
        }
        var offset = 0
        return lineCounts.map { count in
            defer { offset += count }
            return lines[offset ..< offset + count].joined(separator: "\n")
        }
    }

    private static func boundedChunks(_ text: String, limit: Int) -> [String] {
        guard text.count > limit else { return [text] }
        var chunks: [String] = []
        var current = ""
        let paragraphs = text.components(separatedBy: "\n")
        for (index, paragraph) in paragraphs.enumerated() {
            let piece = paragraph + (index == paragraphs.count - 1 ? "" : "\n")
            if current.count + piece.count <= limit {
                current += piece
                continue
            }
            if !current.isEmpty {
                chunks.append(current)
                current = ""
            }
            if piece.count <= limit {
                current = piece
            } else {
                var rest = piece[...]
                while !rest.isEmpty {
                    let end = rest.index(rest.startIndex, offsetBy: min(limit, rest.count))
                    chunks.append(String(rest[..<end]))
                    rest = rest[end...]
                }
            }
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }
}

/// Renders translated paragraphs over their original Vision rectangles. The
/// base bitmap remains immutable; comparison and export always use separate
/// original/translated images, and no OCR text is destructively rewritten.
enum InPlaceTranslationRenderer {
    static func render(base: CGImage, blocks: [OcrBlock], translations: [String]) -> CGImage? {
        guard blocks.count == translations.count else { return nil }
        let width = base.width
        let height = base.height
        guard width > 0, height > 0,
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
              )
        else { return nil }
        context.draw(base, in: CGRect(x: 0, y: 0, width: width, height: height))
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)

        for (block, translation) in zip(blocks, translations) {
            let text = translation.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, block.rect.width > 1, block.rect.height > 1 else { continue }
            let raw = CGRect(
                x: block.rect.minX,
                y: CGFloat(height) - block.rect.maxY,
                width: block.rect.width,
                height: block.rect.height,
            )
            let padX = max(2, raw.height * 0.16)
            let padY = max(1, raw.height * 0.08)
            let rect = raw.insetBy(dx: -padX, dy: -padY).intersection(canvas)
            guard !rect.isNull, rect.width > 8, rect.height > 6 else { continue }

            let background = sampleBackground(image: base, rectBottomLeft: raw)
            let luminance = (background.red * 299 + background.green * 587 + background.blue * 114) / 1000
            context.setFillColor(CGColor(
                red: CGFloat(background.red) / 255,
                green: CGFloat(background.green) / 255,
                blue: CGFloat(background.blue) / 255,
                alpha: 1,
            ))
            context.fill(rect)
            let foreground = luminance < 138
                ? CGColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1)
                : CGColor(srgbRed: 0.08, green: 0.10, blue: 0.14, alpha: 1)
            drawFitted(text: text, in: rect, foreground: foreground, context: context)
        }
        return context.makeImage()
    }

    private static func drawFitted(
        text: String,
        in rect: CGRect,
        foreground: CGColor,
        context: CGContext,
    ) {
        let inset = max(2, min(5, rect.height * 0.08))
        let box = rect.insetBy(dx: inset, dy: inset * 0.5)
        guard box.width > 4, box.height > 4 else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = 1

        func attributed(_ size: CGFloat) -> NSAttributedString {
            NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: .medium),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): foreground,
                .paragraphStyle: paragraph,
            ])
        }
        func fits(_ size: CGFloat) -> Bool {
            let string = attributed(size)
            let setter = CTFramesetterCreateWithAttributedString(string)
            let measured = CTFramesetterSuggestFrameSizeWithConstraints(
                setter,
                CFRange(location: 0, length: 0),
                nil,
                CGSize(width: box.width, height: .greatestFiniteMagnitude),
                nil,
            )
            guard measured.height <= box.height + 0.5 else { return false }
            let path = CGPath(rect: box, transform: nil)
            let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
            return CTFrameGetVisibleStringRange(frame).length >= string.length
        }

        let minimum = max(6, min(10, box.height * 0.55))
        var low = minimum
        var high = max(minimum, min(72, box.height))
        var best = minimum
        if fits(minimum) {
            for _ in 0 ..< 10 {
                let middle = (low + high) / 2
                if fits(middle) {
                    best = middle
                    low = middle
                } else {
                    high = middle
                }
            }
        }
        let string = attributed(best)
        let setter = CTFramesetterCreateWithAttributedString(string)
        let path = CGPath(rect: box, transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
        context.saveGState()
        context.clip(to: box)
        context.textMatrix = .identity
        CTFrameDraw(frame, context)
        context.restoreGState()
    }

    private static func sampleBackground(
        image: CGImage,
        rectBottomLeft rect: CGRect,
    ) -> (red: Int, green: Int, blue: Int) {
        let height = CGFloat(image.height)
        let topLeft = CGRect(
            x: rect.minX,
            y: height - rect.maxY,
            width: rect.width,
            height: rect.height,
        )
        let left = max(0, min(CGFloat(image.width - 1), topLeft.minX))
        let right = max(0, min(CGFloat(image.width - 1), topLeft.maxX - 1))
        let top = max(0, min(CGFloat(image.height - 1), topLeft.minY))
        let bottom = max(0, min(CGFloat(image.height - 1), topLeft.maxY - 1))
        let middleX = (left + right) / 2
        let middleY = (top + bottom) / 2
        let points = [
            CGPoint(x: left, y: top), CGPoint(x: middleX, y: top), CGPoint(x: right, y: top),
            CGPoint(x: left, y: middleY), CGPoint(x: right, y: middleY),
            CGPoint(x: left, y: bottom), CGPoint(x: middleX, y: bottom), CGPoint(x: right, y: bottom),
        ]
        let samples = points.map { pixel(image: image, at: $0) }
        let reds = samples.map(\.red).sorted()
        let greens = samples.map(\.green).sorted()
        let blues = samples.map(\.blue).sorted()
        let middle = samples.count / 2
        return (reds[middle], greens[middle], blues[middle])
    }

    private static func pixel(
        image: CGImage,
        at point: CGPoint,
    ) -> (red: Int, green: Int, blue: Int) {
        var bytes = [UInt8](repeating: 255, count: 4)
        guard let crop = image.cropping(to: CGRect(x: point.x, y: point.y, width: 1, height: 1)) else {
            return (255, 255, 255)
        }
        bytes.withUnsafeMutableBytes { buffer in
            guard let address = buffer.baseAddress,
                  let context = CGContext(
                      data: address,
                      width: 1,
                      height: 1,
                      bitsPerComponent: 8,
                      bytesPerRow: 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
                  )
            else { return }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return (Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
    }
}

/// The capture-canvas translation surface. Pressing and holding compares the
/// untouched capture; the context menu owns retranslation and text export.
final class InPlaceTranslationOverlayView: NSView {
    var baseImage: CGImage? {
        didSet { needsDisplay = true }
    }

    var translatedImage: CGImage? {
        didSet { needsDisplay = true }
    }

    var onSwitchTarget: ((TranslationTarget) -> Void)?
    var onCopyText: (() -> Void)?
    var onOpenOcr: (() -> Void)?
    var onExit: (() -> Void)?
    private(set) var comparingOriginal = false {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool {
        true
    }

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with _: NSEvent) {
        if translatedImage != nil {
            comparingOriginal = true
        }
    }

    override func mouseUp(with _: NSEvent) {
        comparingOriginal = false
    }

    override func menu(for _: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.appearance = ShotTheme.appearance
        let header = NSMenuItem(title: "切换目标语言并重新翻译", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for (index, target) in TranslationTarget.allCases.enumerated() {
            let item = NSMenuItem(
                title: target.displayName,
                action: #selector(selectTarget(_:)),
                keyEquivalent: "",
            )
            item.target = self
            item.tag = index
            item.state = target == Settings.shared.translationTarget ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        for (title, action) in [
            ("复制译文文本", #selector(copyText)),
            ("打开高级文字校对", #selector(openOcr)),
            ("退出原位翻译", #selector(exitTranslation)),
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    @objc private func selectTarget(_ sender: NSMenuItem) {
        guard TranslationTarget.allCases.indices.contains(sender.tag) else { return }
        onSwitchTarget?(TranslationTarget.allCases[sender.tag])
    }

    @objc private func copyText() {
        onCopyText?()
    }

    @objc private func openOcr() {
        onOpenOcr?()
    }

    @objc private func exitTranslation() {
        onExit?()
    }

    override func draw(_: NSRect) {
        guard let image = comparingOriginal ? baseImage : translatedImage ?? baseImage,
              let context = NSGraphicsContext.current?.cgContext
        else { return }
        context.saveGState()
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: bounds)
        context.restoreGState()
    }
}
