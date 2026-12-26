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
import CoreGraphics
@testable import Loom
import Observation
import XCTest

private final class PromptURLProtocol: URLProtocol {
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var reply: ((URLRequest) throws -> (Int, Data))?

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let result: (Int, Data)
        do {
            if request.url?.path.hasSuffix("/prompts") == true {
                Self.requests.append(request)
            }
            result = try Self.reply!(request)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: result.0,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result.1)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Deterministic delayed responses exercise MainActor reentrancy in run stats.
private final class RunStatsURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var pending: [RunStatsURLProtocol] = []
    private nonisolated(unsafe) static var paths: [String] = []
    private nonisolated(unsafe) static var urls: [URL] = []
    private nonisolated(unsafe) static var requested: (() -> Void)?

    static func reset() {
        lock.lock()
        pending.removeAll()
        paths.removeAll()
        urls.removeAll()
        requested = nil
        lock.unlock()
    }

    static func count(_ suffix: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return paths.filter { $0.hasSuffix(suffix) }.count
    }

    static func query(_ suffix: String, occurrence: Int = 0) -> [String: String] {
        lock.lock()
        let matches = urls.filter { $0.path.hasSuffix(suffix) }
        let url = matches[occurrence]
        lock.unlock()
        return Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.compactMap { item in item.value.map { (item.name, $0) } } ?? [])
    }

    static func request(_ path: String, method: String? = nil) -> URLRequest? {
        lock.withLock {
            pending.first {
                $0.request.url?.path == path && (method == nil || $0.request.httpMethod == method)
            }?.request
        }
    }

    static func onRequest(_ callback: (() -> Void)?) {
        lock.lock()
        requested = callback
        lock.unlock()
    }

    static func complete(
        _ suffix: String, occurrence: Int = 0, body: String, status: Int = 200,
        file: StaticString = #filePath, line: UInt = #line,
    ) {
        let target = lock.withLock {
            let matches = pending.filter { $0.request.url?.path.hasSuffix(suffix) == true }
            guard matches.indices.contains(occurrence) else { return nil as RunStatsURLProtocol? }
            let target = matches[occurrence]
            pending.removeAll { $0 === target }
            return target
        }
        guard let target else {
            XCTFail("No pending request for \(suffix) at index \(occurrence)", file: file, line: line)
            return
        }
        target.respond(body, status: status)
    }

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.lock.lock()
        Self.paths.append(request.url!.path)
        Self.urls.append(request.url!)
        Self.pending.append(self)
        let callback = Self.requested
        Self.lock.unlock()
        callback?()
    }

    private func respond(_ body: String, status: Int) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Golden-wire decoding tests: the JSON literals below mirror what
/// `loom serve` actually puts on the wire (internal/runtimeevent/event.go,
/// internal/app/controller.go).
final class ProtocolDecodingTests: XCTestCase {
    private func decode<T: Decodable>(_: T.Type, _ json: String) throws -> T {
        try LoomJSON.decoder.decode(T.self, from: Data(json.utf8))
    }

