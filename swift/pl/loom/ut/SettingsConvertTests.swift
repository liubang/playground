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

@testable import Loom
import XCTest

/// Config requests remain suspended until the test supplies a response.
private final class SettingsRequestProtocol: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var controls: [String: SettingsRequests] = [:]
    private let responseLock = NSRecursiveLock()
    private var stopped = false

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.lock.lock()
        let control = Self.controls[request.url!.host!]
        Self.lock.unlock()
        if request.url!.path == "/v1/config" {
            if let control {
                control.receive(RequestControl(self))
            } else {
                complete("{}", status: 500)
            }
        } else {
            complete(#"{"servers":[]}"#)
        }
    }

    func requestSnapshot() -> URLRequest {
        responseLock.lock()
        defer { responseLock.unlock() }
        return request
    }

    func complete(_ body: String, status: Int = 200) {
        responseLock.lock()
        defer { responseLock.unlock() }
        guard !stopped else { return }
        stopped = true
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"],
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        responseLock.lock()
        stopped = true
        responseLock.unlock()
    }
}

/// Only locked request snapshots and replies cross the test's concurrency boundary.
private struct RequestControl: @unchecked Sendable {
    private let transport: SettingsRequestProtocol

    init(_ transport: SettingsRequestProtocol) {
        self.transport = transport
    }

    var request: URLRequest {
        transport.requestSnapshot()
    }

    func reply(_ body: String, status: Int = 200) {
        transport.complete(body, status: status)
    }
}

private final class SettingsRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var expected: [(String, XCTestExpectation)] = []
    private var received: [RequestControl] = []
    private let host = "settings-\(UUID().uuidString.lowercased()).test"
    private var session: URLSession?

    func makeAPI() -> APIClient {
        SettingsRequestProtocol.lock.lock()
        SettingsRequestProtocol.controls[host] = self
        SettingsRequestProtocol.lock.unlock()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SettingsRequestProtocol.self]
        let session = URLSession(configuration: config)
        self.session = session
        return APIClient(baseURL: URL(string: "http://\(host)")!, token: "test", session: session)
    }

    func close() {
        session?.invalidateAndCancel()
        SettingsRequestProtocol.lock.lock()
        SettingsRequestProtocol.controls.removeValue(forKey: host)
        SettingsRequestProtocol.lock.unlock()
    }

    func expect(_ method: String) -> XCTestExpectation {
        let expectation = XCTestExpectation(description: "config \(method)")
        lock.lock()
        expected.append((method, expectation))
        lock.unlock()
        return expectation
    }

    func receive(_ request: RequestControl) {
        lock.lock()
        let index = received.count
        received.append(request)
        let entry = index < expected.count ? expected[index] : nil
        lock.unlock()
        guard let entry else {
            XCTFail("Unexpected config request")
            request.reply("{}", status: 500)
            return
        }
        XCTAssertEqual(request.request.httpMethod, entry.0)
        entry.1.fulfill()
    }

    func request(_ index: Int) -> URLRequest {
        lock.lock()
        defer { lock.unlock() }
        return received[index].request
    }

    func reply(_ index: Int, _ body: String, status: Int = 200) {
        lock.lock()
        let request = received[index]
        lock.unlock()
        request.reply(body, status: status)
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return received.count
    }
}

/// Fill/collect round-trip semantics for the settings panel's spec
/// engine (ports of the WebUI settings/convert.ts + cfgpath.ts rules):
/// blank = key not written; every field type maps config values to raw
/// control state and back.
final class SettingsConvertTests: XCTestCase {
    // MARK: Request ordering

    private let initialConfig = #"{"path":"/tmp/settings.yaml","exists":true,"revision":"r1","config":{"providers":[{"name":"provider","base_url":"https://example.com","models":[{"name":"model"}]}],"default":"provider/model","limits":{"max_tokens":100},"future_section":{"keep":true}}}"#

    @MainActor
    private func loadedStore(_ requests: SettingsRequests) async -> SettingsStore {
        let store = SettingsStore(api: requests.makeAPI())
        let arrival = requests.expect("GET")
        let task = Task { await store.load() }
        await fulfillment(of: [arrival], timeout: 2)
        requests.reply(0, initialConfig)
        await task.value
        XCTAssertEqual(store.revision, "r1")
        return store
    }

