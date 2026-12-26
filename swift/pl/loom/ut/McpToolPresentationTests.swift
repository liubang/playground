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
@testable import Loom
import XCTest

private final class McpStubURLProtocol: URLProtocol {
    private static let handlerLock = NSLock()
    private nonisolated(unsafe) static var storedHandler: ((URLRequest) -> (Int, String))?

    static var handler: ((URLRequest) -> (Int, String))? {
        get {
            handlerLock.lock()
            defer { handlerLock.unlock() }
            return storedHandler
        }
        set {
            handlerLock.lock()
            storedHandler = newValue
            handlerLock.unlock()
        }
    }

    private let stateLock = NSLock()
    private var stopped = false

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let (status, body) = Self.handler?(request) ?? (500, "{}")
        stateLock.lock()
        let alreadyStopped = stopped
        stateLock.unlock()
        guard !alreadyStopped else { return }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"],
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        stateLock.lock()
        stopped = true
        stateLock.unlock()
    }
}

final class McpToolPresentationTests: XCTestCase {
    override func tearDown() {
        McpStubURLProtocol.handler = nil
        super.tearDown()
    }

    private func makeTool(
        name: String,
        localName: String? = nil,
        description: String? = nil,
        inputSchema: JSONValue? = nil,
        autoReviewBlocker: String? = nil,
        readOnly: Bool? = nil,
        destructive: Bool? = nil,
    ) -> McpServerStatus.McpTool {
        McpServerStatus.McpTool(
            name: name,
            localName: localName,
            description: description,
            inputSchema: inputSchema,
            autoReviewBlocker: autoReviewBlocker,
            readOnly: readOnly,
            destructive: destructive,
        )
    }