    func testOptionalTurnClosureContract() throws {
        let legacy = try decode(Snapshot.self, #"{"state":"idle","session_id":"s","model_name":"m","turn_count":1,"event_seq":1}"#)
        XCTAssertNil(legacy.turnClosures)
        let snapshot = try decode(Snapshot.self, #"{"state":"idle","session_id":"s","model_name":"m","turn_count":1,"event_seq":1,"turn_closures":[{}, {"run_id":"r","outcome":"succeeded","final_answer_message_ids":["a"]}]}"#)
        XCTAssertEqual(snapshot.turnClosures, [TurnClosure(), TurnClosure(runId: "r", outcome: "succeeded", finalAnswerMessageIds: ["a"])])
        let missing = try decode(TurnClosure.self, #"{"run_id":"r"}"#)
        XCTAssertNil(missing.outcome)
        XCTAssertNil(missing.finalAnswerMessageIds)
        XCTAssertNil(missing.durationMs)
        let finish = try decode(TurnFinishedPayload.self, #"{"closure":{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["a"],"duration_ms":126000}}"#)
        XCTAssertEqual(finish.closure?.durationMs, 126_000)

        let needsUser = try decode(TurnFinishedPayload.self, #"{"closure":{"run_id":"r","outcome":"needs_user","final_answer_message_ids":["b","c"]}}"#)
        XCTAssertEqual(needsUser.closure, TurnClosure(runId: "r", outcome: "needs_user", finalAnswerMessageIds: ["b", "c"]))
    }

    func testBlockedPlanDecodesFromEventAndSnapshot() throws {
        let planJSON = #"""
        {"title":"Deploy","items":[
          {"index":1,"goal":"Prepare","status":"completed","evidence":["Ready"]},
          {"index":2,"goal":"Sign in","status":"blocked","blocker":"Sign in before continuing."},
          {"index":3,"goal":"Verify","status":"blocked"},
          {"index":4,"goal":"Publish","status":"future_status"}
        ]}
        """#
        let snapshot = try decode(Snapshot.self, #"{"state":"idle","session_id":"s","model_name":"m","turn_count":1,"event_seq":2,"plan":\#(planJSON)}"#)
        let event = try decode(RuntimeEvent.self, #"{"version":1,"sequence":2,"session_id":"s","kind":"plan.updated","durable":true,"payload":\#(planJSON)}"#)
        XCTAssertEqual(event.kind, .planUpdated)
        let update = try XCTUnwrap(try event.payload?.decoded(as: PlanPayload.self, using: LoomJSON.decoder))
        for plan in try [XCTUnwrap(snapshot.plan), update] {
            XCTAssertEqual(plan.items.map(\.status), ["completed", "blocked", "blocked", "future_status"])
            XCTAssertEqual(plan.items.map(\.blocker), [nil, "Sign in before continuing.", nil, nil])
            XCTAssertEqual(plan.items.first?.evidence, ["Ready"])
        }
    }

    func testSnapshotAuthoritativeRunIdentityIsOptional() throws {
        let legacy = try decode(Snapshot.self, #"{"state":"running","session_id":"s","model_name":"m","turn_count":1,"event_seq":1}"#)
        XCTAssertNil(legacy.runId)
        let current = try decode(Snapshot.self, #"{"state":"running","session_id":"s","run_id":"current","model_name":"m","turn_count":1,"event_seq":2}"#)
        XCTAssertEqual(current.runId, "current")
    }

    func testRuntimeEventEnvelope() throws {
        let event = try decode(RuntimeEvent.self, """
        {
          "version": 1, "sequence": 1236, "session_id": "sess_abc",
          "run_id": "run_1", "turn": 3, "kind": "model.text_delta",
          "time": "2026-09-19T10:20:30.123456789Z", "durable": false,
          "payload": {"request_id": "req_9", "delta": "hello"}
        }
        """)
        XCTAssertEqual(event.version, 1)
        XCTAssertEqual(event.sequence, 1236)
        XCTAssertEqual(event.sessionId, "sess_abc")
        XCTAssertEqual(event.kind, .modelTextDelta)
        XCTAssertFalse(event.durable)

        let payload = try XCTUnwrap(try event.payload?.decoded(as: ModelDeltaPayload.self, using: LoomJSON.decoder))
        XCTAssertEqual(payload.requestId, "req_9")
        XCTAssertEqual(payload.delta, "hello")
    }

    func testUnknownEventKindDecodesAsUnknown() throws {
        let event = try decode(RuntimeEvent.self, """
        {"version":1,"sequence":1,"session_id":"s","kind":"future.new_kind","durable":false}
        """)
        XCTAssertEqual(event.kind, .unknown)
    }

    func testSessionApprovalModeRequiresKnownModeAndCapability() throws {
        XCTAssertEqual(SessionApprovalMode.allCases.map(\.rawValue), ["request-approval", "auto-review", "full-access"])
        let status = try decode(SessionApprovalModeResponse.self, #"{"mode":"auto-review","full_access_allowed":false}"#)
        XCTAssertEqual(status, SessionApprovalModeResponse(mode: .autoReview, fullAccessAllowed: false))
        XCTAssertThrowsError(try decode(SessionApprovalModeResponse.self, #"{"mode":"request-approval"}"#))
        XCTAssertThrowsError(try decode(SessionApprovalModeResponse.self, #"{"mode":"other","full_access_allowed":true}"#))
    }

    func testApprovalRequestedPayload() throws {
        let payload = try decode(ApprovalRequestedPayload.self, """
        {
          "approval_id": "evt_1", "call_id": "call_2", "tool_name": "run_cmd",
          "source": "builtin", "risk": 3, "description": "rm -rf build/",
          "args_hash": "deadbeef", "read_paths": ["a.go"],
          "write_paths": ["b.go"], "arguments": {"cmd": "rm -rf build/"}
        }
        """)
        XCTAssertEqual(payload.approvalId, "evt_1")
        XCTAssertEqual(payload.risk, 3)
        XCTAssertEqual(payload.readPaths, ["a.go"])
        XCTAssertEqual(payload.arguments?["cmd"]?.stringValue, "rm -rf build/")
    }

    func testApprovalResolvedPayloadDecodesOptionalReason() throws {
        let automatic = try decode(ApprovalResolvedPayload.self, #"{"approval_id":"review","decision":"deny","reviewer":"auto_review","reason":"Outside the workspace."}"#)
        XCTAssertEqual(automatic.approvalId, "review")
        XCTAssertEqual(automatic.decision, "deny")
        XCTAssertEqual(automatic.reviewer, .autoReview)
        XCTAssertEqual(automatic.reason, "Outside the workspace.")

        let human = try decode(ApprovalResolvedPayload.self, #"{"approval_id":"approval","decision":"allow","reviewer":"human"}"#)
        XCTAssertEqual(human.reviewer, .human)
        XCTAssertNil(human.reason)

        let legacy = try decode(ApprovalResolvedPayload.self, #"{"approval_id":"approval","decision":"allow"}"#)
        XCTAssertNil(legacy.reviewer)
        XCTAssertNil(legacy.reason)
    }

    func testSnapshotWithPendingRequestsAndFractionalDate() throws {
        let snapshot = try decode(Snapshot.self, """
        {
          "state": "awaiting_approval", "session_id": "sess_abc",
          "model_name": "claude-opus", "provider_name": "anthropic",
          "context_window": 200000, "occupancy": 45000,
          "workspace_root": "/repo", "turn_count": 2,
          "usage": {"turns": 2, "tool_calls": 5, "input_tokens": 10000,
                    "output_tokens": 800, "cached_input_tokens": 9000,
                    "context_tokens": 45000, "reasoning_tokens": 0, "cost_usd": 0.12},
          "messages": [
            {"id": "msg_1", "role": "user", "status": "final",
             "parts": [{"kind": "text", "text": "hi"}],
             "created_at": "2026-09-19T10:00:00.5Z"}
          ],
          "pending_requests": [
            {"kind": "approval", "id": "evt_1",
             "approval": {"approval_id": "evt_1", "call_id": "c", "tool_name": "edit_file",
                          "risk": 2, "description": "edit", "args_hash": "h"}}
          ],
          "approval_results": [{"approval_id": "review", "call_id": "old-call", "run_id": "old-run",
                                "decision": "deny", "reviewer": "auto_review", "reason": "Outside scope"}],
          "event_seq": 42, "timestamp": "2026-09-19T10:20:30Z"
        }
        """)
        XCTAssertEqual(snapshot.state, .awaitingApproval)
        XCTAssertEqual(snapshot.eventSeq, 42)
        XCTAssertEqual(snapshot.occupancy, 45000)
        XCTAssertEqual(snapshot.messages?.count, 1)
        XCTAssertEqual(snapshot.pendingRequests?.count, 1)
        XCTAssertEqual(snapshot.approvalResults?.first?.callId, "old-call")
        XCTAssertEqual(snapshot.approvalResults?.first?.runId, "old-run")
        XCTAssertEqual(snapshot.approvalResults?.first?.reviewer, .autoReview)
        XCTAssertEqual(snapshot.approvalResults?.first?.reason, "Outside scope")

        let request = try XCTUnwrap(snapshot.pendingRequests?[0])
        XCTAssertEqual(request.kind, .approval)
        XCTAssertEqual(request.approval?.toolName, "edit_file")

        guard case let .text(text)? = snapshot.messages?.first?.parts.first else {
            return XCTFail("expected text part")
        }
        XCTAssertEqual(text, "hi")
    }

    func testSnapshotReasoningDial() throws {
        // The server seeds every new session's dial from the persisted
        // process-level preference; the composer capsule reads it from here.
        let snapshot = try decode(Snapshot.self, """
        {
        "state": "idle", "session_id": "sess_abc",
        "model_name": "claude-opus", "provider_name": "anthropic",
        "reasoning_effort": "auto", "reasoning_overridden": true,
        "turn_count": 0, "event_seq": 0
        }
        """)
        XCTAssertEqual(snapshot.reasoningEffort, "auto")
        XCTAssertEqual(snapshot.reasoningOverridden, true)
        XCTAssertNil(snapshot.reasoningFallbackFrom)
        let fallback = try decode(Snapshot.self, #"""
        {"state":"idle","session_id":"s","model_name":"m","turn_count":0,"event_seq":3,
         "reasoning_effort":"medium","reasoning_fallback_from":"auto"}
        """#)
        XCTAssertEqual(fallback.reasoningEffort, "medium")
        XCTAssertEqual(fallback.reasoningFallbackFrom, "auto")
    }

    func testReasoningChangedPayload() throws {
        // Mirrors runtimeevent.ReasoningChangedPayload (effective/overridden),
        // consumed by SessionStore to sync the dial across attached clients.
        let payload = try decode(ReasoningChangedPayload.self, """
        {"effective": {"effort": "high", "budget_tokens": 0}, "overridden": true}
        """)
        XCTAssertEqual(payload.effective?.effort, "high")
        XCTAssertEqual(payload.overridden, true)
        XCTAssertNil(payload.fallbackFrom)
        XCTAssertNil(payload.model)

        let fallback = try decode(ReasoningChangedPayload.self, #"""
        {"effective":{"budget_tokens":8192},"overridden":false,"fallback_from":"high",
         "model":{"provider":"p","name":"m","context_window":128000,
                  "window":{"nominal":128000,"effective":100000,"compact_trigger":80000,"compact_target":60000}}}
        """#)
        XCTAssertEqual(fallback.effective?.label, "budget:8192")
        XCTAssertEqual(fallback.overridden, false)
        XCTAssertEqual(fallback.fallbackFrom, "high")
        XCTAssertEqual(fallback.model?.provider, "p")
        XCTAssertEqual(fallback.model?.name, "m")
        XCTAssertEqual(fallback.model?.contextWindow, 128_000)
        XCTAssertEqual(fallback.model?.window, ContextWindow(nominal: 128_000, effective: 100_000, compactTrigger: 80000, compactTarget: 60000))

        // An empty effective (dial cleared to the model default) decodes too.
        let cleared = try decode(ReasoningChangedPayload.self, """
        {"effective": {}, "overridden": false}
        """)
        XCTAssertNil(cleared.effective?.effort)
        XCTAssertEqual(cleared.overridden, false)
    }

    func testSettingsReceiptDecodesGoFieldNamesAndLegacyModelMetadata() throws {
        let reasoning = try decode(APIClient.SetReasoningResponse.self, #"""
        {"Effective":{"effort":"off"},"Overridden":false,"fallback_from":"high","event_seq":42,
         "model":{"provider":"p","name":"m"}}
        """#)
        XCTAssertEqual(reasoning.effective?.label, "off")
        XCTAssertEqual(reasoning.overridden, false)
        XCTAssertEqual(reasoning.fallbackFrom, "high")
        XCTAssertEqual(reasoning.eventSeq, 42)
        XCTAssertEqual(reasoning.model, ModelSelection(provider: "p", name: "m", contextWindow: nil, window: nil))

        let legacy = try decode(APIClient.SetModelResponse.self, #"""
        {"Meta":{"Reasoning":{"BudgetTokens":8000},"ContextWindow":16000},"Window":null}
        """#)
        XCTAssertNil(legacy.reasoning)
        XCTAssertNil(legacy.window)
        XCTAssertEqual(legacy.meta?.reasoning?.label, "budget:8000")
        XCTAssertEqual(legacy.meta?.contextWindow, 16000)
    }

    func testSnapshotCursorAfterTerminalEventAndRejectedReplay() {
        // The server can project idle before publishing turn.finished (seq 42),
        // so a subsequent snapshot with watermark 41 must not replay it.
        XCTAssertEqual(SessionStore.reconciledCursor(previous: 42, snapshot: 41, reset: false), 42)
        XCTAssertEqual(SessionStore.reconciledCursor(previous: 42, snapshot: 45, reset: false), 45)
        // server.resync rejects the old cursor; the next attach must use the
        // snapshot's watermark, including after a new instance resets sequences.
        XCTAssertEqual(SessionStore.reconciledCursor(previous: 42, snapshot: 41, reset: true), 41)
        XCTAssertEqual(SessionStore.reconciledCursor(previous: 42, snapshot: 3, reset: true), 3)
    }

    func testContentPartToolCallAndResult() throws {
        let message = try decode(Message.self, """
        {"id": "m", "role": "assistant", "parts": [
          {"kind": "reasoning", "reasoning": {"text": "hmm", "duration_ms": 1200}},
          {"kind": "tool_call", "tool_call": {"id": "c1", "name": "read_file",
             "arguments": {"path": "main.go"}}},
          {"kind": "tool_result", "tool_result": {"call_id": "c1", "status": "success",
             "content": [{"kind": "text", "text": "package main"}]}}
        ]}
        """)
        XCTAssertEqual(message.parts.count, 3)
        guard case let .reasoning(reasoning) = message.parts[0] else {
            return XCTFail("expected reasoning part")
        }
        XCTAssertEqual(reasoning.text, "hmm")
        guard case let .toolCall(call) = message.parts[1] else {
            return XCTFail("expected tool_call part")
        }
        XCTAssertEqual(call.arguments?["path"]?.stringValue, "main.go")
        guard case let .toolResult(result) = message.parts[2] else {
            return XCTFail("expected tool_result part")
        }
        XCTAssertEqual(result.status, "success")
    }

    /// view_image marks its artifact part model_only (hidden from display
    /// channels); present_image marks it present_only (display-only). The
    /// flags are part-level siblings of the nested artifact payload.
    func testArtifactPartDisplayFlags() throws {
        let message = try decode(Message.self, """
        {"id": "m", "role": "assistant", "parts": [
          {"kind": "artifact_ref",
           "artifact": {"id": "art_1", "size": 42, "media_type": "image/png"},
           "model_only": true},
          {"kind": "artifact_ref",
           "artifact": {"id": "art_2", "size": 7, "media_type": "image/png"},
           "present_only": true},
          {"kind": "artifact_ref",
           "artifact": {"id": "art_3", "size": 1}}
        ]}
        """)
        guard case let .artifact(modelBound) = message.parts[0] else {
            return XCTFail("expected artifact part")
        }
        XCTAssertTrue(modelBound.modelOnly)
        XCTAssertFalse(modelBound.presentOnly)
        XCTAssertEqual(modelBound.id, "art_1")
        XCTAssertEqual(modelBound.mediaType, "image/png")

        guard case let .artifact(presentBound) = message.parts[1] else {
            return XCTFail("expected artifact part")
        }
        XCTAssertFalse(presentBound.modelOnly)
        XCTAssertTrue(presentBound.presentOnly)

        // Older records carry no flags: both default to false.
        guard case let .artifact(legacy) = message.parts[2] else {
            return XCTFail("expected artifact part")
        }
        XCTAssertFalse(legacy.modelOnly)
        XCTAssertFalse(legacy.presentOnly)
    }

    /// tool.completed carries display-bound artifact refs for live
    /// rendering (runtimeevent.ToolCompletedPayload.Artifacts).
    func testToolCompletedPayloadWithArtifacts() throws {
        let payload = try decode(ToolCompletedPayload.self, """
        {
          "call_id": "c1", "tool_name": "present_image", "status": "success",
          "duration_ms": 19, "preview": "image: plot.png · image/png · 7 bytes",
          "artifacts": [{"id": "art_9", "size": 7, "media_type": "image/png"}]
        }
        """)
        XCTAssertEqual(payload.status, .success)
        let artifacts = try XCTUnwrap(payload.artifacts)
        XCTAssertEqual(artifacts.count, 1)
        XCTAssertEqual(artifacts[0].id, "art_9")
        XCTAssertEqual(artifacts[0].mediaType, "image/png")
        // Wire refs never carry part-level flags: they default to false,
        // and the server has already excluded model_only artifacts.
        XCTAssertFalse(artifacts[0].modelOnly)

        let bare = try decode(ToolCompletedPayload.self, """
        {"call_id": "c2", "tool_name": "run_cmd", "status": "success"}
        """)
        XCTAssertNil(bare.artifacts)
        XCTAssertNil(bare.errorCode)

        let denied = try decode(ToolCompletedPayload.self, #"""
        {"call_id":"c3","tool_name":"run_cmd","status":"error","error":"permission_denied","error_message":"Not approved"}
        """#)
        XCTAssertEqual(denied.errorCode, "permission_denied")
        XCTAssertEqual(denied.errorMessage, "Not approved")
    }

    func testSessionSummaryList() throws {
        let list = try decode(SessionListResponse.self, """
        {"sessions": [
          {"id": "sess_1", "created_at": "2026-09-19T08:00:00Z",
           "updated_at": "2026-09-19T09:00:00Z", "workspace_id": "ws_1",
           "state": "idle", "model_name": "claude-opus", "turn_count": 4,
           "title": "fix bloom filter"}
        ], "next_cursor": null}
        """)
        XCTAssertEqual(list.sessions.count, 1)
        XCTAssertEqual(list.sessions[0].title, "fix bloom filter")
        XCTAssertNotNil(list.sessions[0].updatedAt)
    }

    func testOnlySessionsWithNoHistoryOrPublicLinkQualifyForReuse() throws {
        let list = try decode(SessionListResponse.self, #"""
        {"sessions":[
          {"id":"unused","version":0,"state":"idle","has_share":false},
          {"id":"resumed","version":7,"state":"idle","turn_count":0,"has_share":false},
          {"id":"untitled-first-turn","version":0,"state":"idle","turn_count":1,"has_share":false},
          {"id":"subagent","version":0,"parent_session_id":"parent","has_share":false},
          {"id":"named","version":0,"state":"idle","title":"First prompt","has_share":false},
          {"id":"shared","version":0,"state":"idle","has_share":true},
          {"id":"unknown-share","version":0,"state":"idle"},
          {"id":"unknown-history","state":"idle","has_share":false}
        ]}
        """#)
        XCTAssertEqual(list.sessions.filter(\.isUnusedAndPrivate).map(\.id), ["unused"])
    }

    func testErrorModel() throws {
        let body = try decode(APIErrorBody.self, """
        {"error": {"code": "binding_mismatch", "message": "stale binding", "state": "running"}}
        """)
        XCTAssertEqual(body.error.code, "binding_mismatch")
        XCTAssertEqual(body.error.state, "running")
    }

    @MainActor
    func testStarterPromptFillsOnlyAnEmptyWritableComposerWithoutSending() async throws {
        let protocolMock = PromptURLProtocol.self
        protocolMock.requests = []
        var delegated = false
        protocolMock.reply = { _ in
            (200, Data("""
            {"state":"idle","session_id":"s","model_name":"test","turn_count":0,"event_seq":1,"delegated":\(delegated)}
            """.utf8))
        }
        defer { protocolMock.reply = nil; protocolMock.requests = [] }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [protocolMock]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let store = try SessionStore(sessionId: "s", api: APIClient(
            baseURL: XCTUnwrap(URL(string: "http://localhost")), token: "", session: session,
        ))
        let initialFocus = store.composerFocusRequest
        store.applyStarterPrompt("not loaded")
        XCTAssertTrue(store.composerDraft.isEmpty)
        XCTAssertEqual(store.composerFocusRequest, initialFocus)

        await store.refresh()
        XCTAssertTrue(store.isEmptyConversation)
        XCTAssertTrue(store.canApplyStarterPrompt)
        store.applyStarterPrompt(" \n")
        XCTAssertTrue(store.composerDraft.isEmpty)
        XCTAssertEqual(store.composerFocusRequest, initialFocus)
        store.applyStarterPrompt("了解这个工作区")
        XCTAssertEqual(store.composerDraft, "了解这个工作区")
        XCTAssertNotEqual(store.composerFocusRequest, initialFocus)
        XCTAssertTrue(store.isEmptyConversation)
        XCTAssertFalse(store.canApplyStarterPrompt)
        let focused = store.composerFocusRequest
        store.applyStarterPrompt("do not overwrite")
        XCTAssertEqual(store.composerDraft, "了解这个工作区")
        XCTAssertEqual(store.composerFocusRequest, focused)

        delegated = true
        store.composerDraft = ""
        await store.refresh()
        XCTAssertTrue(store.readOnly)
        store.applyStarterPrompt("read only")
        XCTAssertTrue(store.composerDraft.isEmpty)
        XCTAssertEqual(store.composerFocusRequest, focused)
        XCTAssertTrue(protocolMock.requests.isEmpty)
    }

    @MainActor
    func testPromptRetryReusesKeyAndPreservesDraft() async throws {
        let protocolMock = PromptURLProtocol.self
        protocolMock.requests = []
        protocolMock.reply = { request in
            if request.url?.path.hasSuffix("/snapshot") == true {
                return (200, Data(#"{"state":"idle","session_id":"s","model_name":"test","turn_count":0,"event_seq":0}"#.utf8))
            }
            if protocolMock.requests.count == 1 {
                throw URLError(.networkConnectionLost) // submission may have succeeded
            }
            return (200, Data(#"{"turn":1,"deduplicated":true}"#.utf8))
        }
        defer { protocolMock.reply = nil; protocolMock.requests = [] }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [protocolMock]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let store = try SessionStore(sessionId: "s", api: APIClient(
            baseURL: XCTUnwrap(URL(string: "http://localhost")), token: "", session: session,
        ))
        await store.refresh()
        store.composerDraft = "  hello  "
        XCTAssertTrue(store.canReuseAsEmptySession)
        let first = try XCTUnwrap(store.sendComposerDraft())
        XCTAssertFalse(store.canReuseAsEmptySession)
        XCTAssertFalse(store.isEmptyConversation)
        XCTAssertNil(store.sendComposerDraft()) // in-flight submission is claimed synchronously
        store.composerDraft = "new draft"
        await first.value
        XCTAssertEqual(store.composerDraft, "  hello  \nnew draft")
        XCTAssertFalse(store.sendingPrompt)
        XCTAssertFalse(store.canReuseAsEmptySession) // the request may have been committed

        store.composerDraft = "  hello  "
        let retry = try XCTUnwrap(store.sendComposerDraft())
        await retry.value
        XCTAssertEqual(protocolMock.requests.count, 2)
        XCTAssertEqual(protocolMock.requests[0].value(forHTTPHeaderField: "Idempotency-Key"),
                       protocolMock.requests[1].value(forHTTPHeaderField: "Idempotency-Key"))
        XCTAssertEqual(store.composerDraft, "")
        XCTAssertFalse(store.canReuseAsEmptySession) // even before a new snapshot or turn.started
        XCTAssertFalse(store.isEmptyConversation)
        XCTAssertFalse(store.canApplyStarterPrompt)

        // After an acknowledged retry, an identical message is a NEW intent.
        store.composerDraft = "hello"
        await store.sendComposerDraft()?.value
        XCTAssertEqual(protocolMock.requests.count, 3)
        XCTAssertNotEqual(protocolMock.requests[1].value(forHTTPHeaderField: "Idempotency-Key"),
                          protocolMock.requests[2].value(forHTTPHeaderField: "Idempotency-Key"))
    }

    @MainActor
    func testRejectedPromptGetsNewKey() async throws {
        let protocolMock = PromptURLProtocol.self
        protocolMock.requests = []
        protocolMock.reply = { request in
            if request.url?.path.hasSuffix("/snapshot") == true {
                return (200, Data(#"{"state":"idle","session_id":"s","model_name":"test","turn_count":0,"event_seq":0}"#.utf8))
            }
            if protocolMock.requests.count == 1 {
                return (400, Data(#"{"error":{"code":"invalid_input","message":"rejected"}}"#.utf8))
            }
            return (202, Data(#"{"turn":1}"#.utf8))
        }
        defer { protocolMock.reply = nil; protocolMock.requests = [] }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [protocolMock]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let store = try SessionStore(sessionId: "s", api: APIClient(
            baseURL: XCTUnwrap(URL(string: "http://localhost")), token: "", session: session,
        ))
        await store.refresh()
        store.composerDraft = "hello"
        await store.sendComposerDraft()?.value
        XCTAssertEqual(store.composerDraft, "hello")
        XCTAssertTrue(store.canReuseAsEmptySession)
        XCTAssertTrue(store.isEmptyConversation)
        XCTAssertFalse(store.canApplyStarterPrompt)
        await store.sendComposerDraft()?.value
        XCTAssertEqual(protocolMock.requests.count, 2)
        XCTAssertNotEqual(protocolMock.requests[0].value(forHTTPHeaderField: "Idempotency-Key"),
                          protocolMock.requests[1].value(forHTTPHeaderField: "Idempotency-Key"))
    }

    @MainActor
    func testImageOnlyPromptRestoresDraftAndRetriesExactBytes() async throws {
        let protocolMock = PromptURLProtocol.self
        protocolMock.requests = []
        protocolMock.reply = { request in
            if request.url?.path.hasSuffix("/snapshot") == true {
                return (200, Data(#"{"state":"idle","session_id":"s","provider_name":"p","model_name":"vision","turn_count":0,"event_seq":0}"#.utf8))
            }
            if protocolMock.requests.count <= 2 {
                throw URLError(.networkConnectionLost)
            }
            return (202, Data(#"{"turn":1}"#.utf8))
        }
        defer { protocolMock.reply = nil; protocolMock.requests = [] }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [protocolMock]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let store = try SessionStore(sessionId: "s", api: APIClient(
            baseURL: XCTUnwrap(URL(string: "http://localhost")), token: "", session: session,
        ))
        store.modelCatalog = try LoomJSON.decoder.decode(MetaModels.self, from: Data(#"""
        {"default":"q/vision","models":[{"provider":"q","name":"vision"},{"provider":"p","name":"vision","modalities":["text","image"]}]}
        """#.utf8))
        await store.refresh()
        XCTAssertTrue(store.supportsImageInput)
        let first = try XCTUnwrap(store.importComposerImages([.clipboard(makeComposerImage(color: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)))]))
        XCTAssertFalse(store.canSendDraft)
        await first.value
        let original = try XCTUnwrap(store.composerImages.first)
        XCTAssertTrue(store.canSendDraft)
        XCTAssertFalse(store.canApplyStarterPrompt)

        await store.sendComposerDraft()?.value
        XCTAssertEqual(store.composerImages.map(\.id), [original.id])
        XCTAssertEqual(store.composerDraft, "")
        XCTAssertNotNil(store.lastError)
        let firstRequest = try XCTUnwrap(protocolMock.requests.first)
        XCTAssertEqual(try jsonBody(firstRequest), .object([
            "prompt": .string(""), "images": .array([.object([
                "media_type": .string(original.image.mediaType), "data": .string(original.image.data.base64EncodedString()),
            ])]),
        ]))

        await store.sendComposerDraft()?.value
        XCTAssertEqual(store.composerImages.map(\.id), [original.id])
        XCTAssertEqual(protocolMock.requests.count, 2)
        XCTAssertEqual(protocolMock.requests[1].value(forHTTPHeaderField: "Idempotency-Key"),
                       firstRequest.value(forHTTPHeaderField: "Idempotency-Key"))

        store.removeComposerImage(original.id)
        try await store.importComposerImages([.clipboard(makeComposerImage(color: CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)))])?.value
        XCTAssertNotEqual(store.composerImages.first?.image, original.image)
        await store.sendComposerDraft()?.value
        XCTAssertEqual(protocolMock.requests.count, 3)
        XCTAssertNotEqual(protocolMock.requests[2].value(forHTTPHeaderField: "Idempotency-Key"),
                          firstRequest.value(forHTTPHeaderField: "Idempotency-Key"))
        XCTAssertTrue(store.composerImages.isEmpty)
    }

    @MainActor
    func testImageImportAndSendingFollowActiveModelAndTurn() async throws {
        let protocolMock = PromptURLProtocol.self
        protocolMock.requests = []
        var busy = false
        protocolMock.reply = { request in
            switch request.url?.lastPathComponent {
            case "snapshot":
                let state = busy ? "running" : "idle"
                return (200, Data(#"{"state":"\#(state)","session_id":"s","provider_name":"p","model_name":"text","turn_count":0,"event_seq":1}"#.utf8))
            case "model": return (200, Data(#"{"Reasoning":{"event_seq":2,"model":{"provider":"p","name":"vision"}}}"#.utf8))
            case "prompts" where protocolMock.requests.count == 1:
                return (400, Data(#"{"error":{"code":"invalid_input","message":"image attachments cannot be queued"}}"#.utf8))
            default: return (202, Data(#"{"steered":true,"queue_revision":1}"#.utf8))
            }
        }
        defer { protocolMock.reply = nil; protocolMock.requests = [] }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [protocolMock]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let store = try SessionStore(sessionId: "s", api: APIClient(
            baseURL: XCTUnwrap(URL(string: "http://localhost")), token: "", session: session,
        ))
        let vision = MetaModels.ModelInfo(provider: "p", name: "vision", contextWindow: nil, reasoning: nil, modalities: ["image"])
        let text = MetaModels.ModelInfo(provider: "p", name: "text", contextWindow: nil, reasoning: nil)
        store.modelCatalog = MetaModels(models: [vision, text], default: vision.id)
        let png = try makeComposerImage(color: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        await store.refresh()
        XCTAssertFalse(store.supportsImageInput, "the global default is not this session's model")
        XCTAssertNil(store.importComposerImages([.clipboard(png)]))
        let switched = await store.pickModel(vision)?.value
        XCTAssertEqual(switched, true)
        XCTAssertTrue(store.supportsImageInput)
        await store.importComposerImages([.clipboard(png)])?.value
        let attachment = try XCTUnwrap(store.composerImages.first)

        store.composerDraft = "look at this"
        busy = true
        await store.refresh()
        XCTAssertTrue(store.isBusy)
        XCTAssertFalse(store.canSendDraft)
        XCTAssertNil(store.sendComposerDraft())
        XCTAssertTrue(protocolMock.requests.isEmpty)
        XCTAssertEqual(store.composerImages.first?.id, attachment.id)

        busy = false
        await store.refresh()
        store.modelCatalog = MetaModels(models: [text, MetaModels.ModelInfo(provider: "p", name: "vision", contextWindow: nil, reasoning: nil)], default: text.id)
        XCTAssertFalse(store.canSendDraft)
        XCTAssertEqual(store.composerImages.first?.id, attachment.id)
        store.modelCatalog = MetaModels(models: [text], default: text.id)
        XCTAssertTrue(store.canSendDraft, "an unknown model is validated by the server, not the catalog default")
        store.modelCatalog = nil
        XCTAssertTrue(store.canSendDraft, "a catalog fetch failure must not make the image draft unsendable")
        await store.sendComposerDraft()?.value
        XCTAssertEqual(store.composerDraft, "look at this", "a server rejection after a busy-state race restores the text")
        XCTAssertEqual(store.composerImages.first?.id, attachment.id)
        XCTAssertNotNil(store.lastError)

        store.modelCatalog = MetaModels(models: [vision, text], default: text.id)
        await store.sendComposerDraft()?.value
        XCTAssertEqual(store.composerDraft, "")
        XCTAssertEqual(store.composerImages.first?.id, attachment.id, "legacy servers can accept only the text")
        XCTAssertNotNil(store.lastError)
        XCTAssertEqual(protocolMock.requests.count, 2)
        XCTAssertEqual(try jsonBody(protocolMock.requests[1])["prompt"], .string("look at this"))
    }

    @MainActor
    func testComposerExtractsImagePasteboardWithoutConsumingPlainText() throws {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 160, height: 80))
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        let editor = ComposerNSTextView(frame: .zero, textContainer: container)
        editor.string = "existing text"
        XCTAssertEqual(editor.string, "existing text")
        var imported: [ComposerImageSource] = []
        editor.onImportImages = { imported = $0 }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(pasteboard.setString("pasted code", forType: .string))
        XCTAssertFalse(editor.importImages(from: pasteboard))
        XCTAssertTrue(imported.isEmpty)

        pasteboard.clearContents()
        let data = try makeComposerImage(color: CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1), type: .tiff, width: 1700)
        XCTAssertTrue(pasteboard.setData(data, forType: .tiff))
        XCTAssertTrue(editor.importImages(from: pasteboard))
        let image = try XCTUnwrap(imported.first).load()
        let decoded = try XCTUnwrap(NSBitmapImageRep(data: image.image.data))
        XCTAssertEqual(decoded.pixelsWide, 1568)
        XCTAssertEqual(image.thumbnail.width, 144)
        XCTAssertEqual(editor.string, "existing text")
        XCTAssertThrowsError(try ComposerImageSource.clipboard(Data("not an image".utf8)).load())

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("dragged image.tiff")
        try data.write(to: file)
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([file as NSURL]))
        XCTAssertTrue(editor.importImages(from: pasteboard))
        guard case let .file(url) = imported.first else { return XCTFail("expected the dragged file URL") }
        XCTAssertEqual(url.path, file.path)
        XCTAssertEqual(try imported[0].load().name, "dragged image.tiff")
        XCTAssertEqual(editor.string, "existing text")
    }

    @MainActor
    private func makeComposerImage(color: CGColor, type: NSBitmapImageRep.FileType = .png, width: Int = 1) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: 10, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ))
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: width, height: 10))
        let bitmap = try NSBitmapImageRep(cgImage: XCTUnwrap(context.makeImage()))
        return try XCTUnwrap(bitmap.representation(using: type, properties: [:]))
    }

    @MainActor
    func testSnapshotRebuildUsesFinalStateMessagesAndSummaries() async throws {
        let protocolMock = PromptURLProtocol.self
        protocolMock.requests = []
        protocolMock.reply = { _ in
            (200, Data(#"{"state":"idle","session_id":"s","model_name":"test","turn_count":1,"event_seq":1,"messages":[{"id":"a1","role":"assistant","status":"final","metadata":{"run_id":"a"},"parts":[{"kind":"text","text":"done"}]}],"turn_summaries":[{"run_id":"a","turn":1,"changes":[{"path":"f.txt","created":true,"edits":1}]}]}"#.utf8))
        }
        defer { protocolMock.reply = nil; protocolMock.requests = [] }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [protocolMock]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let store = try SessionStore(sessionId: "s", api: APIClient(
            baseURL: XCTUnwrap(URL(string: "http://localhost")), token: "", session: session,
        ))
        await store.refresh()
        XCTAssertEqual(store.transcript.rows.map(\.id), ["a1", "tsm-a"])
        await store.refresh()
        XCTAssertEqual(store.transcript.rows.map(\.id), ["a1", "tsm-a"])
    }

    @MainActor
    func testTurnFailureSnapshotIsContextualAndDismissalSurvivesRefresh() async throws {
        let protocolMock = PromptURLProtocol.self
        protocolMock.requests = []
        protocolMock.reply = { _ in
            (200, Data(#"{"state":"idle","session_id":"s","model_name":"test","turn_count":1,"event_seq":1,"last_error":{"message":"provider unavailable"}}"#.utf8))
        }
        defer { protocolMock.reply = nil; protocolMock.requests = [] }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [protocolMock]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let store = try SessionStore(sessionId: "s", api: APIClient(
            baseURL: XCTUnwrap(URL(string: "http://localhost")), token: "", session: session,
        ))

        await store.refresh()
        XCTAssertEqual(store.turnFeedback, .failed("provider unavailable"))
        XCTAssertEqual(store.visibleTurnFailure, "provider unavailable")
        XCTAssertNil(store.lastError)

        store.dismissTurnFailure()
        await store.refresh()
        XCTAssertNil(store.visibleTurnFailure)
        XCTAssertEqual(store.turnFeedback, .failed("provider unavailable"))
    }

    @MainActor
    func testContinuePreparesEditableDraftWithoutSubmitting() async throws {
        let protocolMock = PromptURLProtocol.self
        protocolMock.requests = []
        protocolMock.reply = { _ in
            (200, Data(#"{"state":"idle","session_id":"s","model_name":"test","turn_count":1,"event_seq":1,"last_error":{"message":"request interrupted"}}"#.utf8))
        }
        defer { protocolMock.reply = nil; protocolMock.requests = [] }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [protocolMock]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let store = try SessionStore(sessionId: "s", api: APIClient(
            baseURL: XCTUnwrap(URL(string: "http://localhost")), token: "", session: session,
        ))
        await store.refresh()

        store.composerDraft = "my unfinished draft"
        XCTAssertFalse(store.prepareContinuation())
        XCTAssertEqual(store.composerDraft, "my unfinished draft")
        store.composerDraft = ""
        let focusRequest = store.composerFocusRequest
        XCTAssertFalse(store.canRestoreLastPrompt)
        XCTAssertFalse(store.restoreLastPrompt())
        XCTAssertEqual(store.composerFocusRequest, focusRequest)
        XCTAssertTrue(store.prepareContinuation())
        XCTAssertTrue(store.composerDraft.contains("do not repeat completed actions"))
        XCTAssertNotEqual(store.composerFocusRequest, focusRequest)
        XCTAssertTrue(protocolMock.requests.isEmpty)
        XCTAssertFalse(store.prepareContinuation())
    }

    @MainActor
    func testRestoreLastPromptPreservesExistingDraftAndRequiresExplicitSend() async throws {
        let protocolMock = PromptURLProtocol.self
        protocolMock.requests = []
        protocolMock.reply = { request in
            if request.url?.path.hasSuffix("/snapshot") == true {
                return (200, Data(#"""
                {"state":"idle","session_id":"s","model_name":"test","turn_count":1,"event_seq":1,
                 "last_error":{"message":"provider unavailable"},"messages":[
                    {"id":"u1","role":"user","status":"final","parts":[{"kind":"text","text":"previous prompt"}]},
                    {"id":"internal","role":"user","status":"final","metadata":{"kind":"goal_continue"},
                     "parts":[{"kind":"text","text":"internal continuation"}]}
                 ]}
                """#.utf8))
            }
            return (202, Data(#"{"turn":2}"#.utf8))
        }
        defer { protocolMock.reply = nil; protocolMock.requests = [] }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [protocolMock]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let store = try SessionStore(sessionId: "s", api: APIClient(
            baseURL: XCTUnwrap(URL(string: "http://localhost")), token: "", session: session,
        ))
        await store.refresh()
        let focusRequest = store.composerFocusRequest
        XCTAssertTrue(store.canRestoreLastPrompt)

        store.composerDraft = "unsent text"
        XCTAssertFalse(store.canRestoreLastPrompt)
        XCTAssertFalse(store.restoreLastPrompt())
        XCTAssertEqual(store.composerDraft, "unsent text")
        XCTAssertEqual(store.composerFocusRequest, focusRequest)

        store.composerDraft = ""
        XCTAssertTrue(store.restoreLastPrompt())
        XCTAssertEqual(store.composerDraft, "previous prompt")
        XCTAssertNotEqual(store.composerFocusRequest, focusRequest)
        XCTAssertEqual(store.visibleTurnFailure, "provider unavailable")
        XCTAssertFalse(store.canRestoreLastPrompt)
        XCTAssertTrue(protocolMock.requests.isEmpty)

        store.composerDraft = "previous prompt with edits"
        let submission = try XCTUnwrap(store.sendComposerDraft())
        await submission.value
        XCTAssertEqual(protocolMock.requests.count, 1)
        XCTAssertEqual(store.composerDraft, "")
    }

    @MainActor
    private func sessionListStore() throws -> (SessionListStore, URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RunStatsURLProtocol.self]
        let session = URLSession(configuration: config)
        return try (SessionListStore(api: APIClient(
            baseURL: XCTUnwrap(URL(string: "http://localhost")), token: "", session: session,
        )), session)
    }

    @MainActor
    func testSessionListLoadsAllPagesWithCursorAndDeduplicatesBeforeSorting() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try sessionListStore()
        defer { session.invalidateAndCancel() }
        let path = "/v1/sessions"
        var load: Task<Void, Never>!
        await waitForRunRequest { load = Task { await store.loadSessions() } }
        XCTAssertTrue(store.isLoading)
        XCTAssertEqual(RunStatsURLProtocol.query(path), ["limit": "200", "workspace_id": "all"])
        let second = expectation(description: "second session page")
        RunStatsURLProtocol.onRequest { second.fulfill() }
        RunStatsURLProtocol.complete(path, body: #"{"sessions":[{"id":"older","updated_at":"2026-09-19T08:00:00Z","title":"first"},{"id":"duplicate","updated_at":"2026-09-19T09:00:00Z","title":"original"}],"next_cursor":"next /+?"}"#)
        await fulfillment(of: [second], timeout: 5)
        RunStatsURLProtocol.onRequest(nil)
        XCTAssertTrue(store.isLoading)
        XCTAssertEqual(RunStatsURLProtocol.query(path, occurrence: 1),
                       ["limit": "200", "workspace_id": "all", "cursor": "next /+?"])
        RunStatsURLProtocol.complete(path, body: #"{"sessions":[{"id":"duplicate","updated_at":"2026-09-19T11:00:00Z","title":"later"},{"id":"newer","updated_at":"2026-09-19T10:00:00Z","title":"new"}],"next_cursor":""}"#)
        await load.value
        XCTAssertEqual(store.sessions.map(\.id), ["newer", "duplicate", "older"])
        XCTAssertEqual(store.sessions.first { $0.id == "duplicate" }?.title, "original")
        XCTAssertNil(store.loadError)
        XCTAssertFalse(store.isLoading)
        XCTAssertEqual(RunStatsURLProtocol.count(path), 2)
    }

    @MainActor
    func testSessionListEmptyCursorStopsAfterFirstPage() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try sessionListStore()
        defer { session.invalidateAndCancel() }
        let path = "/v1/sessions"
        var load: Task<Void, Never>!
        await waitForRunRequest { load = Task { await store.loadSessions() } }
        RunStatsURLProtocol.complete(path, body: #"{"sessions":[{"id":"session-1"}],"next_cursor":""}"#)
        await load.value
        XCTAssertEqual(store.sessions.map(\.id), ["session-1"])
        XCTAssertEqual(RunStatsURLProtocol.count(path), 1)
        XCTAssertNil(store.loadError)
        XCTAssertFalse(store.isLoading)
    }

    @MainActor
    func testSessionListRepeatedCursorDoesNotPublishPartialPages() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try sessionListStore()
        defer { session.invalidateAndCancel() }
        let path = "/v1/sessions"
        var load: Task<Void, Never>!
        await waitForRunRequest { load = Task { await store.loadSessions() } }
        let second = expectation(description: "repeated cursor page")
        RunStatsURLProtocol.onRequest { second.fulfill() }
        RunStatsURLProtocol.complete(path, body: #"{"sessions":[{"id":"partial"}],"next_cursor":"same"}"#)
        await fulfillment(of: [second], timeout: 5)
        RunStatsURLProtocol.onRequest(nil)
        RunStatsURLProtocol.complete(path, body: #"{"sessions":[{"id":"another"}],"next_cursor":"same"}"#)
        await load.value
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertNotNil(store.loadError)
        XCTAssertFalse(store.isLoading)
        XCTAssertEqual(RunStatsURLProtocol.count(path), 2)
    }

    func testWorkspaceDraftSuggestsNameWithoutRewritingPaths() {
        var draft = WorkspaceRegistrationDraft()
        XCTAssertFalse(draft.canRegister)
        XCTAssertNil(draft.pathError)
        XCTAssertEqual(draft.displayName, "")
        for path in ["~/repos/app", "repos/app", "file:///repos/app", "/srv/repos/alias/../other"] {
            draft.rootPath = path
            XCTAssertFalse(draft.canRegister, path)
            XCTAssertNotNil(draft.pathError, path)
        }

        draft.rootPath = "/srv/repos/项目 A/"
        XCTAssertTrue(draft.canRegister)
        XCTAssertEqual(draft.displayName, "项目 A")
        XCTAssertEqual(draft.registrationName, "项目 A")
        draft.displayName = "  Loom Workspace  "
        draft.rootPath = "/srv/repos/..other /./"
        XCTAssertEqual(draft.rootPath, "/srv/repos/..other /./")
        XCTAssertTrue(draft.canRegister)
        XCTAssertEqual(draft.registrationName, "Loom Workspace")
        draft.displayName = ""
        XCTAssertEqual(draft.registrationName, "..other ")
    }

    func testWorkspacePickerOnlyOfferedForLoopbackEndpoints() throws {
        for host in ["localhost", "LOCALHOST.", "127.0.0.1", "127.0.0.2", "[::1]", "[::ffff:127.0.0.1]"] {
            let url = try XCTUnwrap(URL(string: "http://\(host):7850"))
            XCTAssertTrue(WorkspaceRegistrationDraft.offersLocalPicker(for: url), host)
        }
        for host in ["192.168.1.2", "loom.example.test", "localhost.example.test", "[2001:db8::1]"] {
            let url = try XCTUnwrap(URL(string: "http://\(host):7850"))
            XCTAssertFalse(WorkspaceRegistrationDraft.offersLocalPicker(for: url), host)
        }
    }

    @MainActor
    func testWorkspaceRegistrationPublishesImmediatelyAndDiscardsOlderList() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try sessionListStore()
        defer {
            store.stop()
            session.invalidateAndCancel()
        }
        let path = "/v1/workspaces"
        var oldList: Task<Void, Never>!
        await waitForRunRequest { oldList = Task { await store.loadWorkspaces() } }
        var registration: Task<Workspace?, Error>!
        await waitForRunRequest {
            registration = Task { try await store.addWorkspace(rootPath: "/srv/alias/Project ", name: "My Project") }
        }
        // The pending GET and POST share a path. Match the registration by method.
        let request = try XCTUnwrap(RunStatsURLProtocol.request(path, method: "POST"))
        XCTAssertEqual(try jsonBody(request), .object([
            "root_path": .string("/srv/alias/Project "), "name": .string("My Project"),
        ]))
        let refresh = expectation(description: "workspace metadata refresh")
        RunStatsURLProtocol.onRequest { refresh.fulfill() }
        RunStatsURLProtocol.complete(path, occurrence: 1, body: #"{"workspace":{"id":"w","name":"My Project","root_path":"/srv/Project "}}"#)
        let added = try await registration.value
        XCTAssertEqual(added?.rootPath, "/srv/Project ")
        XCTAssertEqual(store.workspaces.map(\.id), ["w"])
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertEqual(RunStatsURLProtocol.count("/v1/sessions"), 0)

        await fulfillment(of: [refresh], timeout: 5)
        RunStatsURLProtocol.onRequest(nil)
        RunStatsURLProtocol.complete(path, body: #"{"workspaces":[]}"#)
        await oldList.value
        XCTAssertEqual(store.workspaces.map(\.id), ["w"])
        let metadataPublished = expectation(description: "latest workspace metadata applied")
        withObservationTracking {
            _ = store.workspaces
        } onChange: {
            metadataPublished.fulfill()
        }
        RunStatsURLProtocol.complete(path, body: #"{"workspaces":[{"id":"w","name":"My Project","root_path":"/srv/Project ","is_default":true}]}"#)
        await fulfillment(of: [metadataPublished], timeout: 5)
        XCTAssertEqual(store.defaultWorkspace?.id, "w")
        XCTAssertNil(store.loadError)
    }

    @MainActor
    func testReRegisteringWorkspaceKeepsOneRowAndItsExistingNameAndMetadata() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try sessionListStore()
        defer {
            store.stop()
            session.invalidateAndCancel()
        }
        let path = "/v1/workspaces"
        let workspaceList = #"{"workspaces":[{"id":"w","name":"Original","root_path":"/srv/repo","session_count":4,"is_default":true}]}"#
        var load: Task<Void, Never>!
        await waitForRunRequest { load = Task { await store.loadWorkspaces() } }
        RunStatsURLProtocol.complete(path, body: workspaceList)
        await load.value

        var registration: Task<Workspace?, Error>!
        await waitForRunRequest {
            registration = Task { try await store.addWorkspace(rootPath: "/srv/repo-alias", name: "Proposed Name") }
        }
        let refresh = expectation(description: "workspace metadata refresh")
        RunStatsURLProtocol.onRequest { refresh.fulfill() }
        RunStatsURLProtocol.complete(path, body: #"{"workspace":{"id":"w","name":"Original","root_path":"/srv/repo"}}"#)
        let reused = try await registration.value
        XCTAssertEqual(reused?.id, "w")
        XCTAssertEqual(reused?.name, "Original")
        XCTAssertEqual(store.workspaces.map(\.id), ["w"])
        XCTAssertEqual(store.defaultWorkspace?.id, "w")
        XCTAssertEqual(store.workspaces.first?.sessionCount, 4)
        await fulfillment(of: [refresh], timeout: 5)
        RunStatsURLProtocol.onRequest(nil)
        let metadataPublished = expectation(description: "workspace count refreshed")
        withObservationTracking {
            _ = store.workspaces
        } onChange: {
            metadataPublished.fulfill()
        }
        RunStatsURLProtocol.complete(path, body: workspaceList.replacingOccurrences(of: "\"session_count\":4", with: "\"session_count\":5"))
        await fulfillment(of: [metadataPublished], timeout: 5)
        XCTAssertEqual(store.workspaces.first?.sessionCount, 5)
    }

    @MainActor
    func testWorkspaceRegistrationErrorStaysOutOfTheSidebarList() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try sessionListStore()
        defer { session.invalidateAndCancel() }
        let path = "/v1/workspaces"
        var registration: Task<Workspace?, Error>!
        await waitForRunRequest {
            registration = Task { try await store.addWorkspace(rootPath: "/missing", name: "Missing") }
        }
        RunStatsURLProtocol.complete(path, body: #"{"error":{"code":"invalid_input","message":"directory does not exist"}}"#, status: 400)
        do {
            _ = try await registration.value
            XCTFail("Expected registration to fail")
        } catch let LoomAPIError.http(status, code, message) {
            XCTAssertEqual(status, 400)
            XCTAssertEqual(code, "invalid_input")
            XCTAssertEqual(message, "directory does not exist")
        }
        XCTAssertTrue(store.workspaces.isEmpty)
        XCTAssertNil(store.loadError)
        XCTAssertEqual(RunStatsURLProtocol.count(path), 1)
    }

    @MainActor
    func testNewSessionPublishesActiveRowAndRejectsDuplicateCreation() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try sessionListStore()
        defer {
            store.stop()
            session.invalidateAndCancel()
        }
        let path = "/v1/sessions"
        var stale: Task<Void, Never>!
        await waitForRunRequest { stale = Task { await store.loadSessions() } }

        var creation: Task<String?, Error>!
        await waitForRunRequest { creation = Task { try await store.newSession(workspaceId: "requested") } }
        XCTAssertTrue(store.isCreatingSession)
        XCTAssertEqual(RunStatsURLProtocol.query(path, occurrence: 1), ["limit": "200", "workspace_id": "requested"])
        let duringLookup = try await store.newSession(workspaceId: "requested")
        XCTAssertNil(duringLookup)
        XCTAssertEqual(RunStatsURLProtocol.count(path), 2)

        await waitForRunRequest {
            RunStatsURLProtocol.complete(path, occurrence: 1, body: #"""
            {"sessions":[
              {"id":"history","workspace_id":"requested","state":"idle","version":7,"has_share":false},
              {"id":"shared","workspace_id":"requested","state":"idle","version":0,"has_share":true},
              {"id":"may-be-starting-subagent","workspace_id":"requested","state":"closed","version":0,"has_share":false}
            ]}
            """#)
        }
        let post = try XCTUnwrap(RunStatsURLProtocol.request(path, method: "POST"))
        XCTAssertEqual(try jsonBody(post), .object(["workspace_id": .string("requested")]))
        let duringPost = try await store.newSession(workspaceId: "requested")
        XCTAssertNil(duringPost)
        RunStatsURLProtocol.complete(path, occurrence: 1,
                                     body: #"{"session_id":"new","state":"idle","workspace_id":"actual"}"#, status: 201)
        let created = try await creation.value
        XCTAssertEqual(created, "new")
        XCTAssertFalse(store.isCreatingSession)
        XCTAssertFalse(store.showArchived)
        XCTAssertFalse(store.sessionsAreArchived)
        XCTAssertEqual(store.sessions.map(\.id), ["new"])
        XCTAssertEqual(store.workspaceId(forSession: "new"), "actual")

        RunStatsURLProtocol.complete(path, body: #"{"sessions":[]}"#)
        await stale.value
        XCTAssertEqual(store.sessions.map(\.id), ["new"])

        var reopen: Task<String?, Error>!
        await waitForRunRequest { reopen = Task { try await store.newSession(workspaceId: "actual") } }
        let unused = #"{"sessions":[{"id":"new","workspace_id":"actual","state":"closed","version":0,"has_share":false}]}"#
        RunStatsURLProtocol.complete(path, body: unused)
        let reopened = try await reopen.value
        XCTAssertEqual(reopened, "new")
        XCTAssertEqual(store.sessions.map(\.id), ["new"])
    }

    @MainActor
    func testNewSessionReusesActiveSessionFromLaterPageWhileViewingArchive() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try sessionListStore()
        defer {
            store.stop()
            session.invalidateAndCancel()
        }
        let path = "/v1/sessions"
        var archive: Task<Void, Never>!
        await waitForRunRequest { archive = Task { await store.toggleArchivedView() } }
        RunStatsURLProtocol.complete(path, body: #"{"sessions":[{"id":"archived","workspace_id":"default","state":"idle","version":0,"has_share":false}]}"#)
        await archive.value
        XCTAssertTrue(store.sessionsAreArchived)

        var open: Task<String?, Error>!
        await waitForRunRequest { open = Task { try await store.newSession(preferredSessionId: "archived") } }
        // Without workspace metadata, omitting workspace_id scopes to the server default.
        XCTAssertEqual(RunStatsURLProtocol.query(path, occurrence: 1), ["limit": "200"])
        await waitForRunRequest {
            RunStatsURLProtocol.complete(path,
                                         body: #"{"sessions":[{"id":"used","workspace_id":"default","state":"idle","version":3}],"next_cursor":"older"}"#)
        }
        XCTAssertEqual(RunStatsURLProtocol.query(path, occurrence: 2), ["limit": "200", "cursor": "older"])
        RunStatsURLProtocol.complete(path, body: #"{"sessions":[{"id":"unused","workspace_id":"default","state":"idle","version":0,"has_share":false}],"next_cursor":""}"#)
        let reused = try await open.value
        XCTAssertEqual(reused, "unused")
        XCTAssertFalse(store.showArchived)
        XCTAssertFalse(store.sessionsAreArchived)
        XCTAssertEqual(store.sessions.map(\.id), ["unused"])
        XCTAssertEqual(RunStatsURLProtocol.count(path), 3)
    }

    @MainActor
    func testNewSessionPrefersCurrentOrDraftAndStaysInWorkspace() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (list, session) = try sessionListStore()
        defer {
            list.stop()
            session.invalidateAndCancel()
        }
        let path = "/v1/sessions"
        let rows = #"""
        {"sessions":[
          {"id":"other","workspace_id":"other-workspace","state":"idle","version":0,"has_share":false,"updated_at":"2026-12-19T09:00:00Z"},
          {"id":"current","workspace_id":"w","state":"idle","version":0,"has_share":false,"updated_at":"2026-12-19T08:00:00Z"},
          {"id":"draft","workspace_id":"w","state":"idle","version":0,"has_share":false}
        ]}
        """#
        var load: Task<Void, Never>!
        await waitForRunRequest { load = Task { await list.loadSessions() } }
        RunStatsURLProtocol.complete(path, body: rows)
        await load.value
        var draft: SessionStore!
        await waitForRunRequest { draft = list.store(for: "draft") }
        draft.pause()
        draft.composerDraft = "未发送的内容"

        var open: Task<String?, Error>!
        await waitForRunRequest {
            open = Task { try await list.newSession(workspaceId: "w", preferredSessionId: "other") }
        }
        RunStatsURLProtocol.complete(path, body: rows)
        let withDraft = try await open.value
        XCTAssertEqual(withDraft, "draft")
        XCTAssertEqual(draft.composerDraft, "未发送的内容")

        await waitForRunRequest {
            open = Task { try await list.newSession(workspaceId: "w", preferredSessionId: "current") }
        }
        RunStatsURLProtocol.complete(path, body: rows)
        let current = try await open.value
        XCTAssertEqual(current, "current")
        XCTAssertEqual(list.sessions.map(\.id), ["other", "current", "draft"])
        XCTAssertEqual(RunStatsURLProtocol.count(path), 3)
    }

    @MainActor
    func testNewSessionStopsAfterDisconnectDuringLookup() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (list, session) = try sessionListStore()
        defer { session.invalidateAndCancel() }
        let path = "/v1/sessions"
        var open: Task<String?, Error>!
        await waitForRunRequest { open = Task { try await list.newSession(workspaceId: "w") } }
        list.stop()
        RunStatsURLProtocol.complete(path, body: #"{"sessions":[],"next_cursor":"older"}"#)
        let result = try await open.value
        XCTAssertNil(result)
        XCTAssertFalse(list.isCreatingSession)
        XCTAssertTrue(list.sessions.isEmpty)
        XCTAssertEqual(RunStatsURLProtocol.count(path), 1)
    }

    @MainActor
    func testNewSessionDiscardsPagesSampledBeforeLocalArchive() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (list, session) = try sessionListStore()
        defer {
            list.stop()
            session.invalidateAndCancel()
        }
        let path = "/v1/sessions"
        var open: Task<String?, Error>!
        await waitForRunRequest { open = Task { try await list.newSession(workspaceId: "w") } }
        await waitForRunRequest {
            RunStatsURLProtocol.complete(path, body: #"{"sessions":[{"id":"unused","workspace_id":"w","state":"idle","version":0,"has_share":false}],"next_cursor":"later"}"#)
        }
        let archivePath = path + "/unused/archive"
        var archive: Task<Bool, Never>!
        await waitForRunRequest { archive = Task { await list.archiveSession("unused") } }
        await waitForRunRequest {
            RunStatsURLProtocol.complete(archivePath, body: #"{"archived":true}"#)
        }
        RunStatsURLProtocol.complete(path, occurrence: 1, body: #"{"sessions":[]}"#)
        let archived = await archive.value
        XCTAssertTrue(archived)
        RunStatsURLProtocol.complete(path, body: #"{"sessions":[]}"#)
        let result = try await open.value
        XCTAssertNil(result)
        XCTAssertTrue(list.sessions.isEmpty)
        XCTAssertEqual(RunStatsURLProtocol.count(path), 3)
    }

    @MainActor
    func testNewSessionRejectsPageSampledDuringShareCreation() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (list, session) = try sessionListStore()
        defer {
            list.stop()
            session.invalidateAndCancel()
        }
        let path = "/v1/sessions"
        var draft: SessionStore!
        await waitForRunRequest { draft = list.store(for: "draft") }
        draft.pause()

        var share: Task<String, Error>!
        await waitForRunRequest { share = Task { try await draft.shareLink() } }
        XCTAssertFalse(draft.canReuseAsEmptySession)
        var open: Task<String?, Error>!
        await waitForRunRequest {
            open = Task { try await list.newSession(workspaceId: "w", preferredSessionId: "draft") }
        }
        await waitForRunRequest {
            RunStatsURLProtocol.complete(path, body: #"{"sessions":[{"id":"draft","workspace_id":"w","state":"idle","version":0,"has_share":false}],"next_cursor":"later"}"#)
        }
        RunStatsURLProtocol.complete(path + "/draft/share", body: #"{"token":"test","path":"/share/test"}"#)
        _ = try await share.value
        RunStatsURLProtocol.complete(path, body: #"{"sessions":[{"id":"private","workspace_id":"w","state":"idle","version":0,"has_share":false}]}"#)
        let result = try await open.value
        XCTAssertEqual(result, "private")
        XCTAssertEqual(RunStatsURLProtocol.count(path), 2)
    }

    @MainActor
    func testNewSessionResponseDoesNotOverrideLaterNavigation() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (list, session) = try sessionListStore()
        defer {
            list.stop()
            session.invalidateAndCancel()
        }
        let path = "/v1/sessions"
        var current = true
        var open: Task<String?, Error>!
        await waitForRunRequest {
            open = Task { try await list.newSession(workspaceId: "w", whileCurrent: { current }) }
        }
        await waitForRunRequest { RunStatsURLProtocol.complete(path, body: #"{"sessions":[]}"#) }
        current = false
        RunStatsURLProtocol.complete(path, body: #"{"session_id":"new","workspace_id":"w","state":"idle"}"#, status: 201)
        let result = try await open.value
        XCTAssertNil(result)
        XCTAssertFalse(list.isCreatingSession)
    }

    @MainActor
    func testSessionListToggleRejectsOlderActiveResponse() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try sessionListStore()
        defer { session.invalidateAndCancel() }
        let path = "/v1/sessions"
        var active: Task<Void, Never>!
        await waitForRunRequest { active = Task { await store.loadSessions() } }
        var archived: Task<Void, Never>!
        await waitForRunRequest { archived = Task { await store.toggleArchivedView() } }
        XCTAssertTrue(store.showArchived)
        XCTAssertFalse(store.sessionsAreArchived)
        XCTAssertNil(RunStatsURLProtocol.query(path)["archived"])
        XCTAssertEqual(RunStatsURLProtocol.query(path, occurrence: 1)["archived"], "1")
        RunStatsURLProtocol.complete(path, occurrence: 1,
                                     body: #"{"sessions":[{"id":"archived"}],"next_cursor":null}"#)
        await archived.value
        RunStatsURLProtocol.complete(path,
                                     body: #"{"sessions":[{"id":"active"}],"next_cursor":null}"#)
        await active.value
        XCTAssertTrue(store.showArchived)
        XCTAssertEqual(store.sessions.map(\.id), ["archived"])
        XCTAssertNil(store.loadError)
        XCTAssertFalse(store.isLoading)
    }

    @MainActor
    func testSessionListRefreshDuringPendingLoadRequestsAnotherFetch() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try sessionListStore()
        defer { session.invalidateAndCancel() }
        let path = "/v1/sessions"
        let first = expectation(description: "first refresh request")
        RunStatsURLProtocol.onRequest { first.fulfill() }
        store.scheduleSessionsRefresh()
        await fulfillment(of: [first], timeout: 5)
        RunStatsURLProtocol.onRequest(nil)
        store.scheduleSessionsRefresh()
        let second = expectation(description: "follow-up refresh request")
        RunStatsURLProtocol.onRequest { second.fulfill() }
        RunStatsURLProtocol.complete(path, body: #"{"sessions":[{"id":"old"}],"next_cursor":""}"#)
        await fulfillment(of: [second], timeout: 5)
        RunStatsURLProtocol.onRequest(nil)
        RunStatsURLProtocol.complete(path, body: #"{"sessions":[{"id":"new"}],"next_cursor":""}"#)
        // Wait for the second response to be applied before inspecting the list.
        let applied = expectation(description: "follow-up response applied")
        Task {
            while store.isLoading {
                await Task.yield()
            }
            applied.fulfill()
        }
        await fulfillment(of: [applied], timeout: 5)
        XCTAssertEqual(store.sessions.map(\.id), ["new"])
        XCTAssertEqual(RunStatsURLProtocol.count(path), 2)
        store.stop()
    }

    @MainActor
    func testSessionListStopRejectsPendingResponse() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try sessionListStore()
        defer { session.invalidateAndCancel() }
        let path = "/v1/sessions"
        var load: Task<Void, Never>!
        await waitForRunRequest { load = Task { await store.loadSessions() } }
        store.stop()
        RunStatsURLProtocol.complete(path,
                                     body: #"{"sessions":[{"id":"late"}],"next_cursor":null}"#)
        await load.value
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertNil(store.loadError)
        await store.loadSessions()
        XCTAssertEqual(RunStatsURLProtocol.count(path), 1)
    }

    @MainActor
    private func delayedAPI() throws -> (APIClient, URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RunStatsURLProtocol.self]
        let session = URLSession(configuration: config)
        let api = try APIClient(baseURL: XCTUnwrap(URL(string: "http://localhost")), token: "", session: session)
        return (api, session)
    }

    @MainActor
    private func runStatsStore() throws -> (SessionStore, URLSession) {
        let (api, session) = try delayedAPI()
        return (SessionStore(sessionId: "s", api: api), session)
    }

    @MainActor
    private func waitForRunRequest(_ action: () -> Void) async {
        let arrived = expectation(description: "run stats HTTP request")
        RunStatsURLProtocol.onRequest { arrived.fulfill() }
        action()
        await fulfillment(of: [arrived], timeout: 5)
        RunStatsURLProtocol.onRequest(nil)
    }

    private func jsonBody(_ request: URLRequest) throws -> JSONValue {
        if let data = request.httpBody {
            return try LoomJSON.decoder.decode(JSONValue.self, from: data)
        }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return try LoomJSON.decoder.decode(JSONValue.self, from: data)
    }

    @MainActor
    func testSessionApprovalModeUsesScopedEndpointAndExplicitConfirmation() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (api, session) = try delayedAPI()
        defer { session.invalidateAndCancel() }
        let path = "/v1/sessions/s/approval-mode"

        var read: Task<SessionApprovalModeResponse, Error>!
        await waitForRunRequest { read = Task { try await api.sessionApprovalMode("s") } }
        XCTAssertEqual(RunStatsURLProtocol.request(path)?.httpMethod, "GET")
        RunStatsURLProtocol.complete(path, body: #"{"mode":"request-approval","full_access_allowed":true}"#)
        let initial = try await read.value
        XCTAssertEqual(initial.mode, .requestApproval)
        XCTAssertTrue(initial.fullAccessAllowed)

        for mode in [SessionApprovalMode.autoReview, .fullAccess] {
            var write: Task<SessionApprovalModeResponse, Error>!
            await waitForRunRequest {
                write = Task { try await api.setSessionApprovalMode("s", mode: mode, confirmFullAccess: mode == .fullAccess) }
            }
            let request = try XCTUnwrap(RunStatsURLProtocol.request(path))
            XCTAssertEqual(request.httpMethod, "POST")
            var expected: [String: JSONValue] = ["mode": .string(mode.rawValue)]
            if mode == .fullAccess {
                expected["confirm_full_access"] = .bool(true)
            }
            XCTAssertEqual(try jsonBody(request), .object(expected))
            RunStatsURLProtocol.complete(path, body: #"{"mode":"\#(mode.rawValue)","full_access_allowed":true}"#)
            let result = try await write.value
            XCTAssertEqual(result.mode, mode)
        }
    }

    @MainActor
    func testOneTimeApprovalRequiresResolvedAcknowledgement() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (api, session) = try delayedAPI()
        defer { session.invalidateAndCancel() }
        let path = "/v1/sessions/s/approvals/approval"

        for resolved in [true, false] {
            var write: Task<Void, Error>!
            await waitForRunRequest {
                write = Task {
                    try await api.resolveApproval("s", approvalId: "approval", callId: "call", argsHash: "hash", decision: .deny)
                }
            }
            _ = try XCTUnwrap(RunStatsURLProtocol.request(path))
            RunStatsURLProtocol.complete(path, body: #"{"resolved":\#(resolved)}"#)
            switch await write.result {
            case .success: XCTAssertTrue(resolved)
            case let .failure(error):
                XCTAssertFalse(resolved)
                guard case LoomAPIError.decoding = error else {
                    XCTFail("Expected a decoding error, got \(error)")
                    continue
                }
                XCTAssertTrue(error.localizedDescription.contains(path))
            }
        }
    }

    @MainActor
    func testLateApprovalFailureDoesNotRestoreRequestRemovedBySnapshot() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try runStatsStore()
        defer { session.invalidateAndCancel() }
        let snapshotPath = "/v1/sessions/s/snapshot"
        let approvalPath = "/v1/sessions/s/approvals/original"
        let original = #"{"kind":"approval","id":"original","approval":{"approval_id":"original","call_id":"call","tool_name":"run_cmd","risk":2,"description":"original","args_hash":"hash"}}"#
        let other = #"{"kind":"approval","id":"other","approval":{"approval_id":"other","call_id":"call2","tool_name":"edit_file","risk":1,"description":"other","args_hash":"hash2"}}"#

        var initial: Task<Void, Never>!
        await waitForRunRequest { initial = Task { await store.refresh() } }
        RunStatsURLProtocol.complete(snapshotPath, body: #"{"state":"awaiting_approval","session_id":"s","model_name":"test","turn_count":1,"event_seq":1,"pending_requests":[\#(original)]}"#)
        await initial.value
        let approval = try XCTUnwrap(store.pendingApprovals.first)
        XCTAssertEqual(approval.approvalId, "original")

        var resolving: Task<Void, Never>!
        await waitForRunRequest {
            resolving = Task { await store.resolveApproval(approval, decision: .allow) }
        }
        let request = try XCTUnwrap(RunStatsURLProtocol.request(approvalPath))
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(try jsonBody(request), .object([
            "call_id": .string("call"), "args_hash": .string("hash"),
            "decision": .string("allow"), "client": .string("loom-native"),
        ]))
        XCTAssertEqual(store.pendingApprovals, [approval])
        XCTAssertEqual(store.resolvingApprovalIds, ["original"])
        var concurrent: Task<Void, Never>!
        await waitForRunRequest { concurrent = Task { await store.refresh() } }
        RunStatsURLProtocol.complete(snapshotPath, body: #"{"state":"awaiting_approval","session_id":"s","model_name":"test","turn_count":1,"event_seq":2,"pending_requests":[\#(other)]}"#)
        await concurrent.value
        XCTAssertEqual(store.pendingApprovals.map(\.approvalId), ["other"])
        XCTAssertTrue(store.resolvingApprovalIds.isEmpty)

        // Any extra fetch must complete so a regression fails the assertions rather than hanging.
        RunStatsURLProtocol.onRequest {
            RunStatsURLProtocol.complete(snapshotPath,
                                         body: #"{"error":{"code":"unavailable","message":"offline"}}"#,
                                         status: 503)
        }
        RunStatsURLProtocol.complete(approvalPath,
                                     body: #"{"error":{"code":"binding_mismatch","message":"stale binding"}}"#,
                                     status: 409)
        await resolving.value
        RunStatsURLProtocol.onRequest(nil)
        XCTAssertEqual(store.pendingApprovals.map(\.approvalId), ["other"])
        XCTAssertTrue(store.resolvingApprovalIds.isEmpty)
        XCTAssertNil(store.lastError)
        XCTAssertEqual(RunStatsURLProtocol.count(approvalPath), 1)
        XCTAssertEqual(RunStatsURLProtocol.count(snapshotPath), 2)
    }

    @MainActor
    func testFailedQuestionDoesNotResurrectAQuestionRemovedBySnapshot() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try runStatsStore()
        defer { session.invalidateAndCancel() }
        let snapshotPath = "/v1/sessions/s/snapshot"
        let questionPath = "/v1/sessions/s/questions/original"
        let original = #"{"kind":"question","id":"original","question":{"id":"original","text":"Choose?","options":[]}}"#
        let other = #"{"kind":"question","id":"other","question":{"id":"other","text":"Other?","options":[]}}"#

        var initial: Task<Void, Never>!
        await waitForRunRequest { initial = Task { await store.refresh() } }
        RunStatsURLProtocol.complete(snapshotPath, body: #"{"state":"running","session_id":"s","model_name":"test","turn_count":1,"event_seq":1,"pending_requests":[\#(original)]}"#)
        await initial.value
        let question = try XCTUnwrap(store.pendingQuestions.first)
        XCTAssertEqual(question.id, "original")

        var answering: Task<Void, Never>!
        await waitForRunRequest {
            answering = Task { await store.answerQuestion(question, selected: [], customText: nil, skipped: true) }
        }
        XCTAssertEqual(store.pendingQuestions, [question])
        XCTAssertTrue(store.isAnsweringQuestion(question))
        var concurrent: Task<Void, Never>!
        await waitForRunRequest { concurrent = Task { await store.refresh() } }
        RunStatsURLProtocol.complete(snapshotPath, body: #"{"state":"running","session_id":"s","model_name":"test","turn_count":1,"event_seq":2,"pending_requests":[\#(other)]}"#)
        await concurrent.value
        XCTAssertEqual(store.pendingQuestions.map(\.id), ["other"])

        RunStatsURLProtocol.onRequest {
            RunStatsURLProtocol.complete(snapshotPath,
                                         body: #"{"error":{"code":"unavailable","message":"offline"}}"#,
                                         status: 503)
        }
        RunStatsURLProtocol.complete(questionPath,
                                     body: #"{"error":{"code":"binding_mismatch","message":"stale question"}}"#,
                                     status: 409)
        await answering.value
        RunStatsURLProtocol.onRequest(nil)
        XCTAssertEqual(store.pendingQuestions.map(\.id), ["other"])
        XCTAssertFalse(store.isAnsweringQuestion(question))
        XCTAssertNil(store.questionAnswerErrors[question.id])
        XCTAssertEqual(RunStatsURLProtocol.count(questionPath), 1)
        XCTAssertEqual(RunStatsURLProtocol.count(snapshotPath), 2)
    }

    @MainActor
    func testEmptyAndFailedRunStatsAreCachedUntilForcedRefresh() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try runStatsStore()
        defer { session.invalidateAndCancel() }
        let path = "/runs/empty/changes"
        var first: Task<[RunFileStat]?, Never>!
        await waitForRunRequest { first = Task { await store.runStats(runId: "empty") } }
        RunStatsURLProtocol.complete(path, body: #"{"entries":[]}"#)
        let firstResult = await first.value
        let cachedEmpty = await store.runStats(runId: "empty")
        XCTAssertNil(firstResult)
        XCTAssertNil(cachedEmpty)
        XCTAssertEqual(RunStatsURLProtocol.count(path), 1)

        var forced: Task<[RunFileStat]?, Never>!
        await waitForRunRequest { forced = Task { await store.runStats(runId: "empty", forceRefresh: true) } }
        RunStatsURLProtocol.complete(path, body: #"{"error":{"code":"not_found","message":"missing"}}"#, status: 404)
        let forcedResult = await forced.value
        let cachedFailure = await store.runStats(runId: "empty")
        XCTAssertNil(forcedResult)
        XCTAssertNil(cachedFailure)
        XCTAssertEqual(RunStatsURLProtocol.count(path), 2)
    }

    @MainActor
    func testCancelledRunStatsAreFetchedAgain() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try runStatsStore()
        defer { session.invalidateAndCancel() }
        let path = "/runs/r/changes"
        var loading: Task<[RunFileStat]?, Never>!
        await waitForRunRequest { loading = Task { await store.runStats(runId: "r") } }
        loading.cancel()
        let cancelled = await loading.value
        XCTAssertNil(cancelled)
        XCTAssertEqual(RunStatsURLProtocol.count(path), 1)

        // Drop the cancelled transport's pending response, but keep the same store.
        RunStatsURLProtocol.reset()
        RunStatsURLProtocol.onRequest {
            RunStatsURLProtocol.complete(path, body: #"{"entries":[{"path":"out.txt","before_size":0,"after_size":1,"added":1,"removed":0}]}"#)
        }
        let reopened = await store.runStats(runId: "r")
        XCTAssertEqual(reopened?.map(\.path), ["out.txt"])
        XCTAssertEqual(RunStatsURLProtocol.count(path), 1)
    }

    @MainActor
    func testRevertInvalidatesAllRunStatsAndRejectsOlderResponses() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try runStatsStore()
        defer { session.invalidateAndCancel() }
        let a = "/runs/a/changes"
        let b = "/runs/b/changes"
        let old = #"{"entries":[{"path":"old","before_size":1,"after_size":2,"added":1,"removed":0}]}"#
        let fresh = #"{"entries":[{"path":"fresh","before_size":1,"after_size":1,"added":0,"removed":0}]}"#
        var cached: Task<[RunFileStat]?, Never>!
        await waitForRunRequest { cached = Task { await store.runStats(runId: "b") } }
        RunStatsURLProtocol.complete(b, body: old)
        let cachedResult = await cached.value
        XCTAssertEqual(cachedResult?.first?.path, "old")

        var stale: Task<[RunFileStat]?, Never>!
        await waitForRunRequest { stale = Task { await store.runStats(runId: "a") } }
        var revert: Task<RevertOutcome, Error>!
        await waitForRunRequest { revert = Task { try await store.revertRun(runId: "a") } }
        RunStatsURLProtocol.complete("/runs/a/revert", body: #"{"restored":["old"],"deleted":[]}"#)
        let reverted = try await revert.value
        XCTAssertEqual(reverted.restored, ["old"])
        RunStatsURLProtocol.complete(a, body: old)
        let staleResult = await stale.value
        XCTAssertNil(staleResult)

        var refetched: Task<[RunFileStat]?, Never>!
        await waitForRunRequest { refetched = Task { await store.runStats(runId: "b") } }
        RunStatsURLProtocol.complete(b, body: fresh)
        let refetchedResult = await refetched.value
        XCTAssertEqual(refetchedResult?.first?.path, "fresh")
        var after: Task<[RunFileStat]?, Never>!
        await waitForRunRequest { after = Task { await store.runStats(runId: "a") } }
        RunStatsURLProtocol.complete(a, body: fresh)
        let afterResult = await after.value
        XCTAssertEqual(afterResult?.first?.path, "fresh")
        XCTAssertEqual(RunStatsURLProtocol.count(b), 2)
        XCTAssertEqual(RunStatsURLProtocol.count(a), 2)
    }

    @MainActor
    func testOlderForcedRefreshCannotOverwriteNewerRunStats() async throws {
        RunStatsURLProtocol.reset()
        defer { RunStatsURLProtocol.reset() }
        let (store, session) = try runStatsStore()
        defer { session.invalidateAndCancel() }
        let path = "/runs/a/changes"
        var older: Task<[RunFileStat]?, Never>!
        await waitForRunRequest { older = Task { await store.runStats(runId: "a") } }
        var newer: Task<[RunFileStat]?, Never>!
        await waitForRunRequest { newer = Task { await store.runStats(runId: "a", forceRefresh: true) } }
        RunStatsURLProtocol.complete(path, occurrence: 1, body: #"{"entries":[{"path":"new","before_size":0,"after_size":1,"added":1,"removed":0}]}"#)
        let newerResult = await newer.value
        XCTAssertEqual(newerResult?.first?.path, "new")
        RunStatsURLProtocol.complete(path, body: #"{"entries":[{"path":"old","before_size":0,"after_size":1,"added":1,"removed":0}]}"#)
        let olderResult = await older.value
        let cachedResult = await store.runStats(runId: "a")
        XCTAssertNil(olderResult)
        XCTAssertEqual(cachedResult?.first?.path, "new")
        XCTAssertEqual(RunStatsURLProtocol.count(path), 2)
    }

    func testMazeProjectionDecodesMainDetoursAndNullableToolEnd() throws {
        let maze = try decode(MazeData.self, """
        {
          "tmax": 48.5,
          "lanes": [{
            "key": "main", "session_id": "session-1", "model": "model-a",
            "stats": {"steps": 2, "tools": 2, "rz": 1, "in_tok": 12,
                      "rz_tok": 3, "out_tok": 8, "t": 48.5, "main": 1, "detours": 1},
            "main": [{"step": 1, "turn": 1, "s": 0, "e": 10, "tools": [],
                       "rz": 0, "v": "answer", "live": false}],
            "detours": [{"step": 2, "turn": 1, "s": 11, "e": 48.5,
                         "rz": 1, "rz_txt": "Thinking", "rz_ms": 300,
                         "v": "retry", "why": "Repeated call", "attach": 1,
                         "sub": true, "label": "Delegate", "retries": 2,
                         "tools": [{"name": "delegate_task", "args": "inspect",
                                    "s": 12, "e": null, "dur": 0,
                                    "res": "", "v": "pending", "call_id": "call-1",
                                    "child_id": "child-1"}]}]
          }]
        }
        """)
        let lane = try XCTUnwrap(maze.lanes.first)
        XCTAssertEqual(lane.sessionId, "session-1")
        XCTAssertEqual(lane.stats.inTok, 12)
        XCTAssertEqual(lane.main.first?.v, .answer)
        let branch = try XCTUnwrap(lane.detours.first)
        XCTAssertEqual(branch.attach, 1)
        XCTAssertEqual(branch.rzTxt, "Thinking")
        XCTAssertEqual(branch.v, .retry)
        XCTAssertEqual(branch.tools.first?.v, .pending)
        XCTAssertNil(branch.tools.first?.e)
        XCTAssertEqual(branch.tools.first?.childId, "child-1")
    }

    func testMazeUsesWorkerSpansNotSchedulingIntent() throws {
        func tool(_ phase: String?, end: Double? = nil) throws -> MazeTool {
            let phaseField = phase.map { ",\"phase\":\"\($0)\"" } ?? ""
            let endValue = end.map { String($0) } ?? "null"
            return try decode(MazeTool.self, """
            {"name":"read_file","args":"file.go","s":2,"e":\(endValue),"dur":0,
            "res":"","v":"pending","call_id":"c"\(phaseField)}
            """)
        }

        let queued = try tool("queued")
        XCTAssertEqual(queued.phase, .queued)
        XCTAssertNil(queued.executionSpan(asOf: 10))
        let approval = try tool("awaiting_approval")
        XCTAssertEqual(approval.phase, .awaitingApproval)
        XCTAssertNil(approval.executionSpan(asOf: 10))
        let automatic = try tool("auto_reviewing")
        XCTAssertEqual(automatic.phase, .autoReviewing)
        XCTAssertNil(automatic.executionSpan(asOf: 10))
        let running = try tool("running")
        XCTAssertEqual(running.executionSpan(asOf: 10), 2 ... 10)
        let awaitingResult = try tool("awaiting_result", end: 4)
        XCTAssertEqual(awaitingResult.phase, .awaitingResult)
        XCTAssertEqual(awaitingResult.executionSpan(asOf: 10), 2 ... 4)
        XCTAssertEqual(try tool(nil, end: 5).executionSpan(asOf: 10), 2 ... 5)
        XCTAssertNil(try tool(nil).executionSpan(asOf: 10))
        XCTAssertNil(try tool("unknown").executionSpan(asOf: 10))
    }

    func testRFC3339WithAndWithoutFraction() {
        XCTAssertNotNil(LoomJSON.parseRFC3339("2026-09-19T10:20:30Z"))
        XCTAssertNotNil(LoomJSON.parseRFC3339("2026-09-19T10:20:30.123456789Z"))
        XCTAssertNil(LoomJSON.parseRFC3339("not a date"))
    }

    func testJSONValueRoundTrip() throws {
        let value = try decode(JSONValue.self, """
        {"a": [1, 2.5, true, null, "x"], "b": {"c": -3}}
        """)
        XCTAssertEqual(value["a"]?.intValue, nil)
        guard case let .array(array)? = value["a"] else {
            return XCTFail("expected array")
        }
        XCTAssertEqual(array[0], .int(1))
        XCTAssertEqual(array[1], .double(2.5))
        XCTAssertEqual(array[2], .bool(true))
        XCTAssertEqual(array[3], .null)
        XCTAssertEqual(array[4], .string("x"))
        XCTAssertEqual(value["b"]?["c"], .int(-3))
    }
}

/// Deliberately ignores task cancellation until explicitly resumed. Tests
/// control request ordering without sleeps, HTTP timing, or a running app.
@MainActor
private final class ControlledMazeLoad {
    private(set) var count = 0
    var nextRequest: XCTestExpectation?
    private var pending: [Int: CheckedContinuation<MazeData, Error>] = [:]

    func load() async throws -> MazeData {
        try await withCheckedThrowingContinuation { continuation in
            let index = count
            count += 1
            pending[index] = continuation
            nextRequest?.fulfill()
            nextRequest = nil
        }
    }

    func complete(_ index: Int, _ result: Result<MazeData, Error>) {
        let continuation = pending.removeValue(forKey: index)
        XCTAssertNotNil(continuation, "Request must be started and completed only once")
        continuation?.resume(with: result)
    }

    func cancelAll() {
        let continuations = Array(pending.values)
        pending.removeAll()
        for continuation in continuations {
            continuation.resume(throwing: CancellationError())
        }
    }
}

final class MazeStoreTests: XCTestCase {
    private func projection(_ tmax: Double) -> MazeData {
        MazeData(tmax: tmax, lanes: [])
    }

    @MainActor
    private func start(_ store: MazeStore, _ source: ControlledMazeLoad) async throws -> Task<Void, Never> {
        let expectedCount = source.count + 1
        let started = expectation(description: "controlled maze load \(source.count)")
        source.nextRequest = started
        let worker = try XCTUnwrap(store.requestRefresh())
        await fulfillment(of: [started], timeout: 5)
        source.nextRequest = nil
        // A timeout must throw into deferred cleanup rather than await an
        // unresumed worker forever if a regression prevents the load starting.
        _ = try XCTUnwrap(source.count == expectedCount ? worker : nil)
        return worker
    }

    @MainActor
    func testCancelPreservesLastSuccessErrorAndFetchedAt() async throws {
        let source = ControlledMazeLoad()
        let store = MazeStore { try await source.load() }
        defer { store.cancel(); source.cancelAll() }
        let initial = try await start(store, source)
        source.complete(0, .success(projection(1)))
        await initial.value
        let fetchedAt = try XCTUnwrap(store.fetchedAt)

        let failed = try await start(store, source)
        source.complete(1, .failure(URLError(.notConnectedToInternet)))
        await failed.value
        let error = try XCTUnwrap(store.error)

        let cancelled = try await start(store, source)
        store.cancel()
        XCTAssertNil(store.requestRefresh()) // inactive lifecycle cannot restart
        XCTAssertEqual(store.data?.tmax, 1)
        XCTAssertEqual(store.error, error)
        XCTAssertEqual(store.fetchedAt, fetchedAt)
        // Always resume the source, including cancelled requests.
        source.complete(2, .success(projection(99)))
        await cancelled.value
        XCTAssertEqual(store.data?.tmax, 1)
        XCTAssertEqual(store.error, error)
        XCTAssertEqual(store.fetchedAt, fetchedAt)
        XCTAssertEqual(source.count, 3)
    }

    @MainActor
    func testLateOldSuccessAndFailureCannotOverwriteNewLifecycle() async throws {
        for oldFails in [false, true] {
            let source = ControlledMazeLoad()
            let store = MazeStore { try await source.load() }
            defer { store.cancel(); source.cancelAll() }
            let oldLifecycle = store.activate()
            let older = try await start(store, source)
            store.cancel()
            store.activate()
            let newer = try await start(store, source)
            // A previous view task's delayed defer must not stop the new one.
            store.cancel(lifecycle: oldLifecycle)
            source.complete(1, .success(projection(2)))
            await newer.value
            let fetchedAt = try XCTUnwrap(store.fetchedAt)
            source.complete(0, oldFails
                ? .failure(URLError(.badServerResponse)) : .success(projection(99)))
            await older.value
            XCTAssertEqual(store.data?.tmax, 2)
            XCTAssertNil(store.error)
            XCTAssertEqual(store.fetchedAt, fetchedAt)
            // Old completion must not clear or poison the next worker.
            let retry = try await start(store, source)
            source.complete(2, .success(projection(3)))
            await retry.value
            XCTAssertEqual(store.data?.tmax, 3)
        }
    }

    @MainActor
    func testOldCompletionCannotClearPendingNewWorker() async throws {
        for oldFails in [false, true] {
            let source = ControlledMazeLoad()
            let store = MazeStore { try await source.load() }
            defer { store.cancel(); source.cancelAll() }
            let older = try await start(store, source)
            store.activate()
            let newer = try await start(store, source)
            let generation = store.generation

            source.complete(0, oldFails
                ? .failure(URLError(.badServerResponse)) : .success(projection(99)))
            await older.value
            XCTAssertNil(store.data)
            XCTAssertNil(store.error)
            XCTAssertNil(store.fetchedAt)

            let coalesced = try XCTUnwrap(store.requestRefresh())
            XCTAssertEqual(store.generation, generation + 1)
            XCTAssertEqual(source.count, 2)
            let followUp = expectation(description: "pending new worker keeps refresh intent")
            source.nextRequest = followUp
            source.complete(1, .success(projection(2)))
            await fulfillment(of: [followUp], timeout: 5)
            source.nextRequest = nil
            _ = try XCTUnwrap(source.count == 3 ? newer : nil)
            XCTAssertEqual(store.data?.tmax, 2)
            source.complete(2, .success(projection(3)))
            await newer.value
            await coalesced.value
            XCTAssertEqual(source.count, 3)
            XCTAssertEqual(store.data?.tmax, 3)
            XCTAssertNil(store.error)
        }
    }

    @MainActor
    func testInitialLoadOverlappingFinalActivityCoalescesAndRefreshesWhileIdle() async throws {
        let source = ControlledMazeLoad()
        let store = MazeStore { try await source.load() }
        defer { store.cancel(); source.cancelAll() }
        let initial = try await start(store, source)
        XCTAssertNil(store.data)
        let initialGeneration = store.generation
        // Final activity arrives before the first snapshot, then the run idles.
        // Neither a data != nil nor an isBusy condition may gate this intent.
        for _ in 0 ..< 20 {
            store.requestRefresh()
        }
        XCTAssertEqual(store.generation, initialGeneration + 20)
        XCTAssertEqual(source.count, 1) // no parallel/cancelled network storm
        let followUp = expectation(description: "final activity follow-up")
        source.nextRequest = followUp
        source.complete(0, .success(projection(1)))
        await fulfillment(of: [followUp], timeout: 5)
        source.nextRequest = nil
        _ = try XCTUnwrap(source.count == 2 ? initial : nil)
        XCTAssertEqual(store.data?.tmax, 1) // progress is not starved by activity
        XCTAssertEqual(source.count, 2)
        source.complete(1, .success(projection(2)))
        await initial.value
        XCTAssertEqual(store.data?.tmax, 2)
        XCTAssertNil(store.error)
        XCTAssertNotNil(store.fetchedAt)
        XCTAssertEqual(source.count, 2)
    }

    @MainActor
    func testFailureThenRetryClearsErrorOnlyAfterSuccess() async throws {
        let source = ControlledMazeLoad()
        let store = MazeStore { try await source.load() }
        defer { store.cancel(); source.cancelAll() }
        let failed = try await start(store, source)
        source.complete(0, .failure(URLError(.badServerResponse)))
        await failed.value
        let error = try XCTUnwrap(store.error)
        XCTAssertNil(store.data)
        XCTAssertNil(store.fetchedAt)
        let retry = try await start(store, source)
        XCTAssertEqual(store.error, error)
        source.complete(1, .success(projection(2)))
        await retry.value
        XCTAssertEqual(store.data?.tmax, 2)
        XCTAssertNil(store.error)
        XCTAssertNotNil(store.fetchedAt)
    }

    @MainActor
    func testSourceCancellationPreservesValidSnapshotAndAllowsRetry() async throws {
        let source = ControlledMazeLoad()
        let store = MazeStore { try await source.load() }
        defer { store.cancel(); source.cancelAll() }
        let initial = try await start(store, source)
        source.complete(0, .success(projection(1)))
        await initial.value
        let fetchedAt = store.fetchedAt
        // Establish a visible refresh error before either cancellation form.
        let failed = try await start(store, source)
        source.complete(1, .failure(URLError(.notConnectedToInternet)))
        await failed.value
        let error = try XCTUnwrap(store.error)
        let cancellations: [Error] = [CancellationError(), URLError(.cancelled)]
        for (offset, cancellation) in cancellations.enumerated() {
            let cancelled = try await start(store, source)
            source.complete(offset + 2, .failure(cancellation))
            await cancelled.value
            XCTAssertEqual(store.data?.tmax, 1)
            XCTAssertEqual(store.error, error)
            XCTAssertEqual(store.fetchedAt, fetchedAt)
        }
        let retry = try await start(store, source)
        source.complete(4, .success(projection(2)))
        await retry.value
        XCTAssertEqual(store.data?.tmax, 2)
        XCTAssertNil(store.error)
    }

    @MainActor
    func testActivityDuringFailedLoadStillGetsFollowUp() async throws {
        let source = ControlledMazeLoad()
        let store = MazeStore { try await source.load() }
        defer { store.cancel(); source.cancelAll() }
        let initial = try await start(store, source)
        store.requestRefresh()
        let followUp = expectation(description: "follow-up after failure")
        source.nextRequest = followUp
        source.complete(0, .failure(URLError(.badServerResponse)))
        await fulfillment(of: [followUp], timeout: 5)
        source.nextRequest = nil
        _ = try XCTUnwrap(source.count == 2 ? initial : nil)
        source.complete(1, .success(projection(2)))
        await initial.value
        XCTAssertEqual(store.data?.tmax, 2)
        XCTAssertNil(store.error)
    }
}