    private func putBody(_ requests: SettingsRequests, _ index: Int) throws -> JSONValue {
        let request = requests.request(index)
        let data: Data
        if let body = request.httpBody {
            data = body
        } else {
            let stream = try XCTUnwrap(request.httpBodyStream)
            stream.open()
            defer { stream.close() }
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(contentsOf: buffer.prefix(count))
            }
            data = body
        }
        return try LoomJSON.decoder.decode(JSONValue.self, from: data)
    }

    @MainActor
    func testSaveSuccessClearsDirtyAndNoOpReloadKeepsCardIdentity() async {
        let requests = SettingsRequests()
        defer { requests.close() }
        let store = await loadedStore(requests)
        store.setGlobal("limits.max_tokens", .text("200"))
        let id = store.draft.providers[0].id
        let arrival = requests.expect("PUT")
        let save = Task { await store.save() }
        await fulfillment(of: [arrival], timeout: 2)
        requests.reply(1, #"{"revision":"r2"}"#)
        await save.value
        XCTAssertFalse(store.dirty)
        XCTAssertFalse(store.saving)
        XCTAssertEqual(store.revision, "r2")
        XCTAssertEqual(getPath(store.origCfg, "limits.max_tokens"), .int(200))
        let reloadArrival = requests.expect("GET")
        let reload = Task { await store.load() }
        await fulfillment(of: [reloadArrival], timeout: 2)
        requests.reply(2, initialConfig
            .replacingOccurrences(of: "r1", with: "r2")
            .replacingOccurrences(of: "100", with: "200"))
        await reload.value
        XCTAssertEqual(store.draft.providers[0].id, id)
        XCTAssertEqual(store.draft.globals["limits.max_tokens"], .text("200"))
    }

    @MainActor
    func testPermissionSettingsSaveAndClearIsolationWithoutRestoringTheBaseline() async throws {
        let requests = SettingsRequests()
        defer { requests.close() }
        let store = await loadedStore(requests)
        XCTAssertEqual(store.draft.globals["approval.mode"], .text("request-approval"))
        store.setGlobal("approval.mode", .text("auto-review"))
        store.setGlobal("approval.review_model", .text(" provider/model "))
        store.setGlobal("sandbox.require_isolation", .flag(true))
        store.setGlobal("sandbox.network", .text("proxy"))
        store.setGlobal("sandbox.proxy.unmatched", .text("deny"))

        let firstArrival = requests.expect("PUT")
        let firstSave = Task { await store.save() }
        await fulfillment(of: [firstArrival], timeout: 2)
        let config = try XCTUnwrap(putBody(requests, 1)["config"])
        XCTAssertEqual(config["approval"], .object([
            "mode": .string("auto-review"), "review_model": .string("provider/model"),
        ]))
        XCTAssertEqual(config["sandbox"], .object([
            "require_isolation": .bool(true), "network": .string("proxy"),
            "proxy": .object(["unmatched": .string("deny")]),
        ]))
        requests.reply(1, #"{"revision":"r2"}"#)
        await firstSave.value

        store.setGlobal("approval.review_model", .text(""))
        store.setGlobal("sandbox.require_isolation", .flag(false))
        store.setGlobal("sandbox.network", .text(""))
        store.setGlobal("sandbox.proxy.unmatched", .text(""))
        let secondArrival = requests.expect("PUT")
        let secondSave = Task { await store.save() }
        await fulfillment(of: [secondArrival], timeout: 2)
        let updated = try XCTUnwrap(putBody(requests, 2)["config"])
        XCTAssertEqual(updated["approval"], .object(["mode": .string("auto-review")]))
        XCTAssertNil(updated["sandbox"])
        requests.reply(2, #"{"revision":"r3"}"#)
        await secondSave.value
    }

    @MainActor
    func testSaveWaitingEditsKeepDraftAndSubmittedBaseline() async throws {
        for direct in [false, true] {
            let requests = SettingsRequests()
            defer { requests.close() }
            let store = await loadedStore(requests)
            store.setGlobal("limits.max_tokens", .text("200"))
            let arrival = requests.expect("PUT")
            let save = Task { await store.save() }
            await fulfillment(of: [arrival], timeout: 2)
            let submitted = try putBody(requests, 1)
            XCTAssertEqual(submitted["revision"], .string("r1"))
            if direct {
                store.draft.globals["limits.max_tokens"] = .text("300")
            } else {
                store.setGlobal("limits.max_tokens", .text("300"))
            }
            await store.save()
            XCTAssertEqual(requests.count, 2, "Repeated save must not issue another PUT")
            XCTAssertTrue(store.saving)
            requests.reply(1, #"{"revision":"r2"}"#)
            await save.value
            XCTAssertTrue(store.dirty)
            XCTAssertEqual(store.draft.globals["limits.max_tokens"], .text("300"))
            XCTAssertEqual(.object(store.origCfg), submitted["config"])
            XCTAssertEqual(store.revision, "r2")
            let secondArrival = requests.expect("PUT")
            let second = Task { await store.save() }
            await fulfillment(of: [secondArrival], timeout: 2)
            let next = try putBody(requests, 2)
            XCTAssertEqual(next["revision"], .string("r2"))
            XCTAssertEqual(next["config"]?["limits"]?["max_tokens"], .int(300))
            requests.reply(2, #"{"revision":"r3"}"#)
            await second.value
            XCTAssertFalse(store.dirty)
        }
    }

    @MainActor
    func testMarkDirtyDuringSaveKeepsDirtyWithoutDraftChange() async {
        let requests = SettingsRequests()
        defer { requests.close() }
        let store = await loadedStore(requests)
        store.markDirty()
        let arrival = requests.expect("PUT")
        let save = Task { await store.save() }
        await fulfillment(of: [arrival], timeout: 2)
        store.markDirty()
        requests.reply(1, #"{"revision":"r2"}"#)
        await save.value
        XCTAssertTrue(store.dirty)
        XCTAssertEqual(store.revision, "r2")
    }

    @MainActor
    func testLoadWaitingNewEditPreservesDraftAndBaseline() async {
        let requests = SettingsRequests()
        defer { requests.close() }
        let store = await loadedStore(requests)
        let baseline = store.origCfg
        let arrival = requests.expect("GET")
        let reload = Task { await store.load() }
        await fulfillment(of: [arrival], timeout: 2)
        store.draft.globals["limits.max_tokens"] = .text("300")
        let edited = store.draft
        requests.reply(1, initialConfig.replacingOccurrences(of: "r1", with: "external"))
        await reload.value
        XCTAssertEqual(store.draft, edited)
        XCTAssertTrue(store.dirty)
        XCTAssertEqual(store.revision, "r1")
        XCTAssertEqual(store.origCfg, baseline)
        XCTAssertEqual(store.loadState, .loaded)
    }

    @MainActor
    func testSaveInvalidatesOlderLoadInEitherCompletionOrder() async {
        for loadFirst in [true, false] {
            let requests = SettingsRequests()
            defer { requests.close() }
            let store = await loadedStore(requests)
            let loadArrival = requests.expect("GET")
            let reload = Task { await store.load() }
            await fulfillment(of: [loadArrival], timeout: 2)
            store.setGlobal("limits.max_tokens", .text("200"))
            let saveArrival = requests.expect("PUT")
            let save = Task { await store.save() }
            await fulfillment(of: [saveArrival], timeout: 2)
            store.setGlobal("limits.max_tokens", .text("300"))
            await store.load()
            XCTAssertEqual(requests.count, 3, "Loads during saving are ignored")
            if loadFirst {
                requests.reply(1, initialConfig)
                await reload.value
                XCTAssertEqual(store.draft.globals["limits.max_tokens"], .text("300"))
            }
            requests.reply(2, #"{"revision":"r2"}"#)
            await save.value
            if !loadFirst {
                requests.reply(1, initialConfig)
                await reload.value
            }
            XCTAssertEqual(store.revision, "r2")
            XCTAssertEqual(getPath(store.origCfg, "limits.max_tokens"), .int(200))
            XCTAssertEqual(store.draft.globals["limits.max_tokens"], .text("300"))
            XCTAssertTrue(store.dirty)
            XCTAssertEqual(store.loadState, .loaded)
        }
    }

    @MainActor
    func testOldReloadFailureCannotReplaceSaveSuccessMessage() async {
        let requests = SettingsRequests()
        defer { requests.close() }
        let store = await loadedStore(requests)
        store.setGlobal("limits.max_tokens", .text("200"))
        let reloadArrival = requests.expect("GET")
        let reload = Task { await store.load() }
        await fulfillment(of: [reloadArrival], timeout: 2)
        let saveArrival = requests.expect("PUT")
        let save = Task { await store.save() }
        await fulfillment(of: [saveArrival], timeout: 2)
        requests.reply(2, #"{"revision":"r2"}"#)
        await save.value
        let message = store.msg
        requests.reply(1, "{}", status: 500)
        await reload.value
        XCTAssertEqual(store.msg, message)
        XCTAssertFalse(store.msgIsError)
        XCTAssertFalse(store.dirty)
        XCTAssertEqual(store.revision, "r2")
        XCTAssertEqual(getPath(store.origCfg, "limits.max_tokens"), .int(200))
    }

    @MainActor
    func testEmptyCardsRemainInDraftButAreOmittedFromSubmittedConfig() async throws {
        let requests = SettingsRequests()
        defer { requests.close() }
        let store = await loadedStore(requests)
        store.draft.providers.append(ProviderDraft())
        store.draft.providers[0].models.append(CardDraft())
        store.draft.mcpServers.append(McpDraft())
        store.addWorkspaceCard()
        let edited = store.draft
        let arrival = requests.expect("PUT")
        let save = Task { await store.save() }
        await fulfillment(of: [arrival], timeout: 2)
        let body = try putBody(requests, 1)
        XCTAssertNil(body["config"]?["mcp_servers"])
        XCTAssertNil(body["config"]?["workspaces"])
        requests.reply(1, #"{"revision":"r2"}"#)
        await save.value
        XCTAssertEqual(store.draft, edited)
        XCTAssertEqual(store.origCfg["providers"], .array([.object([
            "name": .string("provider"), "base_url": .string("https://example.com"),
            "models": .array([.object(["name": .string("model")])]),
        ])]))
        XCTAssertFalse(store.dirty, "Empty placeholder cards are not unsaved partial cards")
        XCTAssertFalse(store.msgIsError)
    }

    @MainActor
    func testInitialLoadCancelledOrEditedRestoresIdleState() async {
        for cancel in [false, true] {
            let requests = SettingsRequests()
            defer { requests.close() }
            let store = SettingsStore(api: requests.makeAPI())
            let arrival = requests.expect("GET")
            let load = Task { await store.load() }
            await fulfillment(of: [arrival], timeout: 2)
            store.setGlobal("limits.max_tokens", .text("200"))
            if cancel {
                load.cancel()
            } else {
                requests.reply(0, initialConfig)
            }
            await load.value
            XCTAssertEqual(store.loadState, .idle)
            XCTAssertEqual(store.revision, "")
            XCTAssertTrue(store.origCfg.isEmpty)
            XCTAssertTrue(store.dirty)
            XCTAssertEqual(store.draft.globals["limits.max_tokens"], .text("200"))
        }
    }

    @MainActor
    func testSaveRenameCascadeUsesSubmittedBaselineForNextRename() async throws {
        let requests = SettingsRequests()
        defer { requests.close() }
        let store = await loadedStore(requests)
        let id = store.draft.providers[0].id
        store.patchProvider(id, key: "name", .text("renamed"))
        let arrival = requests.expect("PUT")
        let save = Task { await store.save() }
        await fulfillment(of: [arrival], timeout: 2)
        XCTAssertEqual(store.draft.globals[defaultModelField.key], .text("renamed/model"))
        store.patchProvider(id, key: "name", .text("latest"))
        requests.reply(1, #"{"revision":"r2"}"#)
        await save.value
        XCTAssertTrue(store.dirty)
        XCTAssertEqual(store.draft.providers[0].fields["name"], .text("latest"))
        let nextArrival = requests.expect("PUT")
        let nextSave = Task { await store.save() }
        await fulfillment(of: [nextArrival], timeout: 2)
        XCTAssertEqual(try putBody(requests, 2)["config"]?[defaultModelField.key], .string("latest/model"))
        requests.reply(2, #"{"revision":"r3"}"#)
        await nextSave.value
        XCTAssertFalse(store.dirty)
    }

    @MainActor
    func testSaveAndLoadFailurePreserveEditsAndBaseline() async {
        let requests = SettingsRequests()
        defer { requests.close() }
        let store = await loadedStore(requests)
        let baseline = store.origCfg
        store.setGlobal("limits.max_tokens", .text("200"))
        let arrival = requests.expect("PUT")
        let save = Task { await store.save() }
        await fulfillment(of: [arrival], timeout: 2)
        store.setGlobal("limits.max_tokens", .text("300"))
        requests.reply(1, #"{"error":{"code":"config_conflict","message":"conflict"}}"#, status: 409)
        await save.value
        XCTAssertTrue(store.msgIsError)
        XCTAssertFalse(store.saving)
        let reloadArrival = requests.expect("GET")
        let reload = Task { await store.load() }
        await fulfillment(of: [reloadArrival], timeout: 2)
        requests.reply(2, "{}", status: 500)
        await reload.value
        XCTAssertTrue(store.dirty)
        XCTAssertEqual(store.draft.globals["limits.max_tokens"], .text("300"))
        XCTAssertEqual(store.origCfg, baseline)
        XCTAssertEqual(store.revision, "r1")
    }

    @MainActor
    func testCancelledSaveAndLoadPreserveEditsAndCanRetry() async {
        let requests = SettingsRequests()
        defer { requests.close() }
        let store = await loadedStore(requests)
        let baseline = store.origCfg
        store.setGlobal("limits.max_tokens", .text("200"))
        let arrival = requests.expect("PUT")
        let save = Task { await store.save() }
        await fulfillment(of: [arrival], timeout: 2)
        save.cancel()
        await save.value
        XCTAssertFalse(store.saving)
        XCTAssertTrue(store.dirty)
        XCTAssertEqual(store.origCfg, baseline)
        XCTAssertEqual(store.revision, "r1")
        let reloadArrival = requests.expect("GET")
        let reload = Task { await store.load() }
        await fulfillment(of: [reloadArrival], timeout: 2)
        reload.cancel()
        await reload.value
        XCTAssertEqual(store.loadState, .loaded)
        XCTAssertTrue(store.dirty)
        XCTAssertEqual(store.draft.globals["limits.max_tokens"], .text("200"))
        let retryArrival = requests.expect("PUT")
        let retry = Task { await store.save() }
        await fulfillment(of: [retryArrival], timeout: 2)
        requests.reply(3, #"{"revision":"r2"}"#)
        await retry.value
        XCTAssertFalse(store.dirty)
    }

    @MainActor
    func testLatestLoadWinsAndExplicitReloadDiscardsExistingDirtyDraft() async {
        let requests = SettingsRequests()
        defer { requests.close() }
        let store = await loadedStore(requests)
        store.setGlobal("limits.max_tokens", .text("200"))
        let firstArrival = requests.expect("GET")
        let first = Task { await store.load() }
        await fulfillment(of: [firstArrival], timeout: 2)
        let secondArrival = requests.expect("GET")
        let second = Task { await store.load() }
        await fulfillment(of: [secondArrival], timeout: 2)
        requests.reply(2, initialConfig.replacingOccurrences(of: "r1", with: "r2"))
        await second.value
        requests.reply(1, initialConfig)
        await first.value
        XCTAssertEqual(store.revision, "r2")
        XCTAssertEqual(store.draft.globals["limits.max_tokens"], .text("100"))
        XCTAssertFalse(store.dirty)
    }

    // MARK: Save validation

    private func provider(_ name: String) -> ProviderDraft {
        ProviderDraft(
            fields: ["name": .text(name), "base_url": .text("https://example.com")],
            models: [CardDraft(fields: ["name": .text("model")])],
        )
    }

    func testDuplicateProviderNameBlocksSaveAndLocatesSecondCard() async {
        let store = await MainActor.run { () -> SettingsStore in
            let store = SettingsStore(api: APIClient(baseURL: URL(string: "http://127.0.0.1:1")!, token: "test"))
            store.draft.providers = [provider("same"), provider(" same ")]
            store.markDirty()
            return store
        }
        await store.save()
        await MainActor.run {
            let duplicate = store.draft.providers[1]
            XCTAssertTrue(store.msgIsError)
            XCTAssertTrue(store.msg.contains("same") && store.msg.contains("重复"))
            XCTAssertEqual(store.activeTab, "providers")
            XCTAssertEqual(store.openProviderId, duplicate.id)
            XCTAssertEqual(store.invalid, "\(duplicate.id.uuidString):name")
            XCTAssertTrue(store.dirty)
            XCTAssertFalse(store.saving)
            XCTAssertEqual(store.revision, "")
            store.patchProvider(duplicate.id, key: "name", .text("other"))
            XCTAssertNil(store.firstInvalid())
        }
    }

    func testDuplicateMcpNameBlocksSaveAndLocatesSecondCard() async {
        let store = await MainActor.run { () -> SettingsStore in
            let store = SettingsStore(api: APIClient(baseURL: URL(string: "http://127.0.0.1:1")!, token: "test"))
            store.draft.providers = [provider("provider")]
            store.draft.mcpServers = [
                McpDraft(name: "server", stdio: ["command": .text("first")]),
                McpDraft(name: " server ", stdio: ["command": .text("second")]),
            ]
            store.markDirty()
            return store
        }
        await store.save()
        await MainActor.run {
            let duplicate = store.draft.mcpServers[1]
            XCTAssertTrue(store.msgIsError)
            XCTAssertTrue(store.msg.contains("server") && store.msg.contains("重复"))
            XCTAssertEqual(store.activeTab, "mcp")
            XCTAssertEqual(store.openMcpId, duplicate.id)
            XCTAssertEqual(store.invalid, "\(duplicate.id.uuidString):name")
            XCTAssertTrue(store.dirty)
            XCTAssertFalse(store.saving)
            XCTAssertEqual(store.revision, "")
            store.patchMcpName(duplicate.id, "other")
            XCTAssertNil(store.firstInvalid())
        }
    }

    func testInvalidGlobalNumberAndFloatListBlockSaveAndLocateField() async {
        for (key, value, tab) in [
            ("limits.max_tokens", "not-a-number", "limits"),
            ("limits.max_tokens", "NaN", "limits"),
            ("context.notice_levels", "0.6, nope", "limits"),
            ("context.notice_levels", "0.6,", "limits"),
        ] {
            let store = await MainActor.run { () -> SettingsStore in
                let store = SettingsStore(api: APIClient(baseURL: URL(string: "http://127.0.0.1:1")!, token: "test"))
                store.draft.providers = [provider("provider")]
                store.draft.globals[key] = .text(value)
                store.markDirty()
                return store
            }
            await store.save()
            await MainActor.run {
                XCTAssertTrue(store.msgIsError)
                XCTAssertEqual(store.activeTab, tab)
                XCTAssertEqual(store.invalid, key)
                XCTAssertTrue(store.dirty)
                XCTAssertFalse(store.saving)
                XCTAssertEqual(store.revision, "")
            }
        }
    }

    func testInvalidProviderModelAndMcpFieldsBlockSaveAndLocateCard() async {
        let store = await MainActor.run { () -> SettingsStore in
            let store = SettingsStore(api: APIClient(baseURL: URL(string: "http://127.0.0.1:1")!, token: "test"))
            store.draft.providers = [provider("provider")]
            store.draft.providers[0].fields["max_retries"] = .text("oops")
            store.draft.providers[0].models[0].fields["context_window"] = .text("oops")
            store.draft.mcpServers = [McpDraft(name: "server", stdio: [
                "command": .text("run"), "env": .text("OK=1\ninvalid"),
            ])]
            store.markDirty()
            return store
        }
        await store.save()
        await MainActor.run {
            let card = store.draft.providers[0]
            XCTAssertEqual(store.invalid, "\(card.id.uuidString):max_retries")
            XCTAssertEqual(store.openProviderId, card.id)
            store.patchProvider(card.id, key: "max_retries", .text("2"))
            let model = card.models[0]
            XCTAssertEqual(store.firstInvalid()?.fieldId, "\(model.id.uuidString):context_window")
            store.patchModel(card.id, modelId: model.id, key: "context_window", .text("65536"))
            let mcp = store.draft.mcpServers[0]
            XCTAssertEqual(store.firstInvalid()?.fieldId, "\(mcp.id.uuidString):env")
        }
        await store.save()
        await MainActor.run {
            let mcp = store.draft.mcpServers[0]
            XCTAssertEqual(store.activeTab, "mcp")
            XCTAssertEqual(store.openMcpId, mcp.id)
            XCTAssertEqual(store.invalid, "\(mcp.id.uuidString):env")
            XCTAssertTrue(store.msg.contains("第 2 行"))
            XCTAssertTrue(store.dirty)
        }
    }

    func testPairListRejectsEmptyNameAndTristateDoesNotCoerceUnknownValue() {
        let pairs = FieldSpec("knowledge_base.collections", type: .pairList)
        XCTAssertNotNil(invalidInput(pairs, .text(": description")))
        XCTAssertNil(invalidInput(pairs, .text("docs: description")))

        let toggle = FieldSpec("knowledge_base.enabled", type: .tristate)
        XCTAssertNotNil(invalidInput(toggle, .text("auto")))
        var cfg: [String: JSONValue] = [:]
        collectValue(toggle, .text("auto"), into: &cfg)
        XCTAssertNil(getPath(cfg, toggle.key))
        XCTAssertEqual(fillValue(toggle, .string("auto")).textValue, "auto")
    }

    func testNumberWhitespaceAndCRLFKeyValuesCollectConsistently() {
        let number = FieldSpec("limits.max_tokens", type: .number)
        XCTAssertNil(invalidInput(number, .text("42\n")))
        let env = FieldSpec("env", type: .kvText)
        XCTAssertNil(invalidInput(env, .text("FIRST=one\r\nSECOND=two")))
        var cfg: [String: JSONValue] = [:]
        collectValue(number, .text("42\n"), into: &cfg)
        collectValue(env, .text("FIRST=one\r\nSECOND=two"), into: &cfg)
        XCTAssertEqual(getPath(cfg, number.key), .int(42))
        XCTAssertEqual(getPath(cfg, env.key)?["FIRST"], .string("one"))
        XCTAssertEqual(getPath(cfg, env.key)?["SECOND"], .string("two"))
    }

    // MARK: cfgpath

    func testGetSetPath() {
        var obj: [String: JSONValue] = [:]
        setPath(&obj, "approval.mode", .string("auto-review"))
        XCTAssertEqual(getPath(obj, "approval.mode"), .string("auto-review"))
        // Setting a sibling keeps the existing branch.
        setPath(&obj, "approval.extra", .int(1))
        XCTAssertEqual(getPath(obj, "approval.mode"), .string("auto-review"))
        XCTAssertEqual(getPath(obj, "approval.extra"), .int(1))
        XCTAssertNil(getPath(obj, "approval.missing"))
        // Overwriting a scalar branch with an object path.
        setPath(&obj, "approval.mode.deep", .bool(true))
        XCTAssertEqual(getPath(obj, "approval.mode.deep"), .bool(true))
    }

    func testPreserveUnmanaged() {
        var orig: [String: JSONValue] = [:]
        setPath(&orig, "ui.keymap", .string("vim"))
        setPath(&orig, "skills.disabled", .array([.string("x")]))
        orig["future_section"] = .object(["a": .int(1)])
        orig["approval"] = .object(["mode": .string("auto-review")])
        orig["rules"] = .object(["enabled": .bool(true)])

        var cfg: [String: JSONValue] = [:]
        preserveUnmanaged(&cfg, orig: orig)
        // Unknown top-level keys and PRESERVE_PATHS ride back verbatim.
        XCTAssertEqual(cfg["future_section"], .object(["a": .int(1)]))
        XCTAssertEqual(getPath(cfg, "ui.keymap"), .string("vim"))
        XCTAssertEqual(getPath(cfg, "skills.disabled"), .array([.string("x")]))
        // Known managed keys are NOT preserved (the form owns them).
        XCTAssertNil(cfg["approval"])
        XCTAssertNil(cfg["rules"])
    }

    // MARK: Provider rename cascade

    func testDetectProviderRenamesByEndpoint() {
        let old = [
            (name: "gateway", baseURL: "https://gw/v1"),
            (name: "imagen", baseURL: "https://gw/v1/img"),
        ]
        // Rename gateway → main; the untouched provider is not a candidate.
        let new = [
            (name: "main", baseURL: "https://gw/v1"),
            (name: "imagen", baseURL: "https://gw/v1/img"),
        ]
        XCTAssertEqual(detectProviderRenames(old: old, new: new), ["gateway": "main"])
    }

    func testDetectProviderRenamesAmbiguousEndpointYieldsNothing() {
        // Two stored providers behind the same endpoint both vanish: the
        // rename target cannot be told apart.
        let old = [
            (name: "a", baseURL: "https://gw/v1"),
            (name: "b", baseURL: "https://gw/v1"),
        ]
        let new = [(name: "c", baseURL: "https://gw/v1")]
        XCTAssertEqual(detectProviderRenames(old: old, new: new), [:])
    }

    func testDetectProviderRenamesIgnoresEndpointChangeAndReusedNames() {
        // Renaming AND moving endpoints is not a rename.
        XCTAssertEqual(
            detectProviderRenames(
                old: [(name: "a", baseURL: "https://gw/v1")],
                new: [(name: "b", baseURL: "https://other/v1")],
            ),
            [:],
        )
        // A brand-new provider must not adopt a vanished provider's name
        // mapping: the added card keeps its own identity.
        XCTAssertEqual(
            detectProviderRenames(
                old: [(name: "a", baseURL: "https://gw/v1")],
                new: [
                    (name: "b", baseURL: "https://gw/v1"),
                    (name: "c", baseURL: "https://gw/v1"),
                ],
            ),
            [:],
        )
    }

    func testCascadeModelRef() {
        let renames = ["gateway": "main"]
        // provider/model form follows the rename.
        XCTAssertEqual(
            cascadeModelRef("gateway/deepseek-chat", renames: renames),
            "main/deepseek-chat",
        )
        // Bare provider form follows the rename.
        XCTAssertEqual(cascadeModelRef("gateway", renames: renames), "main")
        // Bare model name references no provider and stays put.
        XCTAssertEqual(cascadeModelRef("deepseek-chat", renames: renames), "deepseek-chat")
        // A name merely sharing a prefix is not the renamed provider.
        XCTAssertEqual(cascadeModelRef("gateway2/m", renames: renames), "gateway2/m")
        // Empty reference stays empty.
        XCTAssertEqual(cascadeModelRef("", renames: renames), "")
    }

    // MARK: fillValue

    func testFillScalars() {
        XCTAssertEqual(fillValue(FieldSpec("k"), .string("v")), .text("v"))
        XCTAssertEqual(fillValue(FieldSpec("k"), .int(5)), .text("5"))
        XCTAssertEqual(fillValue(FieldSpec("k"), .double(0.95)), .text("0.95"))
        XCTAssertEqual(fillValue(FieldSpec("k"), nil), .text(""))
        // Integral doubles print without the fraction (JS String(n) parity).
        XCTAssertEqual(fillValue(FieldSpec("k"), .double(5)), .text("5"))
    }

    func testFillBoolAndTristate() {
        let boolSpec = FieldSpec("k", type: .bool)
        XCTAssertEqual(fillValue(boolSpec, .bool(true)), .flag(true))
        XCTAssertEqual(fillValue(boolSpec, nil), .flag(false))

        let triSpec = FieldSpec("k", type: .tristate)
        XCTAssertEqual(fillValue(triSpec, .bool(true)), .text("true"))
        XCTAssertEqual(fillValue(triSpec, .bool(false)), .text("false"))
        XCTAssertEqual(fillValue(triSpec, nil), .text(""))
    }

    func testFillLists() {
        let listSpec = FieldSpec("k", type: .listText)
        XCTAssertEqual(
            fillValue(listSpec, .array([.string("a"), .string("b")])),
            .text("a\nb"),
        )

        let pairSpec = FieldSpec("k", type: .pairList)
        XCTAssertEqual(
            fillValue(pairSpec, .array([
                .object(["name": .string("kb"), "description": .string("知识库")]),
                .object(["name": .string("solo")]),
            ])),
            .text("kb: 知识库\nsolo"),
        )

        let kvSpec = FieldSpec("k", type: .kvText)
        XCTAssertEqual(
            fillValue(kvSpec, .object(["A": .string("1"), "B": .string("2")])),
            .text("A=1\nB=2"),
        )

        let floatSpec = FieldSpec("k", type: .floatList)
        XCTAssertEqual(
            fillValue(floatSpec, .array([.double(0.6), .double(0.75)])),
            .text("0.6, 0.75"),
        )

        let flagSpec = FieldSpec("k", type: .flagList, flagValue: ["text", "image"])
        XCTAssertEqual(fillValue(flagSpec, .array([.string("text")])), .flag(true))
        XCTAssertEqual(fillValue(flagSpec, nil), .flag(false))
    }

    // MARK: collectValue

    private func collect(_ spec: FieldSpec, _ state: ControlState) -> [String: JSONValue] {
        var obj: [String: JSONValue] = [:]
        collectValue(spec, state, into: &obj)
        return obj
    }

    func testCollectEmptyWritesNothing() {
        XCTAssertTrue(collect(FieldSpec("a.b"), .text("  ")).isEmpty)
        XCTAssertTrue(collect(FieldSpec("a.b", type: .number), .text("")).isEmpty)
        XCTAssertTrue(collect(FieldSpec("a.b", type: .password), .text("")).isEmpty)
        XCTAssertTrue(collect(FieldSpec("a.b", type: .select), .text("")).isEmpty)
        XCTAssertTrue(collect(FieldSpec("a.b", type: .tristate), .text("")).isEmpty)
        XCTAssertTrue(collect(FieldSpec("a.b", type: .listText), .text("\n \n")).isEmpty)
        XCTAssertTrue(collect(FieldSpec("a.b", type: .kvText), .text("\n ")).isEmpty)
        XCTAssertTrue(collect(FieldSpec("a.b", type: .bool), .flag(false)).isEmpty)
    }

    func testCollectScalars() {
        XCTAssertEqual(
            collect(FieldSpec("approval.mode", type: .select), .text("auto-review")),
            ["approval": .object(["mode": .string("auto-review")])],
        )
        XCTAssertEqual(
            collect(FieldSpec("limits.max_tokens", type: .number), .text("42")),
            ["limits": .object(["max_tokens": .int(42)])],
        )
        XCTAssertEqual(
            collect(FieldSpec("context.utilization", type: .number), .text("0.95")),
            ["context": .object(["utilization": .double(0.95)])],
        )
        XCTAssertEqual(
            collect(FieldSpec("sandbox.proxy.deny_private", type: .tristate), .text("false")),
            ["sandbox": .object(["proxy": .object(["deny_private": .bool(false)])])],
        )
        // Secrets are not trimmed.
        XCTAssertEqual(
            collect(FieldSpec("tracing.secret_key", type: .password), .text(" sk ")),
            ["tracing": .object(["secret_key": .string(" sk ")])],
        )
    }

    func testCollectStructured() {
        XCTAssertEqual(
            collect(FieldSpec("skills.extra_roots", type: .listText), .text(" ~/a \n\n~/b")),
            ["skills": .object(["extra_roots": .array([.string("~/a"), .string("~/b")])])],
        )
        XCTAssertEqual(
            collect(FieldSpec("mcp.env", type: .kvText), .text("A=1\nB=x=y")),
            ["mcp": .object(["env": .object(["A": .string("1"), "B": .string("x=y")])])],
        )
        XCTAssertEqual(
            collect(FieldSpec("kb.collections", type: .pairList), .text("kb: 描述\nsolo")),
            ["kb": .object(["collections": .array([
                .object(["name": .string("kb"), "description": .string("描述")]),
                .object(["name": .string("solo")]),
            ])])],
        )
        XCTAssertEqual(
            collect(FieldSpec("context.notice_levels", type: .floatList), .text("0.6, 0.75")),
            ["context": .object(["notice_levels": .array([.double(0.6), .double(0.75)])])],
        )
        // flag-list checked writes the fixed array verbatim.
        XCTAssertEqual(
            collect(FieldSpec("modalities", type: .flagList, flagValue: ["text", "image"]), .flag(true)),
            ["modalities": .array([.string("text"), .string("image")])],
        )
    }

    func testInputValidationPreservesValidAndEmptyValues() {
        let number = FieldSpec("n", type: .number)
        let kv = FieldSpec("env", type: .kvText)
        let floats = FieldSpec("levels", type: .floatList)
        XCTAssertNil(invalidInput(number, .text(" 0.95 ")))
        XCTAssertNil(invalidInput(number, .text("  ")))
        XCTAssertNotNil(invalidInput(number, .text("1e999")))
        XCTAssertNotNil(invalidInput(number, .text("abc")))
        XCTAssertNil(invalidInput(kv, .text(" A=1\nB=x=y\n\n")))
        XCTAssertNil(invalidInput(kv, .text("  ")))
        XCTAssertNotNil(invalidInput(kv, .text("A=1\n =bad")))
        XCTAssertNotNil(invalidInput(kv, .text("A=1\nbad")))
        XCTAssertNil(invalidInput(floats, .text(" 0.6, 0.75 0.8 ")))
        XCTAssertNil(invalidInput(floats, .text("  ")))
        XCTAssertNotNil(invalidInput(floats, .text("0.6, NaN")))
        XCTAssertNotNil(invalidInput(floats, .text("0.6,,0.8")))
    }

    // MARK: Card fill

    func testBuildDraftResolvesDottedProviderAndModelKeys() async {
        // reasoning.* is nested under the card object; filling with a
        // literal subscript (p["reasoning.effort"]) never finds it and
        // the next save would silently drop the configured values.
        let provider: [String: JSONValue] = [
            "name": .string("gw"),
            "base_url": .string("https://example.com"),
            "reasoning": .object(["effort": .string("high"), "budget_tokens": .int(8192)]),
            "models": .array([.object([
                "name": .string("m"),
                "reasoning": .object(["effort": .string("low"), "budget_tokens": .int(4096)]),
            ])]),
        ]
        let draft = await MainActor.run {
            SettingsStore.buildDraft(from: ["providers": .array([.object(provider)])])
        }
        let card = draft.providers[0]
        XCTAssertEqual(card.fields["reasoning.effort"], .text("high"))
        XCTAssertEqual(card.fields["reasoning.budget_tokens"], .text("8192"))
        XCTAssertEqual(card.models[0].fields["reasoning.effort"], .text("low"))
        XCTAssertEqual(card.models[0].fields["reasoning.budget_tokens"], .text("4096"))
    }

    // MARK: Spec coverage

    func testPermissionSpecOffersOnlySafeDefaultsAndPreservesNetworkControls() throws {
        let fields = (settingsTabs.first { $0.id == "permission" }?.sections ?? []).flatMap(\.1)
        XCTAssertEqual(Set(fields.map(\.key)), [
            "approval.mode", "approval.review_model", "sandbox.require_isolation",
            "sandbox.network", "sandbox.proxy.unmatched", "sandbox.proxy.deny_private",
        ])
        let mode = try XCTUnwrap(fields.first { $0.key == "approval.mode" })
        XCTAssertEqual(mode.options?.map(\.0), ["request-approval", "auto-review"])
        XCTAssertEqual(fillValue(mode, nil), .text("request-approval"))
        XCTAssertEqual(fillValue(mode, .string("auto-review")), .text("auto-review"))
        XCTAssertNotNil(invalidInput(mode, .text("full-access")))
    }

    func testSpecCoversProviderLivenessKeys() {
        let providerKeys = providerAllFields.map(\.key)
        for key in ["response_header_timeout", "stream_idle_timeout", "attempt_timeout"] {
            XCTAssertTrue(providerKeys.contains(key), "provider spec missing \(key)")
        }
    }

    func testWebSearchSpecUsesTopLevelOptionalDefaultOff() throws {
        let spec = try XCTUnwrap(globalFieldSpecs().first { $0.key == "web_search.enabled" })
        XCTAssertEqual(spec.type, .tristate)
        XCTAssertEqual(spec.def, "关")
        XCTAssertFalse(spec.required)
        XCTAssertTrue("\(spec.label ?? "") \(spec.hint ?? "")".contains("重启"))
        XCTAssertTrue(knownTopKeys.contains("web_search"))
    }

    func testSchemaOptimizationFieldsPresentAndLegacyFieldsRemoved() {
        let globalKeys = Set(globalFieldSpecs().map(\.key))
        for required in [
            "sessions.title_model",
            "tracing.enabled",
            "web_search.provider",
            "web_search.api_key",
            "web_search.api_key_env",
            "browser.nav_timeout",
            "knowledge_base.timeout",
        ] {
            XCTAssertTrue(globalKeys.contains(required), "global spec missing \(required)")
        }
        for removed in [
            "tracing.cost_input_usd_per_mtok",
            "tracing.cost_output_usd_per_mtok",
            "browser.nav_timeout_ms",
            "knowledge_base.timeout_ms",
        ] {
            XCTAssertFalse(globalKeys.contains(removed), "legacy global spec should be removed: \(removed)")
        }
        XCTAssertTrue(providerAdvFields.contains { $0.key == "max_request_bytes" })
        for pricingKey in [
            "pricing.input_usd_per_mtok",
            "pricing.output_usd_per_mtok",
            "pricing.cache_read_usd_per_mtok",
            "pricing.cache_write_usd_per_mtok",
        ] {
            XCTAssertTrue(modelFields.contains { $0.key == pricingKey }, "model spec missing \(pricingKey)")
        }
        XCTAssertTrue(mcpCommonFields.contains { $0.key == "startup_timeout" })
        XCTAssertTrue(mcpCommonFields.contains { $0.key == "tool_timeout" })
        XCTAssertFalse(mcpCommonFields.contains { $0.key == "startup_timeout_sec" })
        XCTAssertFalse(mcpCommonFields.contains { $0.key == "tool_timeout_sec" })
    }

    @MainActor
    func testWebSearchAbsentFalseTrueDraftConversionAndSerialization() throws {
        let spec = try XCTUnwrap(globalFieldSpecs().first { $0.key == "web_search.enabled" })
        let cases: [(JSONValue?, ControlState)] = [
            (nil, .text("")), (.bool(false), .text("false")), (.bool(true), .text("true")),
        ]
        for (value, state) in cases {
            var config: [String: JSONValue] = [:]
            if let value {
                setPath(&config, spec.key, value)
            }
            let draft = SettingsStore.buildDraft(from: config)
            XCTAssertEqual(draft.globals[spec.key], state)
            XCTAssertEqual(fillValue(spec, getPath(config, spec.key)), state)
            XCTAssertNil(invalidInput(spec, state))
            let collected = collect(spec, state)
            XCTAssertEqual(collected, config)
            let data = try JSONEncoder().encode(JSONValue.object(collected))
            let serialized = try LoomJSON.decoder.decode(JSONValue.self, from: data)
            XCTAssertEqual(serialized["web_search"]?["enabled"], value)
            XCTAssertNil(serialized["tools"])
            if value == nil {
                XCTAssertTrue(collected.isEmpty, "Inherited/default off must not write false")
            }
        }
    }

    @MainActor
    func testWebSearchSaveWritesTopLevelBooleansAndResetRemovesOverride() async throws {
        let requests = SettingsRequests()
        defer { requests.close() }
        let store = await loadedStore(requests)
        XCTAssertEqual(store.draft.globals["web_search.enabled"], .text(""))
        let cases: [(String, JSONValue?)] = [
            ("", nil), ("false", .bool(false)), ("true", .bool(true)), ("", nil),
        ]
        for (offset, entry) in cases.enumerated() {
            let (state, value) = entry
            store.setGlobal("web_search.enabled", .text(state))
            XCTAssertTrue(store.dirty)
            let arrival = requests.expect("PUT")
            let save = Task { await store.save() }
            await fulfillment(of: [arrival], timeout: 2)
            let submitted = try putBody(requests, offset + 1)
            XCTAssertEqual(submitted["config"]?["web_search"]?["enabled"], value)
            XCTAssertNil(submitted["config"]?["tools"]?["web_search"])
            if value == nil {
                XCTAssertNil(submitted["config"]?["web_search"])
            }
            requests.reply(offset + 1, #"{"revision":"next"}"#)
            await save.value
            XCTAssertFalse(store.msgIsError)
            XCTAssertFalse(store.dirty)
            XCTAssertEqual(getPath(store.origCfg, "web_search.enabled"), value)
        }
    }

    // MARK: Round trip

    func testRoundTrip() {
        var orig: [String: JSONValue] = [:]
        setPath(&orig, "limits.max_tokens", .int(1000))
        setPath(&orig, "skills.extra_roots", .array([.string("~/a")]))
        setPath(&orig, "rules.enabled", .bool(true))

        let specs = [
            FieldSpec("limits.max_tokens", type: .number),
            FieldSpec("skills.extra_roots", type: .listText),
            FieldSpec("rules.enabled", type: .tristate),
        ]
        var states: [String: ControlState] = [:]
        for spec in specs {
            states[spec.key] = fillValue(spec, getPath(orig, spec.key))
        }
        var out: [String: JSONValue] = [:]
        collectFields(specs, states, into: &out)
        XCTAssertEqual(out, orig)
    }
}