    func testMcpToolDecodesExtendedWireFieldsAndLegacyPayload() throws {
        let json = #"""
        {
          "name": "bi-mcp",
          "connected": true,
          "tools": [
            {
              "name": "mcp__bi-mcp__date_resolve",
              "local_name": "date.resolve",
              "description": "[MCP server \"bi-mcp\"] Resolve a date",
              "input_schema": {
                "type": "object",
                "properties": {"expr": {"type": "string", "description": "expression"}},
                "required": ["expr"]
              },
              "read_only": true
            },
            {
              "name": "mcp__bi-mcp__legacy_tool",
              "description": "legacy entry"
            }
          ]
        }
        """#
        let status = try LoomJSON.decoder.decode(McpServerStatus.self, from: Data(json.utf8))
        XCTAssertEqual(status.connected, true)
        XCTAssertEqual(status.tools?.count, 2)
        let first = try XCTUnwrap(status.tools?.first)
        XCTAssertEqual(first.localName, "date.resolve")
        XCTAssertEqual(first.readOnly, true)
        XCTAssertNil(first.destructive)
        XCTAssertEqual(first.inputSchema?["required"], .array([.string("expr")]))
        XCTAssertEqual(first.id, "date.resolve")

        let legacy = try XCTUnwrap(status.tools?.last)
        XCTAssertNil(legacy.localName)
        XCTAssertNil(legacy.inputSchema)
        XCTAssertNil(legacy.autoReviewBlocker)
        XCTAssertEqual(legacy.id, "mcp__bi-mcp__legacy_tool")
    }

    func testToolIdsDistinguishCollidingSanitizedNames() {
        // date.resolve and date_resolve both sanitize to mcp__srv__date_resolve.
        let dotted = makeTool(name: "mcp__srv__date_resolve", localName: "date.resolve")
        let underscored = makeTool(name: "mcp__srv__date_resolve", localName: "date_resolve")
        XCTAssertNotEqual(dotted.id, underscored.id)
    }

    func testLocalNameAndCleanDescriptionResolution() {
        // Exact wire local_name wins even when qualified name was sanitized.
        let dotted = makeTool(
            name: "mcp__bi-mcp__date_resolve",
            localName: "date.resolve",
            description: "[MCP server \"bi-mcp\"] Resolve relative dates",
        )
        XCTAssertEqual(mcpToolLocalName(dotted, serverName: "bi-mcp"), "date.resolve")
        XCTAssertEqual(mcpToolCleanDescription(dotted, serverName: "bi-mcp"), "Resolve relative dates")

        // Fallback for older backend without local_name: exact prefix, then generic mcp__server__ unwrap.
        let fallback = makeTool(name: "mcp__bi-mcp__lookup", description: "[MCP server \"old\"] Find")
        XCTAssertEqual(mcpToolLocalName(fallback, serverName: "bi-mcp"), "lookup")
        XCTAssertEqual(mcpToolCleanDescription(fallback, serverName: "bi-mcp"), "Find")

        let sanitizedServer = makeTool(name: "mcp__my_server__echo", description: nil)
        XCTAssertEqual(mcpToolLocalName(sanitizedServer, serverName: "my.server"), "echo")
        XCTAssertEqual(mcpToolCleanDescription(sanitizedServer, serverName: "my.server"), "")
    }

    func testSummaryMetaForStdioAndHTTP() {
        var stdio = McpDraft(name: "bi-mcp")
        stdio.stdio = ["command": .text("npx"), "args": .text("-y\n@mcp/server")]
        XCTAssertEqual(mcpSummaryMeta(stdio), "stdio · npx -y @mcp/server")

        var emptyStdio = McpDraft(name: "empty")
        emptyStdio.stdio = ["command": .text("  ")]
        XCTAssertEqual(mcpSummaryMeta(emptyStdio), "stdio · 未配置命令")

        var http = McpDraft(name: "remote", transport: .http)
        http.http = ["url": .text("https://mcp.example.com/mcp")]
        XCTAssertEqual(mcpSummaryMeta(http), "HTTP · https://mcp.example.com/mcp")
    }

    func testListTextAllowlistToggleAndDedup() {
        let messy = " a \n\nb\na\n  \n"
        XCTAssertEqual(mcpListTextItems(messy), ["a", "b"])
        XCTAssertEqual(togglingMcpAutoReview(messy, tool: "a", enabled: true), "a\nb")
        XCTAssertEqual(togglingMcpAutoReview(messy, tool: "c", enabled: true), "a\nb\nc")
        XCTAssertEqual(togglingMcpAutoReview(messy, tool: "a", enabled: false), "b")
        XCTAssertEqual(togglingMcpAutoReview("", tool: "x", enabled: false), "")
    }

    func testSchemaParamsTypesEnumDefaultAndPrettyJSON() {
        let schema: JSONValue = .object([
            "type": .string("object"),
            "required": .array([.string("query"), .string("limit")]),
            "properties": .object([
                "query": .object(["type": .string("string"), "description": .string("Search query")]),
                "limit": .object([
                    "type": .string("integer"),
                    "default": .int(10),
                    "enum": .array([.int(5), .int(10), .int(20)]),
                ]),
                "tags": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                ]),
                "nullable_id": .object(["type": .array([.string("string"), .string("null")])]),
                "filter": .object([
                    "anyOf": .array([
                        .object(["type": .string("integer")]),
                        .object(["type": .string("string")]),
                        .object(["type": .string("integer")]),
                    ]),
                ]),
                "constraints": .object([
                    "allOf": .array([
                        .object(["type": .string("string")]),
                        .object(["minLength": .int(1)]),
                    ]),
                ]),
                "untyped_union": .object([
                    "oneOf": .array([
                        .object(["maximum": .int(10)]),
                        .object(["minimum": .int(5)]),
                    ]),
                ]),
            ]),
        ])

        let params = mcpSchemaParams(schema)
        XCTAssertEqual(params.map(\.name), [
            "constraints", "filter", "limit", "nullable_id", "query", "tags", "untyped_union",
        ])
        XCTAssertEqual(params.map(\.typeLabel), [
            "string & any", "integer | string", "integer", "string | null", "string", "array<string>", "any",
        ])
        XCTAssertEqual(params.map(\.required), [false, false, true, false, true, false, false])
        let limit = params[2]
        XCTAssertEqual(limit.enumValues, ["5", "10", "20"])
        XCTAssertEqual(limit.defaultText, "10")
        XCTAssertEqual(params[4].description, "Search query")

        XCTAssertTrue(mcpSchemaParams(nil).isEmpty)
        XCTAssertEqual(mcpSchemaParams(.object(["type": .string("object")])), [])
        XCTAssertEqual(mcpPrettySchema(nil), "{}")
        let pretty = mcpPrettySchema(.object(["url": .string("https://a/b"), "type": .string("object")]))
        XCTAssertTrue(pretty.contains("\"url\" : \"https://a/b\""), "unexpected pretty JSON: \(pretty)")
    }

    @MainActor
    func testStoreAutoReviewEditingUpdatesDraftAndCollectsOnSave() {
        let config: [String: JSONValue] = [
            "mcp_servers": .object([
                "bi-mcp": .object([
                    "command": .string("npx"),
                    "auto_review_tools": .array([.string("date_resolve")]),
                ]),
            ]),
        ]
        // Pure local editing: no network request is issued by these methods.
        let api = makeStubAPI { _ in (500, "{}") }
        defer { McpStubURLProtocol.handler = nil }
        let store = SettingsStore(api: api)
        store.draft = SettingsStore.buildDraft(from: config)
        store.dirty = false

        XCTAssertEqual(store.draft.mcpServers.count, 1)
        let cardId = store.draft.mcpServers[0].id
        XCTAssertEqual(store.draft.mcpServers[0].common["auto_review_tools"]?.textValue, "date_resolve")

        store.setMcpToolAutoReview(cardId, tool: "bi_search", enabled: true)
        store.setMcpToolAutoReview(cardId, tool: "bi_search", enabled: true)
        XCTAssertTrue(store.dirty)
        XCTAssertEqual(store.draft.mcpServers[0].common["auto_review_tools"]?.textValue, "date_resolve\nbi_search")

        store.setMcpToolAutoReview(cardId, tool: "date_resolve", enabled: false)
        XCTAssertEqual(store.draft.mcpServers[0].common["auto_review_tools"]?.textValue, "bi_search")

        store.setMcpAutoReviewSelection(cardId, tools: ["a", "b", "b"], enabled: true)
        XCTAssertEqual(store.draft.mcpServers[0].common["auto_review_tools"]?.textValue, "bi_search\na\nb")

        store.setMcpAutoReviewSelection(cardId, tools: [], enabled: false)
        var collected: [String: JSONValue] = [:]
        collectFields(mcpCommonFields, store.draft.mcpServers[0].common, into: &collected)
        XCTAssertNil(collected["auto_review_tools"])
        // Other MCP fields are untouched by auto_review_tools edits.
        XCTAssertEqual(store.draft.mcpServers[0].stdio["command"]?.textValue, "npx")
    }

    @MainActor
    func testLoadAndReconnectMcpStatusAndErrorPaths() async {
        let connectedPayload = #"{"name":"bi-mcp","connected":true,"tools":[{"name":"mcp__bi-mcp__echo","local_name":"echo","description":"echo","input_schema":{"type":"object"}}]}"#
        let api = makeStubAPI { request in
            let path = request.url?.path ?? ""
            if path.contains("/reconnect") {
                return (200, connectedPayload)
            }
            return (200, #"{"servers":[\#(connectedPayload)]}"#)
        }
        defer { McpStubURLProtocol.handler = nil }

        let store = SettingsStore(api: api)
        await store.loadMcpStatus()
        XCTAssertNil(store.mcpStatusError)
        XCTAssertEqual(store.mcpStatus.count, 1)
        XCTAssertEqual(store.mcpStatus.first?.tools?.first?.localName, "echo")

        await store.reconnectMcpServer("bi-mcp")
        XCTAssertTrue(store.mcpReconnecting.isEmpty)
        XCTAssertEqual(store.mcpStatus.count, 1)
        XCTAssertEqual(store.mcpStatus.first?.tools?.first?.name, "mcp__bi-mcp__echo")

        // Unknown server (renamed in draft, not yet saved) surfaces a friendly toast without throwing.
        McpStubURLProtocol.handler = { _ in
            (400, #"{"error":{"code":"invalid_input","message":"unknown mcp server \"draft-name\""}}"#)
        }
        await store.reconnectMcpServer("draft-name")
        XCTAssertTrue(store.mcpReconnecting.isEmpty)
        // Existing status for the old server is preserved on failed reconnect.
        XCTAssertEqual(store.mcpStatus.first?.name, "bi-mcp")

        // Status fetch failure records mcpStatusError rather than silently clearing data.
        McpStubURLProtocol.handler = { _ in
            (500, #"{"error":{"code":"internal","message":"boom"}}"#)
        }
        await store.loadMcpStatus()
        XCTAssertNotNil(store.mcpStatusError)
        XCTAssertEqual(store.mcpStatus.count, 1)
    }

    @MainActor
    func testStaleLoadDoesNotOverwriteReconnectResult() async {
        let disconnected = #"{"servers":[{"name":"bi-mcp","connected":false,"error":"starting"}]}"#
        let connected = #"{"name":"bi-mcp","connected":true,"tools":[{"name":"mcp__bi-mcp__echo","local_name":"echo"}]}"#
        let gate = DispatchSemaphore(value: 0)
        let getStarted = XCTestExpectation(description: "GET /v1/mcp/servers started")

        let api = makeStubAPI { request in
            if request.url?.path.contains("/reconnect") == true {
                return (200, connected)
            }
            getStarted.fulfill()
            _ = gate.wait(timeout: .now() + 5)
            return (200, disconnected)
        }
        defer {
            gate.signal()
            McpStubURLProtocol.handler = nil
        }

        let store = SettingsStore(api: api)
        let loadTask = Task { await store.loadMcpStatus() }
        await fulfillment(of: [getStarted], timeout: 2)

        await store.reconnectMcpServer("bi-mcp")
        XCTAssertEqual(store.mcpStatus.first?.connected, true)

        gate.signal()
        await loadTask.value
        XCTAssertEqual(store.mcpStatus.first?.connected, true, "stale GET overwrote reconnect status")
        XCTAssertEqual(store.mcpStatus.first?.tools?.count, 1)
        XCTAssertFalse(store.mcpStatusLoading)
    }

    @MainActor
    func testOverlappingLoadsLatestWins() async {
        let oldPayload = #"{"servers":[{"name":"old-srv","connected":false}]}"#
        let newPayload = #"{"servers":[{"name":"new-srv","connected":true}]}"#
        let gate = DispatchSemaphore(value: 0)
        let firstStarted = XCTestExpectation(description: "first GET started")
        let counterLock = NSLock()
        var callCount = 0

        let api = makeStubAPI { _ in
            counterLock.lock()
            callCount += 1
            let isFirst = callCount == 1
            counterLock.unlock()
            if isFirst {
                firstStarted.fulfill()
                _ = gate.wait(timeout: .now() + 5)
                return (200, oldPayload)
            }
            return (200, newPayload)
        }
        defer {
            gate.signal()
            McpStubURLProtocol.handler = nil
        }

        let store = SettingsStore(api: api)
        let first = Task { await store.loadMcpStatus() }
        await fulfillment(of: [firstStarted], timeout: 2)
        await store.loadMcpStatus()
        XCTAssertEqual(store.mcpStatus.first?.name, "new-srv")
        XCTAssertFalse(store.mcpStatusLoading)

        gate.signal()
        await first.value
        XCTAssertEqual(store.mcpStatus.first?.name, "new-srv")
        XCTAssertFalse(store.mcpStatusLoading)
    }

    @MainActor
    func testCancelledLoadDoesNotSurfaceError() async {
        let gate = DispatchSemaphore(value: 0)
        let getStarted = XCTestExpectation(description: "GET started before cancel")

        let api = makeStubAPI { _ in
            getStarted.fulfill()
            _ = gate.wait(timeout: .now() + 5)
            return (200, #"{"servers":[]}"#)
        }
        defer {
            gate.signal()
            McpStubURLProtocol.handler = nil
        }

        let store = SettingsStore(api: api)
        let task = Task { await store.loadMcpStatus() }
        await fulfillment(of: [getStarted], timeout: 2)
        XCTAssertTrue(store.mcpStatusLoading)

        task.cancel()
        gate.signal()
        await task.value
        XCTAssertNil(store.mcpStatusError)
        XCTAssertFalse(store.mcpStatusLoading)
        XCTAssertTrue(store.mcpStatus.isEmpty)
    }

    @MainActor
    private func makeStubAPI(_ handler: @escaping (URLRequest) -> (Int, String)) -> APIClient {
        McpStubURLProtocol.handler = handler
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [McpStubURLProtocol.self]
        return APIClient(
            baseURL: URL(string: "http://mcp-test.local")!,
            token: "test",
            session: URLSession(configuration: config),
        )
    }
}
