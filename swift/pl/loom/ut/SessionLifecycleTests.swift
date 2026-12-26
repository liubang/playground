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
@testable import Loom
import Observation
import SwiftUI
import XCTest

/// Real REST decoding with controllable snapshot failures and delayed replies.
private final class LifecycleURLProtocol: URLProtocol {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var hits = 0
        var status = 200
        var body = LifecycleURLProtocol.snapshot
        var heldHits: Set<Int> = []
        var pending: [Int: LifecycleURLProtocol] = [:]
        var commands: [String] = []
        var commandReplies: [String: (Int, Data)] = [:]
        var heldCommands: Set<String> = []
        var pendingCommands: [String: LifecycleURLProtocol] = [:]
    }

    private static let state = State()

    static var snapshotHits: Int {
        state.lock.withLock { state.hits }
    }

    static func respond(status: Int = 200, body: Data = snapshot) {
        state.lock.withLock {
            state.status = status
            state.body = body
        }
    }

    static var commands: [String] {
        state.lock.withLock { state.commands }
    }

    static func respond(to path: String, status: Int, json: String = "") {
        respond(to: path, status: status, body: Data(json.utf8))
    }

    static func respond(to path: String, status: Int, body: Data) {
        state.lock.withLock { state.commandReplies[path] = (status, body) }
    }

    static func holdPost(to path: String) {
        holdCommand("POST \(path)")
    }

    static func replyToPost(to path: String, status: Int = 200, json: String) {
        replyToCommand("POST \(path)", status: status, json: json)
    }

    static func holdCommand(_ command: String) {
        state.lock.withLock { _ = state.heldCommands.insert(command) }
    }

    static func replyToCommand(_ command: String, status: Int = 200, json: String) {
        let pending = state.lock.withLock {
            _ = state.heldCommands.remove(command)
            return state.pendingCommands.removeValue(forKey: command)
        }
        pending?.finish(status, Data(json.utf8))
    }

    static func hold(_ hits: Set<Int>) {
        state.lock.withLock { state.heldHits = hits }
    }

    static func release(_ hit: Int, status: Int = 200, body: Data = snapshot) {
        let pending = state.lock.withLock { state.pending.removeValue(forKey: hit) }
        pending?.finish(status, body)
    }

    static let snapshot = Data((
        #"{"state":"idle","session_id":"s","model_name":"test","turn_count":1,"event_seq":1,"# +
            #""messages":[{"id":"a1","role":"assistant","status":"final","parts":[{"kind":"text","text":"done"}]}]}"#
    ).utf8)

    static func reset() {
        state.lock.withLock {
            state.hits = 0
            state.status = 200
            state.body = snapshot
            state.heldHits = []
            state.pending = [:]
            state.commands = []
            state.commandReplies = [:]
            state.heldCommands = []
            state.pendingCommands = [:]
        }
    }

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let path = request.url?.path ?? ""
        if path.hasSuffix("/snapshot") {
            let reply: (Int, Data)? = Self.state.lock.withLock {
                Self.state.hits += 1
                let hit = Self.state.hits
                if Self.state.heldHits.contains(hit) {
                    Self.state.pending[hit] = self
                    return nil
                }
                return (Self.state.status, Self.state.body)
            }
            if let reply {
                finish(reply.0, reply.1)
            }
        } else {
            let command = "\(request.httpMethod ?? "GET") \(path)"
            let missing = (404, Data(#"{"error":{"code":"not_found","message":"n/a"}}"#.utf8))
            let reply: (Int, Data)? = Self.state.lock.withLock {
                Self.state.commands.append(command)
                if Self.state.heldCommands.remove(command) != nil {
                    Self.state.pendingCommands[command] = self
                    return nil
                }
                return Self.state.commandReplies[path] ?? missing
            }
            if let reply {
                finish(reply.0, reply.1)
            }
        }
    }

    private func finish(_ status: Int, _ body: Data) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil,
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Only the transport is simulated; frames run through the production loop.
private final class LifecycleFrames: @unchecked Sendable {
    typealias Stream = AsyncThrowingStream<SSEFrame, Error>
    private let lock = NSLock()
    private var continuations: [Stream.Continuation] = []
    private var cursors: [UInt64] = []
    private var terminationCount = 0

    var attachments: [UInt64] {
        lock.withLock { cursors }
    }

    var terminations: Int {
        lock.withLock { terminationCount }
    }

    func frames(_: String, after: UInt64) -> Stream {
        let (stream, continuation) = Stream.makeStream()
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            lock.withLock { self.terminationCount += 1 }
        }
        lock.withLock {
            cursors.append(after)
            continuations.append(continuation)
        }
        return stream
    }

    @discardableResult
    func yield(_ frame: SSEFrame, on index: Int = 0) -> Stream.Continuation.YieldResult {
        let continuation = lock.withLock { continuations[index] }
        return continuation.yield(frame)
    }
}

final class ReasoningDialStateTests: XCTestCase {
    func testFixedLevelsStaySeparateFromPoliciesAndCanPinTheDefaultTier() {
        let options = MetaModels.ReasoningOptions(levels: ["high", "off", "low"], defaultEffort: "low", disablesThinking: true)
        let modelDefault = ReasoningDialState(options: options, override: nil, effective: "low", fallbackFrom: nil)
        XCTAssertEqual(modelDefault.levels, ["low", "high"])
        XCTAssertEqual(modelDefault.policies, ["default", "auto", "off"])
        XCTAssertEqual(modelDefault.currentChoice, "default")
        XCTAssertEqual(modelDefault.shownLevel, "low")
        XCTAssertEqual(modelDefault.policyLabel(for: "off"), "关闭")

        let pinned = ReasoningDialState(options: options, override: "low", effective: "low", fallbackFrom: nil)
        XCTAssertEqual(pinned.shownLevel, modelDefault.shownLevel)
        XCTAssertEqual(pinned.currentChoice, "low")
        XCTAssertNil(pinned.fallbackNote)
    }

    func testFallbackShowsEffectiveLevelWithoutMarkingDefaultAsAnExplicitChoice() {
        let options = MetaModels.ReasoningOptions(levels: ["off", "medium"], defaultEffort: "medium", disablesThinking: false)
        let dial = ReasoningDialState(options: options, override: nil, effective: "medium", fallbackFrom: "high")
        XCTAssertEqual(dial.levels, ["medium"])
        XCTAssertEqual(dial.policies, ["default", "off"])
        XCTAssertNil(dial.currentChoice)
        XCTAssertEqual(dial.shownLevel, "medium")
        XCTAssertEqual(dial.policyLabel(for: "off"), "不指定")
        XCTAssertEqual(dial.fallbackNote, "当前模型不支持「高」，暂用模型默认。切回兼容模型后会恢复。")
    }
}

@MainActor
final class SessionLifecycleTests: XCTestCase {
    private func makeAPI() throws -> (APIClient, URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LifecycleURLProtocol.self]
        let session = URLSession(configuration: config)
        let api = try APIClient(
            baseURL: XCTUnwrap(URL(string: "http://127.0.0.1:9")), token: "", session: session,
        )
        return (api, session)
    }

    private func waitFor(
        _ timeout: TimeInterval = 5,
        file: StaticString = #filePath, line: UInt = #line,
        _ condition: @MainActor () -> Bool,
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("condition not met within \(timeout)s", file: file, line: line)
        throw NSError(domain: "SessionLifecycleTests.timeout", code: 1)
    }

    override func setUp() {
        LifecycleURLProtocol.reset()
    }

    private func makeStore(
        _ api: APIClient, frames: LifecycleFrames,
        watchdogTimeout: Duration = .seconds(45), watchdogPollInterval: Duration = .seconds(5),
    ) -> SessionStore {
        SessionStore(
            sessionId: "s", api: api,
            eventFrames: { id, after in frames.frames(id, after: after) },
            watchdogTimeout: watchdogTimeout, watchdogPollInterval: watchdogPollInterval,
        )
    }

    private func event(
        _ sequence: UInt64, _ kind: String, _ payload: String = "{}", runId: String? = nil, turn: Int? = nil,
    ) -> SSEFrame {
        let run = runId.map { ",\"run_id\":\"\($0)\"" } ?? ""
        let turnField = turn.map { ",\"turn\":\($0)" } ?? ""
        return SSEFrame(content: .event(
            id: sequence, event: kind,
            data: """
            {"version":1,"sequence":\(sequence),"session_id":"s","kind":"\(kind)","durable":true,"payload":\(payload)\(run)\(turnField)}
            """,
        ))
    }

    private let connected = SSEFrame(content: .comment("connected, instance=one"))
    private let snapshotFailure = Data(#"{"error":{"code":"unavailable","message":"snapshot unavailable"}}"#.utf8)

    private func snapshot(sequence: UInt64, state: String = "idle", nextPrompt: Bool = false) -> Data {
        let user = nextPrompt
            ? #",{"id":"u2","role":"user","status":"final","parts":[{"kind":"text","text":"next"}]}"#
            : ""
        return Data("""
        {"state":"\(state)","session_id":"s","model_name":"test","turn_count":2,"event_seq":\(sequence),
        "messages":[{"id":"a1","role":"assistant","status":"final","parts":[{"kind":"text","text":"canonical"}]}\(user)]}
        """.utf8)
    }

    private func processSnapshot(state: String, sequence: Int, closure: Bool, runId: String? = nil) -> Data {
        let run = runId.map { ",\"run_id\":\"\($0)\"" } ?? ""
        return Data("""
        {"state":"\(state)","session_id":"s","model_name":"test","turn_count":1,"event_seq":\(sequence)\(run),
        "messages":[
        {"id":"work","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"working"}]},
        {"id":"final","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"answer"}]}]
        \(closure ? ",\"turn_closures\":[{\"run_id\":\"r\",\"outcome\":\"succeeded\",\"final_answer_message_ids\":[\"final\"]}]" : "")}
        """.utf8)
    }

    private func receiptSnapshot(sequence: Int, closures: String) -> Data {
        Data("""
        {"state":"idle","session_id":"s","model_name":"test","turn_count":2,"event_seq":\(sequence),
        "messages":[
        {"id":"work","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"working"}]},
        {"id":"final","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"answer"}]},
        {"id":"work2","role":"assistant","status":"final","metadata":{"run_id":"r2"},"parts":[{"kind":"text","text":"working again"}]},
        {"id":"final2","role":"assistant","status":"final","metadata":{"run_id":"r2"},"parts":[{"kind":"text","text":"another answer"}]}],
        "turn_closures":[\(closures)]}
        """.utf8)
    }

    func testApprovalReceiptsStayOnToolThroughLiveReplayAndSnapshot() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        func snapshot(state: String, sequence: Int, projection: String) -> Data {
            Data("""
            {"state":"\(state)","session_id":"s","model_name":"test","turn_count":1,"event_seq":\(sequence),
            "messages":[
            {"id":"tools","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[
            {"kind":"tool_call","tool_call":{"id":"c","name":"run_cmd"}},
            {"kind":"tool_result","tool_result":{"call_id":"c","status":"error"}}]},
            {"id":"final","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"answer"}]}]
            \(projection)}
            """.utf8)
        }
        func receipts(in rows: [TranscriptModel.Row]) -> [ApprovalResolvedPayload] {
            for case let .message(row) in rows where row.message.id == "tools" {
                for case let .tool(tool) in row.items where tool.callId == "c" {
                    return tool.approvals.results
                }
            }
            return []
        }
        let verdict = #"{"approval_id":"review","call_id":"c","run_id":"r","decision":"deny","reviewer":"human","actor":"reviewer","reason":"Outside scope."}"#
        let finishedProjection = """
        , "approval_results":[\(verdict)],
        "turn_closures":[{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["final"]}]
        """
        LifecycleURLProtocol.respond(body: snapshot(state: "running", sequence: 1, projection: #", "run_id":"r""#))
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        store.setTranscriptFollowingBottom(true)
        frames.yield(event(2, "approval.resolved", verdict, runId: "r"))
        frames.yield(event(3, "question.answered", #"{"question_id":"answered","skipped":false}"#, runId: "r"))
        // A divergent echo must not replace the original verdict or steal its ownership.
        frames.yield(event(4, "approval.resolved", #"{"approval_id":"review","call_id":"c","decision":"allow"}"#, runId: "r2"))
        frames.yield(event(5, "runtime.warning", #"{"message":"keep this warning"}"#, runId: "r"))
        try await waitFor { store.notices.count == 1 }
        let expected = try [LoomJSON.decoder.decode(ApprovalResolvedPayload.self, from: Data(verdict.utf8))]
        XCTAssertTrue(store.isBusy)
        XCTAssertTrue(store.transcript.processes.isEmpty)
        XCTAssertEqual(receipts(in: store.transcript.rows), expected)
        let questions = store.questionReceipts
        XCTAssertEqual(questions.map(\.id), ["answered"])
        XCTAssertEqual(store.visibleQuestionReceipts, questions)

        LifecycleURLProtocol.respond(body: snapshot(state: "idle", sequence: 6, projection: finishedProjection))
        frames.yield(event(6, "turn.finished", runId: "r"))
        try await waitFor { store.transcript.processes["r"] != nil }
        XCTAssertFalse(store.processState.expandedRuns.contains("r"))
        XCTAssertTrue(receipts(in: store.projectedRows).isEmpty)
        XCTAssertTrue(store.visibleQuestionReceipts.isEmpty)
        XCTAssertEqual(store.notices, ["keep this warning"])

        store.setProcessExpanded(runId: "r", expanded: true)
        await store.refresh()
        XCTAssertEqual(receipts(in: store.projectedRows), expected)
        XCTAssertEqual(store.visibleQuestionReceipts, questions)
        store.setProcessExpanded(runId: "r", expanded: false)
        XCTAssertTrue(receipts(in: store.projectedRows).isEmpty)
        XCTAssertEqual(receipts(in: store.transcript.rows), expected)
        XCTAssertEqual(store.questionReceipts, questions)
    }

    func testSkippedUnownedAndOtherRunQuestionReceiptsStayConservative() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: processSnapshot(state: "running", sequence: 1, closure: false))
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        store.setTranscriptFollowingBottom(true)
        frames.yield(event(2, "question.answered", #"{"question_id":"skipped","skipped":true}"#, runId: "r"))
        frames.yield(event(3, "question.answered", #"{"question_id":"unowned-answer","skipped":false}"#))
        frames.yield(event(4, "question.answered", #"{"question_id":"other-run","skipped":false}"#, runId: "r2"))
        frames.yield(event(5, "question.answered", #"{"question_id":"this-run","skipped":false}"#, runId: "r"))
        try await waitFor { store.questionReceipts.count == 4 }
        let originals = store.questionReceipts
        XCTAssertNil(originals[1].runId)
        XCTAssertEqual(store.visibleQuestionReceipts, originals)

        let firstClosure = #"{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["final"]}"#
        LifecycleURLProtocol.respond(body: receiptSnapshot(sequence: 6, closures: firstClosure))
        frames.yield(event(6, "turn.finished", runId: "r"))
        try await waitFor { store.transcript.processes["r"] != nil }
        XCTAssertNil(store.transcript.processes["r2"])
        XCTAssertEqual(store.visibleQuestionReceipts, Array(originals.prefix(3)))
        store.setProcessExpanded(runId: "r", expanded: true)
        XCTAssertEqual(store.visibleQuestionReceipts, originals)
        store.setProcessExpanded(runId: "r", expanded: false)

        let secondClosure = #"{"run_id":"r2","outcome":"succeeded","final_answer_message_ids":["final2"]}"#
        LifecycleURLProtocol.respond(body: receiptSnapshot(sequence: 6, closures: firstClosure + "," + secondClosure))
        await store.refresh()
        XCTAssertNotNil(store.transcript.processes["r2"])
        XCTAssertEqual(store.visibleQuestionReceipts, Array(originals.prefix(2)))
        store.setProcessExpanded(runId: "r2", expanded: true)
        XCTAssertEqual(store.visibleQuestionReceipts, Array(originals.prefix(3)))
        XCTAssertFalse(store.processState.expandedRuns.contains("r"))
        store.setProcessExpanded(runId: "r", expanded: true)
        XCTAssertEqual(store.visibleQuestionReceipts, originals)
        XCTAssertEqual(store.questionReceipts, originals)
    }

    func testInvalidOrFailedClosureCannotHideLocalQuestionReceiptsOnSnapshotRefresh() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(event(2, "question.answered", #"{"question_id":"answered","skipped":false}"#, runId: "r"))
        try await waitFor { store.questionReceipts.count == 1 }
        let originals = store.questionReceipts
        let valid = #"{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["final"]}"#
        LifecycleURLProtocol.respond(body: receiptSnapshot(sequence: 2, closures: valid))
        await store.refresh()
        XCTAssertNotNil(store.transcript.processes["r"])
        XCTAssertTrue(store.visibleQuestionReceipts.isEmpty)

        let invalidClosures = [
            "",
            #"{"run_id":"r","outcome":"failed","final_answer_message_ids":["final"]}"#,
            #"{"run_id":"r","outcome":"cancelled","final_answer_message_ids":["final"]}"#,
            #"{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["missing"]}"#,
            #"{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["final2"]}"#,
            #"{"run_id":"r","outcome":"succeeded","final_answer_message_ids":[]}"#,
            valid + "," + valid,
        ]
        for closures in invalidClosures {
            LifecycleURLProtocol.respond(body: receiptSnapshot(sequence: 2, closures: closures))
            await store.refresh()
            XCTAssertNil(store.transcript.processes["r"], closures)
            XCTAssertEqual(store.visibleQuestionReceipts, originals, closures)
            XCTAssertEqual(store.questionReceipts, originals, closures)
        }
    }

    func testStoreClosureTransitionRepeatedRevealAndSessionIsolation() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let store = SessionStore(sessionId: "s", api: api)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: processSnapshot(state: "running", sequence: 1, closure: false))
        await store.refresh()
        store.setTranscriptFollowingBottom(true)
        LifecycleURLProtocol.respond(body: processSnapshot(state: "idle", sequence: 2, closure: true))
        await store.refresh()
        XCTAssertEqual(store.turnClosures.count, 1)
        XCTAssertEqual(store.projectedRows.map(\.id), ["process-r", "final"])
        store.setProcessExpanded(runId: "r", expanded: true)
        store.pause()
        await store.refresh()
        XCTAssertEqual(store.projectedRows.map(\.id), ["process-r", "work", "final"])
        let other = SessionStore(sessionId: "other", api: api)
        other.setProcessExpanded(runId: "r", expanded: false)
        XCTAssertTrue(store.processState.expandedRuns.contains("r"))
        XCTAssertFalse(other.processState.expandedRuns.contains("r"))
        other.stop()
    }

    func testImageOnlyTurnShowsAnArtifactBeforeTheAnswerStreams() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(event(2, "turn.started", #"{"turn_index":1,"turn_id":"t","images":[{"id":"photo","size":42,"media_type":"image/png"}]}"#))
        try await waitFor { store.messages.last?.id == "local-2" }
        let image = ContentPart.Artifact(id: "photo", size: 42, mediaType: "image/png")
        XCTAssertEqual(store.messages.last?.parts, [.artifact(image)])
        XCTAssertEqual(store.transcript.turnIndex.last?.prompt, "图片消息")
    }

    func testAnswerImageMovesFromLiveToolToTerminalSnapshotWithoutProcessDuplicate() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }

        let marker = "![趋势 **图**](loom-image:chosen)"
        let answer = "前文\n\n\(marker)\n\n后文"
        func snapshot(state: String, sequence: Int, terminal: Bool) -> Data {
            let boundary = terminal
                ? #", "turn_closures":[{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["final"]}]"#
                : #", "run_id":"r""#
            return Data(#"""
            {"state":"\#(state)","session_id":"s","model_name":"test","turn_count":1,"event_seq":\#(sequence),"messages":[
              {"id":"tools","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[
                {"kind":"tool_call","tool_call":{"id":"c1","name":"present_image"}},
                {"kind":"tool_result","tool_result":{"call_id":"c1","status":"success","metadata":{"image_reference":"chosen"},"content":[
                  {"kind":"artifact_ref","present_only":true,"artifact":{"id":"chosen","media_type":"image/png"}}]}},
                {"kind":"tool_call","tool_call":{"id":"c2","name":"present_image"}},
                {"kind":"tool_result","tool_result":{"call_id":"c2","status":"success","metadata":{"image_reference":"unused"},"content":[
                  {"kind":"artifact_ref","present_only":true,"artifact":{"id":"unused","media_type":"image/png"}}]}}
              ]},
              {"id":"final","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[
                {"kind":"text","text":"前文\n\n\#(marker)\n\n后文"}]}
            ]\#(boundary)}
            """#.utf8)
        }
        func items(in rowId: String) throws -> [TranscriptModel.Item] {
            let row = try XCTUnwrap(store.projectedRows.first { $0.id == rowId })
            guard case let .message(message) = row else {
                XCTFail("expected message row \(rowId)")
                return []
            }
            return message.items
        }
        func toolImageIDs() throws -> [String] {
            try items(in: "tools").flatMap { item -> [String] in
                switch item {
                case let .tool(tool), let .toolDelivery(tool): tool.artifacts.map(\.id)
                default: []
                }
            }
        }

        LifecycleURLProtocol.respond(body: snapshot(state: "running", sequence: 1, terminal: false))
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        XCTAssertEqual(try items(in: "final"), [.markdown(answer)])
        XCTAssertEqual(try toolImageIDs(), ["chosen", "unused"])

        LifecycleURLProtocol.respond(body: snapshot(state: "idle", sequence: 2, terminal: true))
        frames.yield(event(2, "turn.finished", runId: "r"))
        try await waitFor { !store.isBusy && store.transcript.processes["r"] != nil }
        store.setProcessExpanded(runId: "r", expanded: false)
        let folded = store.projectedRows
        XCTAssertEqual(folded.map(\.id), ["process-r", "final"])
        let selected = ContentPart.Artifact(id: "chosen", size: nil, mediaType: "image/png", presentOnly: true)
        let expected: [TranscriptModel.Item] = [.answerMarkdown([
            .prose("前文"), .answerImage(artifact: selected, caption: "趋势 图"), .prose("后文"),
        ])]
        let finalItems = try items(in: "final")
        XCTAssertEqual(finalItems, expected)
        guard case let .answerMarkdown(blocks) = finalItems.first,
              case let .answerImage(projected, _) = blocks.dropFirst().first
        else { return XCTFail("expected an inline answer figure") }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0,
        ))
        bitmap.setColor(.black, atX: 0, y: 0)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        LifecycleURLProtocol.respond(to: "/v1/artifacts/chosen", status: 200, body: png)
        let entry = await store.artifactData(projected)
        XCTAssertEqual(entry?.data, png)
        XCTAssertNotNil(entry.flatMap { NSImage(data: $0.data) })
        XCTAssertEqual(LifecycleURLProtocol.commands.filter { $0.hasPrefix("GET /v1/artifacts/") }, ["GET /v1/artifacts/chosen"])

        store.setProcessExpanded(runId: "r", expanded: true)
        XCTAssertEqual(store.projectedRows.map(\.id), ["process-r", "tools", "final"])
        XCTAssertEqual(try toolImageIDs(), ["unused"])
        XCTAssertEqual(try items(in: "final"), expected)
        store.setProcessExpanded(runId: "r", expanded: false)
        XCTAssertEqual(store.projectedRows, folded)
    }

    func testPreviousRunStartEnvelopeBindsOnlyRealProgressDuringSelection() async throws {
        for (startRun, firstProgress) in [("r", "model.request_started"), ("r", "tool.progress"),
                                          ("", "model.request_started")]
        {
            LifecycleURLProtocol.reset()
            let (api, session) = try makeAPI()
            defer { session.invalidateAndCancel() }
            let frames = LifecycleFrames()
            let store = makeStore(api, frames: frames)
            defer { store.stop() }
            LifecycleURLProtocol.respond(body: processSnapshot(state: "idle", sequence: 1, closure: true))
            store.start()
            try await waitFor { frames.attachments.count == 1 }
            store.setTranscriptFollowingBottom(true)
            frames.yield(event(2, "turn.started", #"{"prompt":"next","turn_index":2}"#, runId: startRun))
            try await waitFor { store.draft?.turnIndex == 2 }
            XCTAssertNil(store.activeRunId)
            XCTAssertFalse(store.processState.observedRuns.contains("r"))
            store.setTranscriptSelectingText(true)
            XCTAssertTrue(store.processState.selectingText)
            // A high-sequence historical delta must neither bind nor mutate the draft.
            frames.yield(event(3, "model.text_delta", #"{"request_id":"old","delta":"stale"}"#, runId: "r"))
            frames.yield(event(4, firstProgress, #"{"request_id":"new"}"#, runId: "r2"))
            try await waitFor { store.activeRunId == "r2" }
            XCTAssertTrue(store.draft?.isEmpty == true)
            XCTAssertTrue(store.processState.observedRuns.contains("r2"))
            XCTAssertFalse(store.processState.observedRuns.contains("r"))
            XCTAssertTrue(store.processState.selectingText)
            let closures = #"{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["final"]},{"run_id":"r2","outcome":"succeeded","final_answer_message_ids":["final2"]}"#
            LifecycleURLProtocol.respond(body: receiptSnapshot(sequence: 5, closures: closures))
            frames.yield(event(5, "turn.finished", runId: "r2"))
            try await waitFor { store.draft == nil && store.transcript.processes["r2"] != nil }
            XCTAssertNil(store.activeRunId)
            XCTAssertFalse(store.isBusy)
            XCTAssertTrue(store.processState.expandedRuns.contains("r2"))
            XCTAssertFalse(store.processState.expandedRuns.contains("r"))
        }
    }

    func testLiveActivityDistinguishesScheduledWorkersAndRejectsOldTurns() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(connected)
        frames.yield(event(2, "turn.started", #"{"turn_index":2,"turn_id":"current"}"#, runId: "old"))
        try await waitFor { store.liveActivity == .preparing }
        let first = #"{"call_id":"a","tool_name":"run_cmd","target":"bazel test //swift/..."}"#
        let second = #"{"call_id":"b","tool_name":"read_file"}"#
        frames.yield(event(3, "tool.activity", #"{"call_id":"stale","tool_name":"run_cmd","running":true}"#, runId: "old"))
        frames.yield(event(4, "tool.activity", #"{"call_id":"stale","tool_name":"run_cmd","running":true}"#, runId: "past", turn: 1))
        frames.yield(event(5, "run.phase_changed", #"{"phase":"executing_tools"}"#, runId: "r"))
        frames.yield(event(6, "tool.prepared", first, runId: "r"))
        frames.yield(event(7, "tool.started", first, runId: "r"))
        frames.yield(event(8, "tool.started", second, runId: "r"))
        try await waitFor { store.draft?.tool(callId: "b")?.status == .scheduled }
        XCTAssertEqual(store.activeRunId, "r")
        XCTAssertEqual(store.liveActivity, .coordinatingTools)
        XCTAssertNil(store.draft?.tool(callId: "stale"))
        frames.yield(event(9, "tool.activity", #"{"call_id":"a","tool_name":"run_cmd","running":true}"#, runId: "r", turn: 2))
        frames.yield(event(10, "tool.activity", #"{"call_id":"b","tool_name":"read_file","running":true}"#, runId: "r", turn: 2))
        try await waitFor { store.draft?.tool(callId: "b")?.status == .running }
        guard case let .executing(execution, additional) = store.liveActivity else {
            return XCTFail("expected actual worker activity")
        }
        XCTAssertEqual(execution.target, "bazel test //swift/...")
        XCTAssertEqual(additional, 1)
        frames.yield(event(11, "tool.activity", #"{"call_id":"a","tool_name":"run_cmd","running":false}"#, runId: "r"))
        try await waitFor { store.draft?.tool(callId: "a")?.status == .awaitingResult }
        guard case let .executing(remaining, additional) = store.liveActivity else {
            return XCTFail("expected second worker to remain active")
        }
        XCTAssertEqual(remaining.callId, "b")
        XCTAssertEqual(additional, 0)
        // Durable completion is also sufficient if the transient end was lost.
        frames.yield(event(12, "tool.completed", #"{"call_id":"b","tool_name":"read_file","status":"success"}"#, runId: "r"))
        try await waitFor { store.liveActivity == .coordinatingTools }
        frames.yield(event(13, "tool.activity", #"{"call_id":"b","tool_name":"read_file","running":true}"#, runId: "r"))
        frames.yield(event(14, "runtime.warning", #"{"message":"late tool activity"}"#))
        try await waitFor { store.notices.contains("late tool activity") }
        XCTAssertEqual(store.draft?.tool(callId: "b")?.status, .success)
        XCTAssertEqual(store.liveActivity, .coordinatingTools)
    }

    func testLiveActivityUsesRetryAndWaitsForFreshEvidenceAfterResync() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: processSnapshot(state: "running", sequence: 1, closure: false, runId: "r"))
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(connected)
        try await waitFor { store.connection == .live }
        XCTAssertEqual(store.liveActivity, .synchronizing)
        frames.yield(event(2, "model.request_retrying", #"{"code":"rate_limited","wait_ms":30000}"#, runId: "r"))
        try await waitFor {
            if case .retrying = store.liveActivity {
                return true
            }
            return false
        }
        guard case let .retrying(rateLimited, retryAt) = store.liveActivity else {
            return XCTFail("expected provider backoff")
        }
        XCTAssertTrue(rateLimited)
        XCTAssertGreaterThan(try XCTUnwrap(retryAt).timeIntervalSinceNow, 25)
        frames.yield(event(3, "model.text_delta", #"{"request_id":"same","delta":"visible response"}"#, runId: "r"))
        try await waitFor { store.liveActivity == .callingModel }
        frames.yield(event(4, "question.asked", #"{"question_id":"q","text":"Which one?","options":[]}"#, runId: "r"))
        try await waitFor { store.liveActivity == .awaitingAnswer(questionId: "q", text: "Which one?") }
        frames.yield(event(5, "run.cancel_requested", runId: "r"))
        try await waitFor { store.liveActivity == .stopping }
        LifecycleURLProtocol.respond(body: processSnapshot(state: "running", sequence: 5, closure: false, runId: "next"))
        frames.yield(SSEFrame(content: .event(id: nil, event: "server.resync", data: "{}")))
        try await waitFor { frames.attachments.count == 2 }
        frames.yield(connected, on: 1)
        try await waitFor { store.connection == .live }
        XCTAssertEqual(store.liveActivity, .synchronizing)
        XCTAssertEqual(store.activeRunId, "next")
        XCTAssertTrue(store.pendingQuestions.isEmpty)
    }

    func testInlineProcessKeepsIdentityAndManualChoiceThroughTerminalHandoff() async throws {
        for expanded in [true, false] {
            LifecycleURLProtocol.reset()
            let (api, session) = try makeAPI()
            defer { session.invalidateAndCancel() }
            let frames = LifecycleFrames()
            let store = makeStore(api, frames: frames)
            defer { store.stop() }
            store.start()
            try await waitFor { frames.attachments == [1] }
            frames.yield(connected)
            frames.yield(event(2, "turn.started", #"{"turn_id":"current","prompt":"Work please","turn_index":1}"#, runId: "old"))
            try await waitFor { store.liveActivity == .preparing }
            let id = try XCTUnwrap(store.currentProcessID)
            XCTAssertEqual(store.projectedRows.suffix(2).map(\.id), ["local-2", id])
            XCTAssertNil(store.activeRunId)
            store.setCurrentProcessExpanded(true)
            if !expanded {
                store.setCurrentProcessExpanded(false)
            }

            frames.yield(event(3, "model.text_delta", #"{"request_id":"req","delta":"answer"}"#, runId: "r"))
            try await waitFor { store.streamRevision == 1 }
            frames.yield(event(4, "steer.injected", #"{"message_id":"steer","text":"Also check this"}"#))
            try await waitFor { store.projectedRows.last?.id == "steer" }
            XCTAssertEqual(store.currentProcessID, id)
            let liveRow = TranscriptModel.Row.process(.init(id: id, runId: "r", expanded: expanded, isLive: true))
            XCTAssertEqual(store.projectedRows.suffix(3).first?.id, "local-2")
            XCTAssertEqual(store.projectedRows.suffix(2).first, liveRow)
            store.setTranscriptFollowingBottom(false)

            LifecycleURLProtocol.hold([2])
            let closure = #"{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["final"],"duration_ms":12400}"#
            frames.yield(event(5, "turn.finished", #"{"closure":\#(closure),"turn_id":"current"}"#, runId: "r"))
            try await waitFor { LifecycleURLProtocol.snapshotHits == 2 }
            XCTAssertNil(store.liveActivity)
            XCTAssertEqual(store.closingProcessDurationMs, 12400)
            XCTAssertEqual(store.projectedRows.suffix(2).first, liveRow)

            LifecycleURLProtocol.release(2, body: Data(#"""
            {"state":"idle","session_id":"s","model_name":"test","run_id":"r","turn_id":"current","turn_count":1,"event_seq":5,
             "messages":[{"id":"prompt","role":"user","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"Work please"}]},
             {"id":"work","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"work"}]},
             {"id":"final","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"answer"}]}],
             "turn_closures":[\#(closure)]}
            """#.utf8))
            try await waitFor { store.draft == nil && store.transcript.processes["r"] != nil }
            XCTAssertNil(store.currentProcessID)
            XCTAssertEqual(store.projectedRows.map(\.id), expanded ? ["prompt", id, "work", "final"] : ["prompt", id, "final"])
            XCTAssertEqual(store.projectedRows[1], .process(.init(id: id, runId: "r", expanded: expanded)))
            XCTAssertFalse(store.processState.followingBottom)
            store.setTranscriptFollowingBottom(true)
            XCTAssertEqual(store.processState.expandedRuns.contains("r"), expanded)
        }
    }

    func testInlineProcessSurvivesSameTurnResyncBeforeRunIsKnown() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        store.start()
        try await waitFor { frames.attachments == [1] }
        frames.yield(event(2, "turn.started", #"{"turn_id":"current","prompt":"Work please","turn_index":2}"#))
        try await waitFor { store.isBusy && store.currentProcessID != nil }
        let id = try XCTUnwrap(store.currentProcessID)
        store.setCurrentProcessExpanded(true)

        LifecycleURLProtocol.respond(body: Data(#"""
        {"state":"running","session_id":"s","model_name":"test","turn_id":"current","turn_count":2,"event_seq":3,
         "messages":[{"id":"prompt","role":"user","parts":[{"kind":"text","text":"Work please"}]}]}
        """#.utf8))
        frames.yield(SSEFrame(content: .event(id: nil, event: "server.resync", data: "{}")))
        try await waitFor { frames.attachments == [1, 3] }
        XCTAssertNil(store.activeRunId)
        XCTAssertEqual(store.currentProcessID, id)
        XCTAssertTrue(store.showsLiveProcess)

        store.pause()
        LifecycleURLProtocol.respond(body: Data(#"""
        {"state":"idle","session_id":"s","model_name":"test","turn_id":"current","turn_count":2,"event_seq":4,
         "messages":[{"id":"prompt","role":"user","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"Work please"}]},
         {"id":"work","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"work"}]},
         {"id":"final","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"answer"}]}],
         "turn_closures":[{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["final"]}]}
        """#.utf8))
        await store.refresh()
        XCTAssertEqual(store.projectedRows.map(\.id), ["prompt", id, "work", "final"])
        XCTAssertEqual(store.projectedRows[1], .process(.init(id: id, runId: "r", expanded: true)))
    }

    func testClosingReviewStaysAfterDraftUntilCanonicalSnapshot() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(connected)
        frames.yield(event(2, "turn.started", #"{"turn_id":"current","prompt":"edit","turn_index":2}"#))
        frames.yield(event(3, "model.response_completed", #"{"request_id":"req_edit","has_tool_calls":false,"text":"partial work"}"#, runId: "r", turn: 2))
        try await waitFor { store.draft?.isEmpty == false }
        XCTAssertFalse(store.showsLiveProcess)
        store.setCurrentProcessExpanded(true)

        LifecycleURLProtocol.hold([2])
        frames.yield(event(4, "turn.finished", #"{"turn_id":"older","changes":[{"path":"old.txt","edits":1}]}"#, runId: "old", turn: 1))
        frames.yield(event(5, "turn.finished", #"{"turn_id":"current","cancelled":true,"changes":[{"path":"out.txt","edits":1}]}"#, runId: "r", turn: 2))
        try await waitFor { LifecycleURLProtocol.snapshotHits == 2 }
        XCTAssertFalse(store.isBusy)
        XCTAssertEqual(store.turnFeedback, .cancelled)
        XCTAssertEqual(store.closingReview?.changes?.map(\.path), ["out.txt"])
        XCTAssertEqual(store.closingReview?.cancelled, true)
        XCTAssertEqual(store.draft?.visibleSegments(showingProcess: false).count, 1)
        XCTAssertFalse(store.projectedRows.contains { $0.id == "tsm-r" })

        let canonical = Data(#"""
        {"state":"idle","session_id":"s","model_name":"test","turn_count":2,"event_seq":5,"turn_id":"current",
        "messages":[{"id":"answer","role":"assistant","status":"final","metadata":{"run_id":"r"},
        "parts":[{"kind":"text","text":"partial work"}]}],
        "turn_summaries":[{"run_id":"r","turn":2,"cancelled":true,"changes":[{"path":"out.txt","edits":1}]}]}
        """#.utf8)
        LifecycleURLProtocol.release(2, body: canonical)
        try await waitFor { store.projectedRows.map(\.id) == ["answer", "tsm-r"] }
        XCTAssertNil(store.closingReview)
        XCTAssertNil(store.draft)
        XCTAssertFalse(store.showsLiveProcess)
    }

    func testClosedCurrentRunningSnapshotAcceptsProgressAndNormalFinish() async throws {
        for previouslyFinished in [false, true] {
            for outcome in ["succeeded", "failed"] {
                LifecycleURLProtocol.reset()
                let (api, session) = try makeAPI()
                defer { session.invalidateAndCancel() }
                let frames = LifecycleFrames()
                let store = makeStore(api, frames: frames)
                defer { store.stop() }
                LifecycleURLProtocol.respond(body: processSnapshot(
                    state: "running", sequence: 1, closure: true, runId: "r",
                ))
                store.start()
                try await waitFor { frames.attachments.count == 1 }
                let original = #"{"closure":{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["final"]}}"#
                if previouslyFinished {
                    // Populate finishedRuns through an actual live finish, then
                    // reconcile a busy projection of the same authoritative run.
                    LifecycleURLProtocol.respond(body: processSnapshot(state: "idle", sequence: 2, closure: true))
                    frames.yield(event(2, "turn.finished", original, runId: "r"))
                    try await waitFor { !store.isBusy && LifecycleURLProtocol.snapshotHits == 2 && store.draft == nil }
                    LifecycleURLProtocol.respond(body: processSnapshot(
                        state: "running", sequence: 3, closure: true, runId: "r",
                    ))
                    await store.refresh()
                }
                XCTAssertTrue(store.isBusy)
                XCTAssertEqual(store.activeRunId, "r")
                XCTAssertEqual(store.turnClosures.count, 1)
                store.setTranscriptFollowingBottom(true)
                store.setTranscriptSelectingText(true)
                let generation = store.activityGeneration
                frames.yield(event(4, "model.request_started", #"{"request_id":"current"}"#, runId: "r"))
                frames.yield(event(5, "model.text_delta", #"{"request_id":"current","delta":"tail"}"#, runId: "r"))
                frames.yield(event(6, "tool.progress", #"{"call_id":"current-tool"}"#, runId: "r"))
                frames.yield(event(7, "runtime.warning", #"{"message":"progress barrier"}"#))
                try await waitFor { store.notices.contains("progress barrier") }
                XCTAssertEqual(store.activityGeneration, generation + 1)
                XCTAssertTrue(store.processState.selectingText)
                XCTAssertTrue(store.processState.observedRuns.contains("r"))
                XCTAssertEqual(store.activeRunId, "r")
                guard case let .text(text) = store.draft?.segments.first else {
                    return XCTFail("current closed run's progress must remain live")
                }
                XCTAssertTrue(text.live)
                XCTAssertEqual(text.text, "tail")

                // Hold reconciliation to observe the finish itself, not an idle
                // snapshot masking a rejected event or an unsealed draft.
                let finishHit = LifecycleURLProtocol.snapshotHits + 1
                LifecycleURLProtocol.hold([finishHit])
                let finish = """
                {"closure":{"run_id":"r","outcome":"\(outcome)","final_answer_message_ids":["final"]}}
                """
                frames.yield(event(8, "turn.finished", finish, runId: "r"))
                try await waitFor { LifecycleURLProtocol.snapshotHits == finishHit }
                XCTAssertFalse(store.isBusy)
                XCTAssertNil(store.activeRunId)
                XCTAssertEqual(store.activityGeneration, generation + 2)
                guard case let .text(sealed) = store.draft?.segments.first else {
                    return XCTFail("finish must seal the draft before reconciliation")
                }
                XCTAssertFalse(sealed.live)
                XCTAssertEqual(sealed.text, "tail")
                LifecycleURLProtocol.release(finishHit, body: processSnapshot(state: "idle", sequence: 8, closure: true))
                try await waitFor { store.draft == nil }
                XCTAssertEqual(store.turnClosures.count, outcome == "failed" ? 2 : 1)
                XCTAssertEqual(store.transcript.processes["r"] == nil, outcome == "failed")

                // Duplicate finish must not reconcile again; conflicting evidence
                // from either finish path must survive a canonical snapshot.
                let conflict = #"{"closure":{"run_id":"r","outcome":"failed","final_answer_message_ids":["final"]}}"#
                let finishedGeneration = store.activityGeneration
                frames.yield(event(9, "turn.finished", finish, runId: "r"))
                frames.yield(event(10, "turn.finished", conflict, runId: "r"))
                frames.yield(event(11, "runtime.warning", #"{"message":"finish barrier"}"#))
                try await waitFor { store.notices.contains("finish barrier") }
                XCTAssertFalse(store.isBusy)
                XCTAssertNil(store.activeRunId)
                XCTAssertNil(store.draft)
                XCTAssertEqual(store.activityGeneration, finishedGeneration)
                XCTAssertEqual(LifecycleURLProtocol.snapshotHits, finishHit)
                XCTAssertEqual(store.turnClosures.count, 2)
                XCTAssertNil(store.transcript.processes["r"])
                LifecycleURLProtocol.respond(body: processSnapshot(state: "idle", sequence: 11, closure: true))
                await store.refresh()
                XCTAssertEqual(store.turnClosures.count, 2)
                XCTAssertNil(store.transcript.processes["r"])
            }
        }
    }

    func testOldSnapshotClosureFinishReplayPreservesKnownAndUnknownActivity() async throws {
        for identity in ["unknown", "progress", "snapshot"] {
            let knownRun = identity != "unknown"
            LifecycleURLProtocol.reset()
            let (api, session) = try makeAPI()
            defer { session.invalidateAndCancel() }
            let frames = LifecycleFrames()
            let store = makeStore(api, frames: frames)
            defer { store.stop() }
            if identity == "snapshot" {
                LifecycleURLProtocol.respond(body: Data("""
                {"state":"running","session_id":"s","run_id":"r2","event_seq":1,"model_name":"fake","turn_count":2,
                "messages":[
                {"id":"work","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"old"}]},
                {"id":"final","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"answer"}]}],
                "turn_closures":[{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["final"]}]}
                """.utf8))
            } else {
                LifecycleURLProtocol.respond(body: processSnapshot(state: "idle", sequence: 1, closure: true))
            }
            store.start()
            try await waitFor { frames.attachments.count == 1 }
            if identity != "snapshot" {
                frames.yield(event(2, "turn.started", #"{"prompt":"next"}"#, runId: "r"))
            }
            frames.yield(event(3, "model.text_delta", #"{"request_id":"new","delta":"fresh"}"#, runId: knownRun ? "r2" : nil))
            try await waitFor { store.streamRevision == 1 }
            store.setTranscriptSelectingText(true)
            let reading = store.processState
            let generation = store.activityGeneration
            let original = #"{"closure":{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["final"]}}"#
            frames.yield(event(4, "turn.finished", original, runId: "r"))
            frames.yield(event(5, "turn.finished", original, runId: "r"))
            frames.yield(event(6, "runtime.warning", #"{"message":"barrier"}"#))
            try await waitFor { store.notices.contains("barrier") }
            XCTAssertTrue(store.isBusy)
            XCTAssertEqual(store.activeRunId, knownRun ? "r2" : nil)
            XCTAssertEqual(store.processState, reading)
            XCTAssertEqual(store.activityGeneration, generation)
            XCTAssertEqual(store.turnClosures.count, 1)
            XCTAssertEqual(LifecycleURLProtocol.snapshotHits, 1)
            XCTAssertEqual(store.draft?.segments.count, 1)
            guard case let .text(text) = store.draft?.segments.first else {
                return XCTFail("expected live new draft")
            }
            XCTAssertTrue(text.live)
            XCTAssertEqual(text.text, "fresh")
        }
    }

    func testPreviousUnclosedEnvelopeAndMismatchedFinishCannotCloseNextTurn() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: processSnapshot(state: "idle", sequence: 1, closure: false))
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(event(2, "turn.started", #"{"prompt":"next"}"#, runId: "r"))
        frames.yield(event(3, "turn.finished", runId: "r"))
        frames.yield(event(4, "model.request_started", #"{"request_id":"new"}"#, runId: "r2"))
        frames.yield(event(5, "model.text_delta", #"{"request_id":"new","delta":"fresh"}"#, runId: "r2"))
        // This terminal arrives while the new text is still buffered.
        frames.yield(event(6, "turn.finished", runId: "unrelated"))
        frames.yield(event(7, "runtime.warning", #"{"message":"barrier"}"#))
        try await waitFor { store.notices.contains("barrier") }
        XCTAssertTrue(store.isBusy)
        XCTAssertEqual(store.activeRunId, "r2")
        XCTAssertEqual(LifecycleURLProtocol.snapshotHits, 1)
        guard case let .text(text) = store.draft?.segments.first else {
            return XCTFail("expected live draft")
        }
        XCTAssertTrue(text.live)
        XCTAssertEqual(text.text, "fresh")
    }

    func testConflictingOldFinishKeepsEvidenceVisibleWithoutClosingNewDraft() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        let oldClosure = #"{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["final"]}"#
        LifecycleURLProtocol.respond(body: receiptSnapshot(sequence: 1, closures: oldClosure))
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(event(2, "question.answered", #"{"question_id":"old","skipped":false}"#, runId: "r"))
        try await waitFor { store.questionReceipts.count == 1 }
        XCTAssertTrue(store.visibleQuestionReceipts.isEmpty)
        frames.yield(event(3, "turn.started", #"{"prompt":"new"}"#, runId: "r"))
        frames.yield(event(4, "model.text_delta", #"{"request_id":"new","delta":"live"}"#, runId: "r2"))
        try await waitFor { store.streamRevision == 1 }
        let reading = store.processState
        let conflict = #"{"closure":{"run_id":"r","outcome":"failed","final_answer_message_ids":["final"]}}"#
        frames.yield(event(5, "turn.finished", conflict, runId: "r"))
        frames.yield(event(6, "turn.finished", conflict, runId: "r"))
        frames.yield(event(7, "runtime.warning", #"{"message":"barrier"}"#))
        try await waitFor { store.notices.contains("barrier") }
        XCTAssertNil(store.transcript.processes["r"])
        XCTAssertEqual(store.turnClosures.count, 2)
        XCTAssertTrue(store.projectedRows.contains { $0.id == "work" })
        XCTAssertEqual(store.processState, reading)
        XCTAssertEqual(store.activeRunId, "r2")
        XCTAssertTrue(store.isBusy)
        XCTAssertEqual(LifecycleURLProtocol.snapshotHits, 1)
        guard case let .text(text) = store.draft?.segments.first else {
            return XCTFail("expected unsealed new draft")
        }
        XCTAssertTrue(text.live)
        // An ordinary later snapshot must not discard the conflict and hide history.
        LifecycleURLProtocol.respond(body: receiptSnapshot(sequence: 7, closures: oldClosure))
        await store.refresh()
        XCTAssertNil(store.transcript.processes["r"])
        XCTAssertEqual(store.turnClosures.count, 2)
    }

    func testMissedTurnStartedSnapshotOwnsRunBeforeAssistantAndProtectsReading() async throws {
        for protection in ["away", "input", "none"] {
            let (api, session) = try makeAPI()
            defer { session.invalidateAndCancel() }
            let store = SessionStore(sessionId: "s", api: api)
            defer { store.stop() }
            LifecycleURLProtocol.respond(body: processSnapshot(state: "running", sequence: 1, closure: false))
            await store.refresh()
            XCTAssertEqual(store.activeRunId, "r")
            store.setTranscriptFollowingBottom(true)
            LifecycleURLProtocol.respond(body: processSnapshot(state: "idle", sequence: 2, closure: true))
            await store.refresh()
            XCTAssertNil(store.activeRunId)
            XCTAssertFalse(store.processState.expandedRuns.contains("r"))

            // No turn.started and no assistant from r2: only completed r history.
            LifecycleURLProtocol.respond(body: Data("""
            {"state":"running","session_id":"s","run_id":"r2","model_name":"test","turn_count":2,"event_seq":3,
            "messages":[
            {"id":"work","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"working"}]},
            {"id":"final","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"answer"}]}],
            "turn_closures":[{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["final"]}]}
            """.utf8))
            await store.refresh()
            XCTAssertEqual(store.activeRunId, "r2")
            XCTAssertTrue(store.processState.observedRuns.contains("r2"))
            XCTAssertFalse(store.messages.contains { $0.metadata?["run_id"] == "r2" })
            if protection == "input" {
                store.setTranscriptSelectingText(true)
            } else if protection == "away" {
                store.setTranscriptFollowingBottom(false)
            }

            LifecycleURLProtocol.respond(body: receiptSnapshot(sequence: 4, closures:
                #"{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["final"]},{"run_id":"r2","outcome":"succeeded","final_answer_message_ids":["final2"]}"#))
            await store.refresh()
            XCTAssertNil(store.activeRunId)
            XCTAssertEqual(store.processState.expandedRuns.contains("r2"), protection != "none")
            XCTAssertFalse(store.processState.expandedRuns.contains("r"))
            XCTAssertEqual(store.projectedRows.contains { $0.id == "work2" }, protection != "none")
            store.setTranscriptFollowingBottom(true)
            await store.refresh()
            XCTAssertEqual(store.processState.expandedRuns.contains("r2"), protection == "input")
            store.setTranscriptSelectingText(false)
            XCTAssertFalse(store.processState.expandedRuns.contains("r2"))
            XCTAssertFalse(store.projectedRows.contains { $0.id == "work2" })
        }
    }

    func testLegacySnapshotDoesNotObserveClosedHistoryAndClearsTerminalIdentity() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let store = SessionStore(sessionId: "s", api: api)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: processSnapshot(state: "running", sequence: 1, closure: false))
        await store.refresh()
        XCTAssertEqual(store.activeRunId, "r")
        // A legacy busy snapshot now closes r but has no identity for the next run.
        LifecycleURLProtocol.respond(body: processSnapshot(state: "running", sequence: 2, closure: true))
        await store.refresh()
        XCTAssertNil(store.activeRunId)
        XCTAssertEqual(store.projectedRows.dropLast().map(\.id), ["process-r", "final"])
        XCTAssertEqual(store.projectedRows.last?.id, store.currentProcessID)
        XCTAssertEqual(Set(store.projectedRows.map(\.id)).count, store.projectedRows.count)
        let cold = SessionStore(sessionId: "cold", api: api)
        defer { cold.stop() }
        await cold.refresh()
        XCTAssertNil(cold.activeRunId)
        XCTAssertFalse(cold.processState.observedRuns.contains("r"))
        XCTAssertEqual(cold.projectedRows.dropLast().map(\.id), ["process-r", "final"])
        XCTAssertEqual(cold.projectedRows.last?.id, cold.currentProcessID)

        // Missing run_id can still recover an unclosed assistant run.
        LifecycleURLProtocol.respond(body: processSnapshot(state: "running", sequence: 3, closure: false))
        await store.refresh()
        XCTAssertEqual(store.activeRunId, "r")
        for state in ["idle", "closed", "fatal"] {
            LifecycleURLProtocol.respond(body: Data("""
            {"state":"\(state)","session_id":"s","run_id":"r","model_name":"test","turn_count":1,"event_seq":4}
            """.utf8))
            await store.refresh()
            XCTAssertNil(store.activeRunId, state)
        }
    }

    func testConfirmedHistoryColdLoadCollapsesButManualExpansionSurvivesRefresh() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let store = SessionStore(sessionId: "s", api: api)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: processSnapshot(state: "idle", sequence: 1, closure: true))
        await store.refresh()
        XCTAssertEqual(store.projectedRows.map(\.id), ["process-r", "final"])
        store.setProcessExpanded(runId: "r", expanded: true)
        store.pause()
        await store.refresh()
        XCTAssertEqual(store.projectedRows.map(\.id), ["process-r", "work", "final"])
        let reopened = SessionStore(sessionId: "s", api: api)
        defer { reopened.stop() }
        await reopened.refresh()
        XCTAssertEqual(reopened.projectedRows.map(\.id), ["process-r", "final"])
    }

    func testStartingNextTurnKeepsPreviousProcessCollapsedBeforeRunIsKnown() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: processSnapshot(state: "idle", sequence: 1, closure: true))
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        XCTAssertEqual(store.projectedRows.map(\.id), ["process-r", "final"])

        // turn.started names the previous run; the new run is not known yet.
        frames.yield(event(2, "turn.started", #"{"prompt":"next","turn_index":2}"#, runId: "r"))
        try await waitFor { store.isBusy }
        XCTAssertNil(store.activeRunId)
        let inlineID = try XCTUnwrap(store.currentProcessID)
        let expected = ["process-r", "final", "local-2", inlineID]
        XCTAssertEqual(store.projectedRows.map(\.id), expected)

        frames.yield(event(3, "model.request_started", #"{"request_id":"new"}"#, runId: "r2"))
        try await waitFor { store.activeRunId == "r2" }
        XCTAssertEqual(store.projectedRows.map(\.id), expected)
    }

    func testSwitchWhileBusyDoesNotPinCompletedProcessOpen() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let store = SessionStore(sessionId: "s", api: api)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: processSnapshot(state: "running", sequence: 1, closure: false))
        await store.refresh()
        store.setTranscriptFollowingBottom(true)
        store.pause()
        LifecycleURLProtocol.respond(body: processSnapshot(state: "idle", sequence: 2, closure: true))
        await store.refresh()
        store.setTranscriptFollowingBottom(true)
        await store.refresh()
        XCTAssertFalse(store.processState.expandedRuns.contains("r"))
        XCTAssertEqual(store.projectedRows.map(\.id), ["process-r", "final"])
    }

    func testStoreDefersFoldUntilTextSelectionEnds() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let store = SessionStore(sessionId: "s", api: api)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: processSnapshot(state: "running", sequence: 1, closure: false))
        await store.refresh()
        store.setTranscriptFollowingBottom(true)
        store.setTranscriptSelectingText(true)
        LifecycleURLProtocol.respond(body: processSnapshot(state: "idle", sequence: 2, closure: true))
        await store.refresh()
        XCTAssertTrue(store.processState.expandedRuns.contains("r"))
        XCTAssertEqual(store.projectedRows.map(\.id), ["process-r", "work", "final"])
        // Layout/following updates and duplicate snapshots must not undo the
        // input-start hold while the selection is still in progress.
        store.setTranscriptFollowingBottom(true)
        await store.refresh()
        XCTAssertEqual(store.projectedRows.map(\.id), ["process-r", "work", "final"])
        store.setTranscriptSelectingText(false)
        XCTAssertEqual(store.projectedRows.map(\.id), ["process-r", "final"])
    }

    func testRepeatedFailureRevealForcesProcessOpenAfterManualCollapse() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let store = SessionStore(sessionId: "s", api: api)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: Data(#"""
        {"state":"idle","session_id":"s","model_name":"m","turn_count":1,"event_seq":1,
         "turn_closures":[{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["final"]}],
         "messages":[{"id":"tools","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[
           {"kind":"tool_call","tool_call":{"id":"c","name":"run_cmd"}},
           {"kind":"tool_result","tool_result":{"call_id":"c","status":"error",
            "error":{"code":"prepare_failed","message":"unknown field workdir"}}}]},
          {"id":"final","role":"assistant","status":"final","metadata":{"run_id":"r"},
           "parts":[{"kind":"text","text":"done"}]}]}
        """#.utf8))
        await store.refresh()
        XCTAssertEqual(store.projectedRows.map(\.id), ["process-r", "final"])
        let callId = try XCTUnwrap(store.transcript.processSummaries["r"]?.firstIssue?.id)
        for _ in 0 ..< 2 {
            store.setProcessExpanded(runId: "r", expanded: false)
            XCTAssertFalse(store.projectedRows.contains { $0.id == "tools" })
            let location = store.revealTool(callId: callId, runId: "r")
            XCTAssertTrue(store.projectedRows.contains { $0.id == "tools" })
            XCTAssertEqual(location?.scrollId, ToolRevealRequest.scrollId(callId: "c", rowId: "tools"))
        }
    }

    func testInitialSnapshotFailuresNeverAttachWithoutBaseline() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(status: 503, body: snapshotFailure)
        store.start()
        try await waitFor { LifecycleURLProtocol.snapshotHits >= 2 }
        XCTAssertFalse(store.hasLoaded)
        XCTAssertTrue(frames.attachments.isEmpty)
        XCTAssertNotEqual(store.connection, .live)
        LifecycleURLProtocol.respond()
        try await waitFor(8) { frames.attachments.count == 1 }
        XCTAssertTrue(store.hasLoaded)
        XCTAssertEqual(frames.attachments, [1])
        frames.yield(connected)
        try await waitFor { store.connection == .live }
    }

    func testTurnEndFailureBlocksNextTurnUntilCanonicalSnapshot() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(connected)
        frames.yield(event(2, "turn.started", #"{"prompt":"first","turn_index":1}"#))
        frames.yield(event(3, "model.text_delta", #"{"request_id":"r","delta":"lossy"}"#))
        try await waitFor { store.streamRevision == 1 }
        LifecycleURLProtocol.respond(status: 503, body: snapshotFailure)
        frames.yield(event(4, "turn.finished"))
        frames.yield(event(5, "turn.started", #"{"prompt":"next","turn_index":2}"#))
        frames.yield(event(6, "model.text_delta", #"{"request_id":"r2","delta":"fresh"}"#))
        try await waitFor { frames.terminations == 1 }
        XCTAssertEqual(frames.attachments, [1])
        try await waitFor { LifecycleURLProtocol.snapshotHits >= 3 }
        XCTAssertEqual(frames.attachments, [1])
        XCTAssertEqual(store.state, .idle)
        XCTAssertFalse(store.messages.contains { $0.copyText == "next" })
        XCTAssertNotEqual(store.connection, .live)
        XCTAssertEqual(store.streamRevision, 1)
        LifecycleURLProtocol.respond(body: snapshot(sequence: 5, state: "running", nextPrompt: true))
        try await waitFor(8) { frames.attachments.count == 2 }
        XCTAssertEqual(frames.attachments, [1, 5])
        XCTAssertNotEqual(store.connection, .live)
        // The broker resumes from the canonical watermark, not the old queue.
        frames.yield(connected, on: 1)
        frames.yield(event(6, "model.text_delta", #"{"request_id":"r2","delta":"fresh"}"#), on: 1)
        try await waitFor { store.streamRevision == 2 }
        XCTAssertEqual(store.messages.filter { $0.copyText == "next" }.count, 1)
        XCTAssertEqual(store.messages.first?.copyText, "canonical")
        XCTAssertTrue(store.isBusy)
        let text = try XCTUnwrap(store.draft?.segments.last)
        guard case let .text(segment) = text else { return XCTFail("expected text") }
        XCTAssertEqual(segment.text, "fresh")
        XCTAssertTrue(segment.live)
        XCTAssertEqual(frames.attachments, [1, 5])
        XCTAssertEqual(frames.terminations, 1)
        XCTAssertEqual(store.connection, .live)
    }

    func testSlowTurnEndReconcilePausesWatchdogThenSilenceStillDisconnects() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(
            api, frames: frames, watchdogTimeout: .milliseconds(300),
            watchdogPollInterval: .milliseconds(20),
        )
        defer { store.stop() }
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(connected)
        frames.yield(event(2, "turn.started"))
        try await waitFor { store.isBusy && store.connection == .live }
        LifecycleURLProtocol.hold([2])
        frames.yield(event(3, "turn.finished"))
        try await waitFor { LifecycleURLProtocol.snapshotHits == 2 }
        // No frame is consumed during the held snapshot. Waiting through
        // several watchdog periods must not cancel this healthy transport.
        try await Task.sleep(for: .milliseconds(1000))
        XCTAssertEqual(frames.attachments.count, 1)
        XCTAssertEqual(store.connection, .live)
        XCTAssertEqual(LifecycleURLProtocol.snapshotHits, 2)
        XCTAssertEqual(frames.terminations, 0)
        XCTAssertNotNil(store.draft)
        LifecycleURLProtocol.release(2, body: snapshot(sequence: 3))
        try await waitFor { store.draft == nil && store.connection == .live }
        XCTAssertEqual(store.connection, .live)
        // The expired pre-pause timestamp must not immediately kill the stream.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.connection, .live)
        XCTAssertEqual(frames.attachments.count, 1)
        // No heartbeats after recovery: normal silence detection is enabled again.
        try await waitFor { store.connection != .live }
        try await waitFor { frames.attachments.count == 2 }
        XCTAssertGreaterThanOrEqual(frames.terminations, 1)
        XCTAssertEqual(frames.attachments, [1, 3])
        XCTAssertEqual(LifecycleURLProtocol.snapshotHits, 2)
    }

    func testTurnEndFailureClosesStreamBeforeOfflineRetryAndNewStreamDetectsSilence() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(
            api, frames: frames, watchdogTimeout: .milliseconds(300),
            watchdogPollInterval: .milliseconds(20),
        )
        defer { store.stop() }
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(connected)
        frames.yield(event(2, "turn.started"))
        try await waitFor { store.isBusy && store.connection == .live }
        LifecycleURLProtocol.respond(status: 503, body: snapshotFailure)
        LifecycleURLProtocol.hold([3])
        frames.yield(event(3, "turn.finished"))
        try await waitFor { frames.terminations == 1 }
        XCTAssertNotNil(store.lastError)
        XCTAssertNotEqual(store.connection, .live)
        try await waitFor { LifecycleURLProtocol.snapshotHits == 3 }
        // The retry request is held beyond the watchdog timeout, but no
        // transport remains open to accumulate frames or be watchdog-cancelled.
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(frames.terminations, 1)
        XCTAssertEqual(frames.attachments, [1])
        XCTAssertNotNil(store.draft)
        LifecycleURLProtocol.release(3, body: snapshot(sequence: 3))
        try await waitFor { frames.attachments.count == 2 }
        XCTAssertNil(store.draft)
        XCTAssertEqual(frames.attachments, [1, 3])
        XCTAssertNotEqual(store.connection, .live)
        frames.yield(connected, on: 1)
        try await waitFor { store.connection == .live }
        // The new stream still has a normal watchdog: true silence cancels it.
        try await waitFor { frames.terminations == 2 }
        XCTAssertNotEqual(store.connection, .live)
    }

    func testRepeatedTurnEnd503sRetryOfflineWithoutAttachingOrProjectingOldQueue() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(connected)
        frames.yield(event(2, "turn.started"))
        try await waitFor { store.isBusy }
        LifecycleURLProtocol.respond(status: 503, body: snapshotFailure)
        frames.yield(event(3, "turn.finished"))
        frames.yield(event(4, "turn.started", #"{"prompt":"queued old turn"}"#))
        try await waitFor { frames.terminations == 1 }
        guard case .terminated = frames.yield(event(5, "turn.started")) else {
            return XCTFail("cancelled transport must reject further buffering")
        }
        // Even repeated failures keep only canonical REST retries alive.
        try await waitFor(8) { LifecycleURLProtocol.snapshotHits >= 5 }
        XCTAssertEqual(frames.attachments, [1])
        XCTAssertEqual(frames.terminations, 1)
        XCTAssertEqual(store.state, .idle)
        XCTAssertFalse(store.messages.contains { $0.copyText == "queued old turn" })
        XCTAssertNotEqual(store.connection, .live)
        LifecycleURLProtocol.respond(body: snapshot(sequence: 4, state: "running", nextPrompt: true))
        try await waitFor(15) { frames.attachments.count == 2 }
        XCTAssertEqual(frames.attachments, [1, 4])
        frames.yield(connected, on: 1)
        frames.yield(event(5, "model.text_delta", #"{"request_id":"r","delta":"replayed"}"#), on: 1)
        try await waitFor { store.streamRevision == 1 && store.connection == .live }
        guard case let .text(text) = store.draft?.segments.last else {
            return XCTFail("expected replayed text")
        }
        XCTAssertEqual(text.text, "replayed")
        XCTAssertEqual(frames.terminations, 1)
    }

    func testTurnEndSupersededByManualSnapshotKeepsOriginalStream() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(connected)
        frames.yield(event(2, "turn.started"))
        try await waitFor { store.isBusy }
        LifecycleURLProtocol.hold([2])
        frames.yield(event(3, "turn.finished"))
        try await waitFor { LifecycleURLProtocol.snapshotHits == 2 }
        LifecycleURLProtocol.respond(body: snapshot(sequence: 3))
        let fresh = await store.refresh()
        XCTAssertEqual(fresh, .committed)
        LifecycleURLProtocol.release(2, status: 503, body: snapshotFailure)
        frames.yield(event(4, "turn.started", #"{"prompt":"same stream"}"#))
        try await waitFor { store.messages.last?.copyText == "same stream" }
        XCTAssertEqual(frames.attachments, [1])
        XCTAssertEqual(frames.terminations, 0)
        XCTAssertEqual(store.connection, .live)
        XCTAssertNil(store.lastError)
        XCTAssertEqual(LifecycleURLProtocol.snapshotHits, 3)
    }

    func testResyncFailureRetriesSnapshotAndResetsRejectedCursor() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(connected)
        frames.yield(event(20, "turn.started"))
        try await waitFor { store.isBusy }
        LifecycleURLProtocol.respond(status: 503, body: snapshotFailure)
        frames.yield(SSEFrame(content: .event(id: nil, event: "server.resync", data: "{}")))
        try await waitFor { LifecycleURLProtocol.snapshotHits >= 3 }
        XCTAssertEqual(frames.attachments.count, 1)
        XCTAssertNotEqual(store.connection, .live)
        LifecycleURLProtocol.respond(body: snapshot(sequence: 2))
        try await waitFor(8) { frames.attachments.count == 2 }
        XCTAssertEqual(frames.attachments, [1, 2])
        XCTAssertFalse(store.isBusy)
    }

    func testPauseDuringFailedReconcileRestartsWithFreshHandshake() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(status: 503, body: snapshotFailure)
        store.start()
        try await waitFor { store.lastError != nil }
        store.pause()
        let hits = LifecycleURLProtocol.snapshotHits
        try await Task.sleep(for: .milliseconds(1400))
        XCTAssertEqual(LifecycleURLProtocol.snapshotHits, hits)
        XCTAssertTrue(frames.attachments.isEmpty)
        LifecycleURLProtocol.respond()
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        XCTAssertTrue(store.hasLoaded)
        XCTAssertEqual(LifecycleURLProtocol.snapshotHits, hits + 1)
    }

    func testQueuedOldFramesCannotWriteOrDrainRestartedLoop() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        // Queue while the MainActor cannot yet handle them, then invalidate the epoch.
        frames.yield(event(100, "turn.started", #"{"prompt":"stale"}"#))
        frames.yield(SSEFrame(content: .event(id: nil, event: "server.draining", data: "{}")))
        frames.yield(SSEFrame(content: .event(id: nil, event: "server.resync", data: "{}")))
        store.pause()
        store.start()
        try await waitFor { frames.attachments.count == 2 }
        frames.yield(connected, on: 1)
        frames.yield(event(2, "turn.started", #"{"prompt":"current"}"#), on: 1)
        try await waitFor { store.isBusy }
        XCTAssertEqual(store.messages.last?.copyText, "current")
        XCTAssertFalse(store.messages.contains { $0.copyText == "stale" })
        XCTAssertEqual(store.connection, .live)
        XCTAssertEqual(frames.attachments, [1, 1])
        XCTAssertEqual(LifecycleURLProtocol.snapshotHits, 2)
    }

    func testNewManualSnapshotSatisfiesSupersededLoopRefresh() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.hold([1])
        store.start()
        try await waitFor { LifecycleURLProtocol.snapshotHits == 1 }
        let result = await store.refresh()
        XCTAssertEqual(result, .committed)
        LifecycleURLProtocol.release(1, status: 503, body: snapshotFailure)
        try await waitFor { frames.attachments.count == 1 }
        XCTAssertNil(store.lastError)
        XCTAssertTrue(store.hasLoaded)
        XCTAssertEqual(LifecycleURLProtocol.snapshotHits, 2)
    }

    func testRefreshResultsDistinguishFailureSupersessionAndStop() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let store = SessionStore(sessionId: "s", api: api)
        defer { store.stop() }
        LifecycleURLProtocol.respond(status: 503, body: snapshotFailure)
        let failed = await store.refresh()
        XCTAssertEqual(failed, .failed)
        XCTAssertFalse(store.hasLoaded)
        store.dismissError()
        LifecycleURLProtocol.respond()
        LifecycleURLProtocol.hold([2])
        let old = Task { await store.refresh() }
        try await waitFor { LifecycleURLProtocol.snapshotHits == 2 }
        let fresh = await store.refresh()
        XCTAssertEqual(fresh, .committed)
        LifecycleURLProtocol.release(2, status: 503, body: snapshotFailure)
        let superseded = await old.value
        XCTAssertEqual(superseded, .superseded)
        XCTAssertNil(store.lastError)
        store.stop()
        let stopped = await store.refresh()
        XCTAssertEqual(stopped, .stopped)
    }

    func testProjectionDuringManualRefreshSupersedesOldSnapshot() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        LifecycleURLProtocol.hold([2])
        let old = Task { await store.refresh() }
        try await waitFor { LifecycleURLProtocol.snapshotHits == 2 }
        frames.yield(event(2, "turn.started", #"{"prompt":"new projection"}"#))
        try await waitFor { store.isBusy }
        LifecycleURLProtocol.release(2)
        let result = await old.value
        XCTAssertEqual(result, .superseded)
        XCTAssertTrue(store.isBusy)
        XCTAssertEqual(store.messages.last?.copyText, "new projection")
    }

    func testBusyPhasesDoNotNotifyHistoryTranscript() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: snapshot(sequence: 1, state: "running"))
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        let unchanged = expectation(description: "busy phases leave history projection untouched")
        unchanged.isInverted = true
        withObservationTracking {
            _ = store.transcript
        } onChange: {
            unchanged.fulfill()
        }
        frames.yield(event(2, "run.phase_changed", #"{"phase":"awaiting_approval"}"#))
        frames.yield(event(3, "run.phase_changed", #"{"phase":"executing_tools"}"#))
        frames.yield(event(4, "run.cancel_requested"))
        try await waitFor { store.state == .cancelling }
        await fulfillment(of: [unchanged], timeout: 0.15)
        guard case let .message(tail) = store.transcript.rows.last else {
            return XCTFail("expected history row")
        }
        XCTAssertFalse(tail.showActions)
        store.pause()
    }

    func testUserTurnStartPublishesOnlyFullyUpdatedRenderInputs() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        let updated = expectation(description: "turn start publishes after prompt and draft")
        withObservationTracking {
            _ = store.transcript
        } onChange: {
            MainActor.assumeIsolated {
                XCTAssertTrue(store.isBusy)
                XCTAssertEqual(store.messages.last?.copyText, "user turn")
                XCTAssertEqual(store.draft?.turnIndex, 2)
            }
            updated.fulfill()
        }
        frames.yield(event(2, "turn.started", #"{"prompt":"user turn","turn_index":2}"#))
        await fulfillment(of: [updated], timeout: 2)
        XCTAssertEqual(store.messages.filter { $0.copyText == "user turn" }.count, 1)
        guard case let .message(tail) = store.transcript.rows.last else {
            return XCTFail("expected user row")
        }
        XCTAssertEqual(tail.message.copyText, "user turn")
        XCTAssertFalse(tail.showActions)
    }

    func testPauseInvalidatesInFlightSnapshotWithoutPollutingRestart() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.hold([1])
        let old = Task { await store.refresh() }
        try await waitFor { LifecycleURLProtocol.snapshotHits == 1 }
        store.pause()
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        LifecycleURLProtocol.release(1, body: snapshot(sequence: 100, state: "running"))
        let result = await old.value
        XCTAssertEqual(result, .stopped)
        XCTAssertEqual(store.state, .idle)
        XCTAssertEqual(store.messages.first?.copyText, "done")
        XCTAssertEqual(frames.attachments, [1])
        XCTAssertNil(store.lastError)
    }

    func testStopDuringSnapshotFailureEndsRetries() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(status: 503, body: snapshotFailure)
        store.start()
        try await waitFor { store.lastError != nil }
        store.stop()
        let hits = LifecycleURLProtocol.snapshotHits
        LifecycleURLProtocol.respond()
        try await Task.sleep(for: .milliseconds(1400))
        XCTAssertEqual(LifecycleURLProtocol.snapshotHits, hits)
        XCTAssertFalse(store.hasLoaded)
        XCTAssertFalse(store.isStreaming)
        XCTAssertTrue(frames.attachments.isEmpty)
    }

    func testTerminalSnapshotBehindFrameKeepsCursorAndReplaysNextTurn() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(event(2, "turn.started"))
        try await waitFor { store.isBusy }
        LifecycleURLProtocol.respond(body: snapshot(sequence: 3))
        frames.yield(event(4, "turn.finished"))
        frames.yield(event(4, "turn.started", #"{"prompt":"duplicate terminal"}"#))
        frames.yield(event(5, "turn.started", #"{"prompt":"next"}"#))
        try await waitFor { store.messages.last?.copyText == "next" }
        XCTAssertTrue(store.isBusy)
        XCTAssertEqual(store.messages.first?.copyText, "canonical")
        XCTAssertFalse(store.messages.contains { $0.copyText == "duplicate terminal" })
        XCTAssertEqual(LifecycleURLProtocol.snapshotHits, 2)
    }

    func testModelFailureSealsDraftButCompactionRetryStaysInSameTurn() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(event(2, "turn.started", #"{"prompt":"work"}"#))
        frames.yield(event(3, "model.text_delta", #"{"request_id":"r1","delta":"partial"}"#))
        frames.yield(event(4, "model.request_failed"))
        try await waitFor { store.activityGeneration == 2 }
        XCTAssertTrue(store.isBusy)
        guard case let .text(sealed) = store.draft?.segments.first else { return XCTFail("expected sealed text") }
        XCTAssertFalse(sealed.live)
        XCTAssertEqual(sealed.text, "partial")
        frames.yield(event(5, "run.phase_changed", #"{"phase":"compacting"}"#))
        frames.yield(event(6, "context.compacted"))
        frames.yield(event(7, "model.request_started", #"{"request_id":"r2"}"#))
        frames.yield(event(8, "model.text_delta", #"{"request_id":"r2","delta":"retry"}"#))
        try await waitFor { store.streamRevision == 2 }
        XCTAssertTrue(store.isBusy)
        XCTAssertEqual(store.messages.filter { $0.role == .user }.count, 1)
        XCTAssertEqual(store.draft?.segments.count, 2)
        LifecycleURLProtocol.respond(body: snapshot(sequence: 9))
        frames.yield(event(9, "turn.finished"))
        try await waitFor { !store.isBusy && store.draft == nil }
        XCTAssertEqual(store.messages.first?.copyText, "canonical")
    }

    /// pause() must drop the event loop while keeping drafts and rendered
    /// rows; the next start() must re-run the snapshot handshake (second
    /// /snapshot hit) rather than being swallowed as a no-op.
    func testPauseStopsStreamingAndRestartIsLossless() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let store = SessionStore(sessionId: "s", api: api)
        defer { store.stop() }

        store.composerDraft = "keep me"
        store.start()
        try await waitFor { store.hasLoaded }
        XCTAssertTrue(store.isStreaming)
        let rowCount = store.transcript.rows.count
        XCTAssertGreaterThan(rowCount, 0)
        XCTAssertEqual(LifecycleURLProtocol.snapshotHits, 1)

        store.pause()
        XCTAssertFalse(store.isStreaming)
        XCTAssertEqual(store.composerDraft, "keep me")
        XCTAssertEqual(store.transcript.rows.count, rowCount)

        store.start()
        try await waitFor { LifecycleURLProtocol.snapshotHits >= 2 }
        XCTAssertTrue(store.isStreaming)
        XCTAssertEqual(store.composerDraft, "keep me")
        XCTAssertEqual(store.transcript.rows.count, rowCount)
    }

    /// The list keeps exactly the selected session streaming; re-vending a
    /// paused store through store(for:) resumes it.
    func testSetActivePausesOnlyBackgroundStores() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let list = SessionListStore(api: api)
        defer { list.stop() }

        let storeA = list.store(for: "a")
        let storeB = list.store(for: "b")
        try await waitFor { storeA.isStreaming && storeB.isStreaming }

        list.setActive("a")
        XCTAssertTrue(storeA.isStreaming)
        XCTAssertFalse(storeB.isStreaming)

        storeB.composerDraft = "b's draft"
        list.setActive(nil)
        XCTAssertFalse(storeA.isStreaming)
        XCTAssertFalse(storeB.isStreaming)

        // Selecting b again resumes its stream; the draft survives.
        let storeB2 = list.store(for: "b")
        XCTAssertTrue(storeB2 === storeB)
        try await waitFor { storeB2.isStreaming }
        XCTAssertEqual(storeB2.composerDraft, "b's draft")
    }

    func testReasoningPickerDistinguishesModelDefaultsFromSessionOverrides() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: Data(#"""
        {"state":"idle","session_id":"s","model_name":"test","turn_count":0,"event_seq":1,"reasoning_effort":"medium"}
        """#.utf8))
        let path = "/v1/sessions/s/reasoning"
        LifecycleURLProtocol.respond(to: path, status: 200, json: #"{"Effective":{"effort":"medium"},"Overridden":true}"#)
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        XCTAssertNil(store.reasoningOverride)
        XCTAssertEqual(store.effectiveReasoningEffort, "medium")

        // Choosing the same effort explicitly changes the session preference.
        let pin = try XCTUnwrap(store.pickReasoning("medium"))
        let pinned = await pin.value
        XCTAssertTrue(pinned)
        XCTAssertEqual(store.reasoningOverride, "medium")
        XCTAssertNil(store.pickReasoning("medium"))
        XCTAssertTrue(LifecycleURLProtocol.commands.contains("POST \(path)"))

        frames.yield(event(2, "reasoning.changed", #"{"effective":{"effort":"low"},"overridden":true}"#))
        try await waitFor { store.reasoningOverride == "low" }

        let modelPath = "/v1/sessions/s/model"
        LifecycleURLProtocol.respond(to: modelPath, status: 200, json: #"{"Meta":{"Reasoning":{"Effort":"high"}},"Window":{"effective":80000,"compact_trigger":60000}}"#)
        let other = MetaModels.ModelInfo(provider: "provider", name: "other", contextWindow: nil, reasoning: nil)
        let switchToOther = try XCTUnwrap(store.pickModel(other))
        let switched = await switchToOther.value
        XCTAssertTrue(switched)
        XCTAssertEqual(store.modelName, "other")
        XCTAssertEqual(store.effectiveReasoningEffort, "low")
        XCTAssertEqual(store.reasoningOverride, "low")
        XCTAssertEqual(store.contextWindow, 80000)

        LifecycleURLProtocol.respond(to: path, status: 200, json: #"{"Effective":{"effort":"high"},"Overridden":false}"#)
        let clear = try XCTUnwrap(store.pickReasoning("default"))
        let cleared = await clear.value
        XCTAssertTrue(cleared)
        XCTAssertNil(store.reasoningOverride)
        XCTAssertEqual(store.effectiveReasoningEffort, "high")

        LifecycleURLProtocol.respond(to: modelPath, status: 200, json: #"{"Meta":{"Reasoning":{"Effort":"medium"}}}"#)
        let test = MetaModels.ModelInfo(provider: "provider", name: "test", contextWindow: nil, reasoning: nil)
        let switchBack = try XCTUnwrap(store.pickModel(test))
        let restored = await switchBack.value
        XCTAssertTrue(restored)
        XCTAssertNil(store.window)
        XCTAssertNil(store.contextWindow)
        XCTAssertNil(store.reasoningOverride)
        XCTAssertEqual(store.effectiveReasoningEffort, "medium")

        frames.yield(event(3, "reasoning.changed", #"{"effective":{"budget_tokens":8000},"overridden":false}"#))
        try await waitFor { store.effectiveReasoningEffort == "budget:8000" }
        XCTAssertNil(store.reasoningOverride)
    }

    func testReasoningFallbackFollowsRemoteModelAndCanBeCleared() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: Data(#"""
        {"state":"idle","session_id":"s","provider_name":"p","model_name":"compact","turn_count":0,"event_seq":1,
         "reasoning_effort":"medium","reasoning_fallback_from":"high","window":{"effective":80000,"compact_trigger":64000}}
        """#.utf8))
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        XCTAssertNil(store.reasoningOverride)
        XCTAssertEqual(store.reasoningFallbackFrom, "high")
        XCTAssertEqual(store.effectiveReasoningEffort, "medium")
        XCTAssertEqual(store.contextWindow, 80000)

        frames.yield(event(2, "reasoning.changed", #"""
        {"effective":{"effort":"high"},"overridden":true,"model":{"provider":"q","name":"full",
         "context_window":128000,"window":{"effective":100000,"compact_trigger":75000}}}
        """#))
        try await waitFor { store.reasoningOverride == "high" }
        XCTAssertNil(store.reasoningFallbackFrom)
        XCTAssertEqual(store.effectiveReasoningEffort, "high")
        XCTAssertEqual(store.providerName, "q")
        XCTAssertEqual(store.modelName, "full")
        XCTAssertEqual(store.contextWindow, 100_000)
        XCTAssertEqual(store.compactTriggerRatio, 0.75)

        frames.yield(event(3, "reasoning.changed", #"""
        {"effective":{"effort":"low"},"overridden":false,"fallback_from":"high",
         "model":{"provider":"p","name":"compact","context_window":32000}}
        """#))
        // Subsequent requests in a running turn can still report that turn's old model.
        frames.yield(event(4, "model.request_started", #"{"request_id":"r","model_name":"full"}"#))
        try await waitFor { store.activityGeneration > 0 }
        XCTAssertEqual(store.providerName, "p")
        XCTAssertEqual(store.modelName, "compact")
        XCTAssertNil(store.window)
        XCTAssertEqual(store.contextWindow, 32000)
        XCTAssertNil(store.reasoningOverride)
        XCTAssertEqual(store.reasoningFallbackFrom, "high")
        XCTAssertEqual(store.effectiveReasoningEffort, "low")

        let path = "/v1/sessions/s/reasoning"
        LifecycleURLProtocol.respond(to: path, status: 200, json: #"""
        {"Effective":{"effort":"medium"},"Overridden":false,"event_seq":5,"model":{"provider":"q","name":"full",
         "window":{"effective":102000,"compact_trigger":78000}}}
        """#)
        let clear = try XCTUnwrap(store.pickReasoning("default"))
        let cleared = await clear.value
        XCTAssertTrue(cleared)
        XCTAssertTrue(LifecycleURLProtocol.commands.contains("POST \(path)"))
        XCTAssertEqual(store.modelName, "full")
        XCTAssertEqual(store.providerName, "q")
        XCTAssertEqual(store.contextWindow, 102_000)
        XCTAssertEqual(store.window?.compactTrigger, 78000)
        XCTAssertNil(store.reasoningOverride)
        XCTAssertNil(store.reasoningFallbackFrom)
        XCTAssertEqual(store.effectiveReasoningEffort, "medium")
        XCTAssertNil(store.pickReasoning("default"))
    }

    func testModelReceiptKeepsFallbackWithoutSkippingStreamOrOlderSnapshotContent() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        let path = "/v1/sessions/s/model"
        LifecycleURLProtocol.respond(to: path, status: 200, json: #"""
        {"Meta":{"ContextWindow":64000,"Reasoning":{"Effort":"auto"}},"Window":{"effective":50000},
         "Reasoning":{"Effective":{"effort":"low"},"Overridden":false,"fallback_from":"high","event_seq":5,
                      "model":{"provider":"p","name":"compact","context_window":64000}}}
        """#)
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        let model = MetaModels.ModelInfo(provider: "p", name: "compact", contextWindow: nil, reasoning: nil)
        let write = try XCTUnwrap(store.pickModel(model))
        let acknowledged = await write.value
        XCTAssertTrue(acknowledged)
        XCTAssertEqual(store.modelName, "compact")
        XCTAssertEqual(store.providerName, "p")
        XCTAssertNil(store.window)
        XCTAssertEqual(store.contextWindow, 64000)
        XCTAssertNil(store.reasoningOverride)
        XCTAssertEqual(store.effectiveReasoningEffort, "low")
        XCTAssertEqual(store.reasoningFallbackFrom, "high")

        LifecycleURLProtocol.respond(body: snapshot(sequence: 2))
        let refreshed = await store.refresh()
        XCTAssertEqual(refreshed, .committed)
        XCTAssertEqual(store.messages.last?.copyText, "canonical")
        XCTAssertEqual(store.modelName, "compact")
        XCTAssertEqual(store.contextWindow, 64000)
        XCTAssertEqual(store.reasoningFallbackFrom, "high")

        frames.yield(event(3, "reasoning.changed", #"""
        {"effective":{"effort":"high"},"overridden":true,"model":{"provider":"q","name":"old","window":{"effective":40000}}}
        """#))
        frames.yield(event(4, "context.usage", #"{"occupancy_tokens":9000}"#))
        try await waitFor { store.occupancy == 9000 }
        XCTAssertEqual(store.modelName, "compact")
        XCTAssertNil(store.window)
        XCTAssertNil(store.reasoningOverride)
        XCTAssertEqual(store.effectiveReasoningEffort, "low")
        XCTAssertEqual(store.reasoningFallbackFrom, "high")

        store.pause()
        store.start()
        try await waitFor { frames.attachments.count == 2 }
        XCTAssertEqual(frames.attachments, [1, 4])
        XCTAssertEqual(store.reasoningFallbackFrom, "high")
    }

    func testSnapshotReasoningDialCanLeadTheStreamCursor() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: Data(#"""
        {"state":"idle","session_id":"s","provider_name":"p","model_name":"m","turn_count":0,
         "event_seq":20,"model_settings_seq":22,"reasoning_effort":"medium","reasoning_fallback_from":"high",
         "reasoning_options":{"levels":["off","medium"],"default_effort":"medium"}}
        """#.utf8))
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        XCTAssertEqual(frames.attachments, [20])
        XCTAssertEqual(store.reasoningOptions?.levels, ["off", "medium"])
        XCTAssertEqual(store.reasoningOptions?.defaultEffort, "medium")
        XCTAssertEqual(store.reasoningFallbackFrom, "high")

        let expanded = #"""
        {"effective":{"effort":"high"},"overridden":true,"model":{"provider":"p","name":"m",
         "reasoning":{"levels":["off","medium","high"],"default_effort":"medium"}}}
        """#
        frames.yield(event(21, "reasoning.changed", expanded))
        frames.yield(event(22, "context.usage", #"{"occupancy_tokens":9000}"#))
        try await waitFor { store.occupancy == 9000 }
        XCTAssertEqual(store.effectiveReasoningEffort, "medium")
        XCTAssertEqual(store.reasoningOptions?.levels, ["off", "medium"])

        frames.yield(event(23, "reasoning.changed", expanded))
        try await waitFor { store.reasoningOverride == "high" }
        XCTAssertEqual(store.reasoningOptions?.levels, ["off", "medium", "high"])
        XCTAssertNil(store.reasoningFallbackFrom)
    }

    func testReasoningWriteBlocksReentryAndSendUntilAcknowledged() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        let reasoningPath = "/v1/sessions/s/reasoning"
        let promptPath = "/v1/sessions/s/prompts"
        LifecycleURLProtocol.holdPost(to: reasoningPath)
        LifecycleURLProtocol.holdPost(to: promptPath)
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        store.composerDraft = "next prompt"
        XCTAssertTrue(store.canSendDraft)
        let write = try XCTUnwrap(store.pickReasoning("high"))
        let model = MetaModels.ModelInfo(provider: "p", name: "other", contextWindow: nil, reasoning: nil)
        XCTAssertEqual(store.changingModelSetting, .reasoning)
        XCTAssertFalse(store.canChangeModelSettings)
        XCTAssertFalse(store.canSendDraft)
        XCTAssertNil(store.pickReasoning("low"))
        XCTAssertNil(store.pickModel(model))
        XCTAssertNil(store.sendComposerDraft())
        XCTAssertEqual(store.composerDraft, "next prompt")
        try await waitFor { LifecycleURLProtocol.commands.contains("POST \(reasoningPath)") }
        XCTAssertEqual(LifecycleURLProtocol.commands.filter { $0.hasPrefix("POST ") }, ["POST \(reasoningPath)"])
        LifecycleURLProtocol.replyToPost(to: reasoningPath, json: #"{"Effective":{"effort":"high"},"Overridden":true,"event_seq":2}"#)
        let acknowledged = await write.value
        XCTAssertTrue(acknowledged)
        XCTAssertNil(store.changingModelSetting)
        XCTAssertEqual(store.reasoningOverride, "high")
        XCTAssertTrue(store.canSendDraft)

        let send = try XCTUnwrap(store.sendComposerDraft())
        XCTAssertTrue(store.sendingPrompt)
        XCTAssertNil(store.pickReasoning("low"))
        XCTAssertNil(store.pickModel(model))
        try await waitFor { LifecycleURLProtocol.commands.contains("POST \(promptPath)") }
        LifecycleURLProtocol.replyToPost(to: promptPath, json: "{}")
        await send.value
        XCTAssertEqual(LifecycleURLProtocol.commands.filter { $0.hasPrefix("POST ") }, ["POST \(reasoningPath)", "POST \(promptPath)"])
        XCTAssertEqual(store.composerDraft, "")
    }

    func testOlderReasoningReceiptCannotOverwriteNewerRemoteSettings() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        let path = "/v1/sessions/s/reasoning"
        LifecycleURLProtocol.holdPost(to: path)
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        let write = try XCTUnwrap(store.pickReasoning("high"))
        try await waitFor { LifecycleURLProtocol.commands.contains("POST \(path)") }
        frames.yield(event(3, "reasoning.changed", #"""
        {"effective":{"effort":"low"},"overridden":false,"fallback_from":"high",
         "model":{"provider":"remote","name":"compact","window":{"effective":40000}}}
        """#))
        try await waitFor { store.reasoningFallbackFrom == "high" }
        LifecycleURLProtocol.replyToPost(to: path, json: #"""
        {"Effective":{"effort":"high"},"Overridden":true,"event_seq":2,
         "model":{"provider":"local","name":"full","context_window":100000}}
        """#)
        let acknowledged = await write.value
        XCTAssertTrue(acknowledged)
        XCTAssertNil(store.changingModelSetting)
        XCTAssertEqual(store.modelName, "compact")
        XCTAssertEqual(store.providerName, "remote")
        XCTAssertEqual(store.contextWindow, 40000)
        XCTAssertEqual(store.effectiveReasoningEffort, "low")
        XCTAssertNil(store.reasoningOverride)
        XCTAssertEqual(store.reasoningFallbackFrom, "high")
    }

    func testModelWriteSurvivesPauseAndSameInstanceReattach() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        let path = "/v1/sessions/s/model"
        LifecycleURLProtocol.holdPost(to: path)
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(connected)
        try await waitFor { store.connection == .live }
        let model = MetaModels.ModelInfo(provider: "p", name: "other", contextWindow: nil, reasoning: nil)
        let write = try XCTUnwrap(store.pickModel(model))
        try await waitFor { LifecycleURLProtocol.commands.contains("POST \(path)") }
        store.pause()
        store.start()
        try await waitFor { frames.attachments.count == 2 }
        frames.yield(connected, on: 1)
        try await waitFor { store.connection == .live }
        XCTAssertEqual(store.changingModelSetting, .model)
        LifecycleURLProtocol.replyToPost(to: path, json: #"""
        {"Reasoning":{"Effective":{"effort":"low"},"Overridden":false,"event_seq":2,
                      "model":{"provider":"p","name":"other","window":{"effective":47000}}}}
        """#)
        let acknowledged = await write.value
        XCTAssertTrue(acknowledged)
        XCTAssertNil(store.changingModelSetting)
        XCTAssertEqual(store.modelName, "other")
        XCTAssertEqual(store.contextWindow, 47000)
        XCTAssertEqual(store.effectiveReasoningEffort, "low")
    }

    func testBrokerResetDiscardsOldReceiptWithoutClearingNewWrite() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        let modelPath = "/v1/sessions/s/model"
        let reasoningPath = "/v1/sessions/s/reasoning"
        LifecycleURLProtocol.respond(body: snapshot(sequence: 40))
        LifecycleURLProtocol.holdPost(to: modelPath)
        LifecycleURLProtocol.holdPost(to: reasoningPath)
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        frames.yield(connected)
        try await waitFor { store.connection == .live }
        let model = MetaModels.ModelInfo(provider: "old", name: "stale", contextWindow: nil, reasoning: nil)
        let oldWrite = try XCTUnwrap(store.pickModel(model))
        try await waitFor { LifecycleURLProtocol.commands.contains("POST \(modelPath)") }
        LifecycleURLProtocol.respond(body: Data(#"""
        {"state":"idle","session_id":"s","model_name":"after-reset","provider_name":"new","turn_count":2,
         "event_seq":2,"reasoning_effort":"medium","window":{"effective":60000}}
        """#.utf8))
        frames.yield(SSEFrame(content: .event(id: nil, event: "server.resync", data: "{}")))
        try await waitFor { frames.attachments.count == 2 }
        XCTAssertEqual(frames.attachments, [40, 2])
        XCTAssertEqual(store.modelName, "after-reset")
        XCTAssertEqual(store.effectiveReasoningEffort, "medium")
        XCTAssertNil(store.changingModelSetting)
        let newWrite = try XCTUnwrap(store.pickReasoning("low"))
        try await waitFor { LifecycleURLProtocol.commands.contains("POST \(reasoningPath)") }

        LifecycleURLProtocol.replyToPost(to: modelPath, json: #"""
        {"Reasoning":{"Effective":{"effort":"high"},"Overridden":true,"event_seq":41,
                      "model":{"provider":"old","name":"stale","context_window":120000}}}
        """#)
        let oldAcknowledged = await oldWrite.value
        XCTAssertFalse(oldAcknowledged)
        XCTAssertEqual(store.changingModelSetting, .reasoning)
        XCTAssertEqual(store.modelName, "after-reset")
        XCTAssertEqual(store.contextWindow, 60000)
        XCTAssertEqual(store.effectiveReasoningEffort, "medium")
        LifecycleURLProtocol.replyToPost(to: reasoningPath, json: #"{"Effective":{"effort":"low"},"Overridden":true,"event_seq":3}"#)
        let newAcknowledged = await newWrite.value
        XCTAssertTrue(newAcknowledged)
        XCTAssertEqual(store.reasoningOverride, "low")
        XCTAssertNil(store.changingModelSetting)
    }

    func testContextUsageCanExceedTheEffectiveWindow() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: Data(#"""
        {"state":"idle","session_id":"s","model_name":"test","turn_count":1,"event_seq":1,
         "occupancy":115000,"context_window":128000,"window":{"effective":100000,"compact_trigger":78000}}
        """#.utf8))
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        XCTAssertEqual(try XCTUnwrap(store.occupancyFraction), 1.15, accuracy: 0.0001)
        XCTAssertEqual(store.compactTriggerRatio, 0.78, accuracy: 0.0001)

        frames.yield(event(2, "context.usage", #"{"occupancy_tokens":60000}"#))
        try await waitFor { store.occupancy == 60000 }
        XCTAssertEqual(try XCTUnwrap(store.occupancyFraction), 0.6, accuracy: 0.0001)
    }

    func testApprovalModeRemainsVisibleWhileReattachingTheSession() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        let path = "/v1/sessions/s/approval-mode"
        let get = "GET \(path)"
        LifecycleURLProtocol.respond(to: path, status: 200, json: #"{"mode":"request-approval","full_access_allowed":true}"#)
        store.start()
        try await waitFor { store.canPickApprovalMode(.fullAccess) && frames.attachments.count == 1 }
        let generation = store.approvalModeGeneration

        store.pause()
        XCTAssertEqual(store.approvalModeStatus?.mode, .requestApproval)
        XCTAssertFalse(store.canChangeApprovalMode)
        LifecycleURLProtocol.hold([2])
        LifecycleURLProtocol.holdCommand(get)
        store.start()
        try await waitFor { LifecycleURLProtocol.snapshotHits == 2 }
        XCTAssertEqual(store.approvalModeStatus?.mode, .requestApproval)
        XCTAssertEqual(LifecycleURLProtocol.commands, [get])

        LifecycleURLProtocol.release(2)
        try await waitFor { LifecycleURLProtocol.commands == [get, get] && frames.attachments.count == 2 }
        XCTAssertEqual(store.approvalModeStatus?.mode, .requestApproval)
        XCTAssertFalse(store.canChangeApprovalMode)
        await store.pickApprovalMode(.fullAccess, expectedGeneration: store.approvalModeGeneration, confirmFullAccess: true)
        XCTAssertEqual(LifecycleURLProtocol.commands, [get, get])

        LifecycleURLProtocol.replyToCommand(get, json: #"{"mode":"auto-review","full_access_allowed":true}"#)
        try await waitFor { store.approvalModeStatus?.mode == .autoReview && store.canPickApprovalMode(.fullAccess) }
        await store.pickApprovalMode(.fullAccess, expectedGeneration: generation, confirmFullAccess: true)
        XCTAssertEqual(LifecycleURLProtocol.commands, [get, get])
    }

    func testApprovalModeFocusRefreshKeepsTheLabelEvenIfTheRequestFails() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let store = makeStore(api, frames: LifecycleFrames())
        defer { store.stop() }
        let path = "/v1/sessions/s/approval-mode"
        let get = "GET \(path)"
        LifecycleURLProtocol.respond(to: path, status: 200, json: #"{"mode":"auto-review","full_access_allowed":true}"#)
        store.start()
        try await waitFor { store.canPickApprovalMode(.fullAccess) }
        let status = store.approvalModeStatus

        LifecycleURLProtocol.holdCommand(get)
        store.reloadApprovalMode()
        try await waitFor { LifecycleURLProtocol.commands == [get, get] }
        XCTAssertEqual(store.approvalModeStatus, status)
        XCTAssertFalse(store.canChangeApprovalMode)
        let generation = store.approvalModeGeneration
        store.reloadApprovalMode()
        XCTAssertEqual(store.approvalModeGeneration, generation)
        LifecycleURLProtocol.replyToCommand(get, status: 503, json: #"{"error":{"code":"unavailable","message":"Try again"}}"#)
        try await waitFor { store.approvalModeLoadError != nil }
        XCTAssertEqual(store.approvalModeStatus, status)
        XCTAssertFalse(store.canChangeApprovalMode)

        LifecycleURLProtocol.respond(to: path, status: 200, json: #"{"mode":"request-approval","full_access_allowed":false}"#)
        store.reloadApprovalMode()
        try await waitFor { store.approvalModeStatus?.mode == .requestApproval && store.canChangeApprovalMode }
        XCTAssertNil(store.approvalModeLoadError)
        XCTAssertFalse(store.canPickApprovalMode(.fullAccess))
        XCTAssertEqual(LifecycleURLProtocol.commands, [get, get, get])
    }

    func testApprovalModeConfigRefreshSupersedesAnEarlierRead() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let store = makeStore(api, frames: LifecycleFrames())
        defer { store.stop() }
        let path = "/v1/sessions/s/approval-mode"
        let get = "GET \(path)"
        LifecycleURLProtocol.respond(to: path, status: 200, json: #"{"mode":"auto-review","full_access_allowed":true}"#)
        store.start()
        try await waitFor { store.canPickApprovalMode(.fullAccess) }

        LifecycleURLProtocol.holdCommand(get)
        store.reloadApprovalMode()
        try await waitFor { LifecycleURLProtocol.commands == [get, get] }
        LifecycleURLProtocol.respond(to: path, status: 200, json: #"{"mode":"auto-review","full_access_allowed":false}"#)
        store.reloadApprovalMode(force: true)
        try await waitFor { store.approvalModeStatus?.fullAccessAllowed == false && store.canChangeApprovalMode }
        XCTAssertEqual(LifecycleURLProtocol.commands, [get, get, get])
    }

    func testApprovalModeFocusDefersRefreshUntilAnInFlightWriteSettles() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let store = makeStore(api, frames: LifecycleFrames())
        defer { store.stop() }
        let path = "/v1/sessions/s/approval-mode"
        let get = "GET \(path)"
        let post = "POST \(path)"
        LifecycleURLProtocol.respond(to: path, status: 200, json: #"{"mode":"request-approval","full_access_allowed":true}"#)
        store.start()
        try await waitFor { store.canPickApprovalMode(.autoReview) }

        LifecycleURLProtocol.holdPost(to: path)
        let write = Task { await store.pickApprovalMode(.autoReview, expectedGeneration: store.approvalModeGeneration) }
        try await waitFor { LifecycleURLProtocol.commands == [get, post] }
        let generation = store.approvalModeGeneration
        store.reloadApprovalMode()
        XCTAssertEqual(store.approvalModeGeneration, generation)
        XCTAssertTrue(store.changingApprovalMode)
        XCTAssertEqual(store.approvalModeStatus?.mode, .requestApproval)

        LifecycleURLProtocol.holdCommand(get)
        LifecycleURLProtocol.replyToPost(to: path, json: #"{"mode":"auto-review","full_access_allowed":true}"#)
        await write.value
        try await waitFor { LifecycleURLProtocol.commands == [get, post, get] }
        XCTAssertEqual(store.approvalModeStatus?.mode, .autoReview)
        XCTAssertFalse(store.canChangeApprovalMode)

        LifecycleURLProtocol.replyToCommand(get, json: #"{"mode":"auto-review","full_access_allowed":false}"#)
        try await waitFor { store.approvalModeStatus?.fullAccessAllowed == false && store.canChangeApprovalMode }
    }

    func testApprovalModeWriteCannotCrossSessionsOrOverwriteReattachedState() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let framesA = LifecycleFrames()
        let storeA = makeStore(api, frames: framesA)
        let framesB = LifecycleFrames()
        let storeB = SessionStore(
            sessionId: "other", api: api, eventFrames: { id, after in framesB.frames(id, after: after) },
        )
        defer {
            storeA.stop()
            storeB.stop()
        }
        let pathA = "/v1/sessions/s/approval-mode"
        let pathB = "/v1/sessions/other/approval-mode"
        LifecycleURLProtocol.respond(to: pathA, status: 200, json: #"{"mode":"request-approval","full_access_allowed":true}"#)
        LifecycleURLProtocol.respond(to: pathB, status: 200, json: #"{"mode":"auto-review","full_access_allowed":false}"#)
        LifecycleURLProtocol.holdPost(to: pathA)

        storeA.start()
        try await waitFor { storeA.canPickApprovalMode(.fullAccess) }
        let generation = storeA.approvalModeGeneration
        await storeA.pickApprovalMode(.fullAccess, expectedGeneration: generation)
        XCTAssertEqual(LifecycleURLProtocol.commands, ["GET \(pathA)"])
        storeA.composerDraft = "keep this draft"
        let write = Task {
            await storeA.pickApprovalMode(.fullAccess, expectedGeneration: generation, confirmFullAccess: true)
        }
        try await waitFor { LifecycleURLProtocol.commands.contains("POST \(pathA)") }
        XCTAssertTrue(storeA.changingApprovalMode)
        XCTAssertNil(storeA.sendComposerDraft())
        await storeA.pickApprovalMode(.autoReview, expectedGeneration: storeA.approvalModeGeneration)

        storeA.pause()
        storeB.start()
        try await waitFor { storeB.approvalModeStatus?.mode == .autoReview }
        XCTAssertEqual(storeA.approvalModeStatus?.mode, .requestApproval)
        XCTAssertFalse(storeA.canChangeApprovalMode)
        XCTAssertFalse(storeB.canPickApprovalMode(.fullAccess))
        await storeB.pickApprovalMode(.fullAccess, expectedGeneration: storeB.approvalModeGeneration, confirmFullAccess: true)

        storeB.pause()
        storeA.start()
        try await waitFor { framesA.attachments.count == 2 }
        XCTAssertEqual(storeA.approvalModeStatus?.mode, .requestApproval)
        XCTAssertFalse(storeA.canChangeApprovalMode)
        XCTAssertEqual(LifecycleURLProtocol.commands, ["GET \(pathA)", "POST \(pathA)", "GET \(pathB)"])
        let reloaded = #"{"mode":"auto-review","full_access_allowed":true}"#
        LifecycleURLProtocol.respond(to: pathA, status: 200, json: reloaded)
        LifecycleURLProtocol.replyToPost(to: pathA, json: #"{"mode":"full-access","full_access_allowed":true}"#)
        await write.value
        try await waitFor { storeA.approvalModeStatus?.mode == .autoReview }
        XCTAssertEqual(storeB.approvalModeStatus?.mode, .autoReview)
        XCTAssertFalse(storeB.canChangeApprovalMode)
        XCTAssertEqual(storeA.composerDraft, "keep this draft")
        XCTAssertNil(storeA.lastError)
        await storeA.pickApprovalMode(.fullAccess, expectedGeneration: generation, confirmFullAccess: true)
        XCTAssertEqual(LifecycleURLProtocol.commands, ["GET \(pathA)", "POST \(pathA)", "GET \(pathB)", "GET \(pathA)"])
    }

    func testApprovalModeRejectionReloadsPolicyAndBusyStatePreventsAnotherWrite() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        let path = "/v1/sessions/s/approval-mode"
        LifecycleURLProtocol.respond(to: path, status: 200, json: #"{"mode":"request-approval","full_access_allowed":true}"#)
        store.start()
        try await waitFor { store.canPickApprovalMode(.fullAccess) && frames.attachments.count == 1 }

        let generation = store.approvalModeGeneration
        LifecycleURLProtocol.holdPost(to: path)
        let write = Task {
            await store.pickApprovalMode(.fullAccess, expectedGeneration: generation, confirmFullAccess: true)
        }
        try await waitFor { LifecycleURLProtocol.commands.contains("POST \(path)") }
        LifecycleURLProtocol.respond(to: path, status: 200, json: #"{"mode":"request-approval","full_access_allowed":false}"#)
        LifecycleURLProtocol.replyToPost(
            to: path, status: 409, json: #"{"error":{"code":"busy","message":"Session is busy"}}"#,
        )
        await write.value
        try await waitFor { store.approvalModeStatus?.fullAccessAllowed == false }
        XCTAssertEqual(store.approvalModeStatus?.mode, .requestApproval)
        XCTAssertTrue(store.lastError?.contains("Session is busy") == true)
        XCTAssertFalse(store.canPickApprovalMode(.fullAccess))
        frames.yield(event(2, "turn.started", #"{"prompt":"working"}"#))
        try await waitFor { store.isBusy }
        await store.pickApprovalMode(.autoReview, expectedGeneration: store.approvalModeGeneration)
        XCTAssertEqual(LifecycleURLProtocol.commands, ["GET \(path)", "POST \(path)", "GET \(path)"])
    }

    func testAutoReviewResolutionWithoutPendingCardIsInformational() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: processSnapshot(state: "running", sequence: 1, closure: false, runId: "r"))
        let getMode = "GET /v1/sessions/s/approval-mode"
        LifecycleURLProtocol.holdCommand(getMode)
        store.start()
        try await waitFor { frames.attachments.count == 1 && LifecycleURLProtocol.commands.contains(getMode) }
        frames.yield(connected)
        frames.yield(event(2, "run.phase_changed", #"{"phase":"awaiting_approval"}"#, runId: "r"))
        try await waitFor { store.state == .awaitingApproval }
        XCTAssertNil(store.approvalModeStatus)
        XCTAssertEqual(store.liveActivity, .reviewingPermissions)
        XCTAssertEqual(store.pendingRequestCount, 0)
        LifecycleURLProtocol.replyToCommand(getMode, json: #"{"mode":"auto-review","full_access_allowed":true}"#)
        try await waitFor { store.approvalModeStatus?.mode == .autoReview }
        XCTAssertEqual(store.liveActivity, .reviewingPermissions)

        let automatic = #"{"approval_id":"auto","call_id":"c","decision":"allow","reviewer":"auto_review","reason":"Within the workspace."}"#
        frames.yield(event(3, "tool.prepared", #"{"call_id":"c","tool_name":"run_cmd"}"#, runId: "r"))
        frames.yield(event(4, "approval.resolved", automatic, runId: "r"))
        try await waitFor { store.draft?.toolModels["c"]?.approvals.results.count == 1 }
        XCTAssertEqual(store.state, .running)
        XCTAssertEqual(store.pendingRequestCount, 0)
        let automated = try XCTUnwrap(store.draft?.toolModels["c"]?.approvals.results.first)
        XCTAssertEqual(automated.decision, "allow")
        XCTAssertEqual(automated.reviewer, .autoReview)
        XCTAssertEqual(automated.reason, "Within the workspace.")
        XCTAssertEqual(LoomCopy.approvalReceiptTitle(automated), "自动审核通过")
        XCTAssertNotEqual(store.liveActivity, .reviewingPermissions)

        frames.yield(event(5, "approval.requested", #"{"approval_id":"human","call_id":"h","tool_name":"run_cmd","risk":2,"description":"review","args_hash":"hash"}"#, runId: "r"))
        try await waitFor { !store.unmatchedApprovalTools.isEmpty }
        XCTAssertEqual(store.unmatchedApprovalTools.first?.approvals.pending.first?.approvalId, "human")
        frames.yield(event(6, "tool.prepared", #"{"call_id":"h","tool_name":"run_cmd"}"#, runId: "r"))
        frames.yield(event(7, "approval.resolved", automatic, runId: "r"))
        // An automatic result must not consume the card even if the IDs overlap.
        frames.yield(event(8, "approval.resolved", #"{"approval_id":"human","call_id":"h","decision":"deny","reviewer":"auto_review"}"#, runId: "r"))
        try await waitFor { store.draft?.toolModels["h"]?.approvals.results.first?.id == "auto-review:human" }
        XCTAssertTrue(store.unmatchedApprovalTools.isEmpty)
        XCTAssertEqual(store.draft?.toolModels["c"]?.approvals.results, [automated])
        XCTAssertEqual(store.draft?.toolModels["h"]?.approvals.pending.map(\.approvalId), ["human"])
        let refused = try XCTUnwrap(store.draft?.toolModels["h"]?.approvals.results.first)
        XCTAssertEqual(LoomCopy.approvalReceiptTitle(refused), "自动审核拒绝 · 未执行")
        XCTAssertEqual(store.draft?.visibleSegments(showingProcess: false).count, 1)
        XCTAssertEqual(store.liveActivity, .awaitingApproval(approvalId: "human", target: "run_cmd"))
        XCTAssertEqual(store.state, .awaitingApproval)

        // An older echo without call_id can settle only its matching waiter.
        frames.yield(event(9, "approval.resolved", #"{"approval_id":"human","decision":"deny","actor":"other-client","reviewer":"human"}"#, runId: "r"))
        try await waitFor { store.pendingRequestCount == 0 }
        XCTAssertEqual(store.state, .running)
        let human = try XCTUnwrap(store.draft?.toolModels["h"]?.approvals.results.last)
        XCTAssertEqual(human.decision, "deny")
        XCTAssertEqual(LoomCopy.approvalReceiptTitle(human), LoomCopy.approvalDenied)
        XCTAssertEqual(human.actor, "other-client")
        XCTAssertEqual(human.callId, "h")
        XCTAssertTrue(try XCTUnwrap(store.draft?.toolModels["h"]?.approvals.pending).isEmpty)
        XCTAssertTrue(store.draft?.visibleSegments(showingProcess: false).isEmpty == true)
        XCTAssertEqual(store.currentProcessSummary.issueLabel, "1 次审批拒绝")

        frames.yield(event(10, "tool.completed", #"""
        {"call_id":"h","tool_name":"run_cmd","status":"error","error":"permission_denied",
         "error_message":"Not approved","preview":"Not approved","duration_ms":3}
        """#, runId: "r"))
        try await waitFor { store.draft?.toolModels["h"]?.errorCode == "permission_denied" }
        let tool = try XCTUnwrap(store.draft?.toolModels["h"])
        XCTAssertEqual(tool.displayStatus, .approvalDenied)
        XCTAssertEqual(tool.errorMessage, "Not approved")
        XCTAssertNil(tool.executionDurationMs)
        XCTAssertNil(tool.distinctOutput)
        XCTAssertEqual(store.currentProcessSummary.issues.map(\.id), ["h"])
    }

    func testEverforestBaseColorsKeepTheirDarkAndLightValues() {
        let tokens: [(String, Color, UInt32, UInt32)] = [
            ("canvas", Theme.bg0, 0x1E2326, 0xFDF6E3),
            ("sidebar", Theme.panelSurface, 0x272E33, 0xF4F0D9),
            ("user message", Theme.bubbleUser, 0x2E383C, 0xEFEBD4),
            ("border", Theme.borderStrong, 0x3D484D, 0xE2DCC4),
            ("code surface", Theme.codeSurface, 0x141B1E, 0xF4F0D9),
            ("body text", Theme.fg, 0xD3C6AA, 0x4F5B63),
            ("accent", Theme.primary, 0x7FBBB3, 0x2273A8),
            ("success", Theme.success, 0xA7C080, 0x8DA101),
            ("warning", Theme.warning, 0xDBBC7F, 0xDFA000),
            ("error", Theme.error, 0xE67E80, 0xF85552),
        ]
        for scheme in [ColorScheme.dark, .light] {
            var environment = EnvironmentValues()
            environment.colorScheme = scheme
            for (label, color, dark, light) in tokens {
                let hex = scheme == .dark ? dark : light
                let resolved = color.resolve(in: environment)
                XCTAssertEqual(resolved.red, Float((hex >> 16) & 0xFF) / 255, accuracy: 0.001, "\(scheme): \(label)")
                XCTAssertEqual(resolved.green, Float((hex >> 8) & 0xFF) / 255, accuracy: 0.001, "\(scheme): \(label)")
                XCTAssertEqual(resolved.blue, Float(hex & 0xFF) / 255, accuracy: 0.001, "\(scheme): \(label)")
                XCTAssertEqual(resolved.opacity, 1, "\(scheme): \(label)")
            }
        }
    }

    func testStatusLabelsKeepReadableContrastInBothAppearances() {
        let kinds: [TraceRowKind] = [.user, .assistant, .reasoning, .tool, .notice, .error]
        let verdicts: [MazeVerdict] = [.ok, .answer, .error, .deadend, .retry, .pending]
        let pairs = kinds.map { ("trace \($0)", $0.badgeForeground, StatusPill.surface) }
            + verdicts.map { ("maze badge \($0)", $0.badgeForeground, StatusPill.surface) }
            + verdicts.map { ("maze plot \($0)", $0.plotLabelForeground, $0.color) }
            + [
                ("untracked file", Theme.successText, StatusPill.surface),
                ("truncated diff", Theme.warningText, StatusPill.surface),
                ("secondary text on canvas", Theme.muted, Theme.bg0),
                ("secondary text on module", Theme.muted, Theme.cardSurface),
                ("secondary text on panel", Theme.muted, Theme.panelSurface),
                ("secondary text on highlighted control", Theme.muted, Theme.controlHighlight),
                ("model picker details on highlight", Theme.hint, Theme.controlHighlight),
                ("current model on highlight", Theme.primaryText, Theme.controlHighlight),
                ("copy confirmation on hover", Theme.successText, Theme.controlHighlight),
                ("stop control on hover", Theme.errorText, Theme.controlHighlight),
                ("sidebar selection", Theme.primaryText, Theme.selection),
                ("secondary text on sidebar selection", Theme.muted, Theme.selection),
                ("user message", Theme.fg, Theme.bubbleUser),
                ("composer selection", Color(nsColor: Theme.AppKit.fg), Color(nsColor: Theme.AppKit.textSelection)),
                ("field placeholder", Theme.muted, Theme.fieldSurface),
                ("inline code", Theme.fg, Theme.inlineCodeBackground),
                ("inserted line sign", Theme.successText, Theme.diffAdded),
                ("deleted line sign", Theme.errorText, Theme.diffRemoved),
                ("primary action", Theme.onAccent, Theme.primary),
                ("primary action on hover", Theme.onAccent, Theme.primaryHover),
                ("destructive action", Theme.onDanger, Theme.errorText),
                ("completed step checkmark", Theme.onBrightFill, Theme.success),
            ]

        // Normal-size text must pass 4.5:1 on each actual surface in both appearances.
        for scheme in [ColorScheme.light, .dark] {
            var environment = EnvironmentValues()
            environment.colorScheme = scheme
            func luminance(_ color: Color) -> Double {
                let rgb = color.resolve(in: environment)
                return 0.2126 * Double(rgb.linearRed) + 0.7152 * Double(rgb.linearGreen) + 0.0722 * Double(rgb.linearBlue)
            }
            // Make sure resolution actually exercises both palettes.
            if scheme == .light {
                XCTAssertGreaterThan(luminance(Theme.bg0), luminance(Theme.fg))
            } else {
                XCTAssertLessThan(luminance(Theme.bg0), luminance(Theme.fg))
            }
            for (label, foreground, background) in pairs {
                let fg = luminance(foreground)
                let bg = luminance(background)
                let contrast = (max(fg, bg) + 0.05) / (min(fg, bg) + 0.05)
                XCTAssertGreaterThanOrEqual(contrast, 4.5, "\(scheme): \(label)")
            }
        }
    }

    func testWindowToolbarAlignsWithTheSplitAndKeepsBothTogglesReachable() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let store = makeStore(api, frames: LifecycleFrames())
        let title = String(repeating: "这是一段需要截断的会话标题 ", count: 10)
        var toolbarHeight: CGFloat = 0
        var sidebarClicks = 0
        var inspectorClicks = 0

        func layout(sidebarColumnWidth: CGFloat) -> some View {
            VStack(spacing: 0) {
                WindowToolbar(isFullScreen: false, sidebarColumnWidth: sidebarColumnWidth, onToggleSidebar: { sidebarClicks += 1 }) {
                    SessionToolbarItems(
                        store: store, sessionTitle: title, workspaceName: "Playground", archived: false,
                        viewMode: .constant(.chat), lastExecutionMode: .trace, onReviewRequests: {},
                    )
                    WorkspaceInspectorButton(isOpen: false, changeCount: 0) { inspectorClicks += 1 }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { toolbarHeight = $0 }

                HStack(spacing: 0) {
                    if sidebarColumnWidth > 0 {
                        Theme.panelSurface.frame(width: sidebarColumnWidth)
                    }
                    Theme.bg0
                }
            }
            .ignoresSafeArea(.container, edges: .top)
        }

        _ = NSApplication.shared
        let size = CGSize(width: 780, height: 100)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: true,
        )
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.alphaValue = 0
        defer { window.close() }
        let host = NSHostingView(rootView: layout(sidebarColumnWidth: Theme.sidebarWidth + 1))
        window.contentView = host
        window.orderBack(nil)
        let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
        let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        var expandedHeight: CGFloat?

        for sidebarColumnWidth in [Theme.sidebarWidth + 1, Theme.sidebarMinWidth + 1, 0] {
            host.rootView = layout(sidebarColumnWidth: sidebarColumnWidth)
            host.layoutSubtreeIfNeeded()
            let center = close.convert(CGPoint(x: close.bounds.midX, y: close.bounds.midY), to: nil)
            let closeY = host.convert(center, from: nil).y
            let nativeCenterY = host.isFlipped ? closeY - host.bounds.minY : host.bounds.maxY - closeY
            let nativeTrailing = host.convert(zoom.convert(zoom.bounds, to: nil), from: nil).maxX
            let left = (nativeTrailing + 8) ..< (nativeTrailing + 40)
            let right = (size.width - 40) ..< (size.width - 8)
            let contentLeading = max(sidebarColumnWidth, left.upperBound)
            try await waitFor {
                host.layoutSubtreeIfNeeded()
                guard toolbarHeight > 2, let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let glyphY: (Range<CGFloat>) -> CGFloat? = { columns in
                    self.toolbarGlyphY(
                        in: bitmap, size: size, columns: columns, backgroundX: nativeTrailing + 3, height: toolbarHeight,
                    )
                }
                let togglesAligned = [left, right].allSatisfy { columns in
                    guard let y = glyphY(columns) else { return false }
                    return abs(y - nativeCenterY) <= 1.5
                }
                // The title starts over the conversation, and the unused sidebar rail stays clear.
                return togglesAligned && glyphY((contentLeading + 12) ..< (contentLeading + 36)) != nil
                    && glyphY(left.upperBound ..< contentLeading) == nil
            }
            if let expandedHeight {
                XCTAssertEqual(toolbarHeight, expandedHeight, accuracy: 0.5)
            } else {
                expandedHeight = toolbarHeight
                XCTAssertLessThan(toolbarHeight, 52)
            }
            for columns in [left, right] {
                let x = (columns.lowerBound + columns.upperBound) / 2
                try click(host.convert(CGPoint(x: x, y: closeY), to: nil), in: window)
            }
        }
        XCTAssertEqual(sidebarClicks, 3)
        XCTAssertEqual(inspectorClicks, 3)
    }

    /// Sample the rendered glyph rather than the layout frame: an offset could move one without the other.
    private func toolbarGlyphY(
        in bitmap: NSBitmapImageRep, size: CGSize, columns: Range<CGFloat>, backgroundX: CGFloat, height: CGFloat,
    ) -> CGFloat? {
        let scaleX = CGFloat(bitmap.pixelsWide) / size.width
        let scaleY = CGFloat(bitmap.pixelsHigh) / size.height
        let pixels = Int(columns.lowerBound * scaleX) ..< Int(columns.upperBound * scaleX)
        let rows = (0 ..< Int((height - 2) * scaleY)).filter { y in
            guard let background = bitmap.colorAt(x: Int(backgroundX * scaleX), y: y)?.usingColorSpace(.deviceRGB) else { return false }
            return pixels.contains { x in
                guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                return abs(pixel.redComponent - background.redComponent)
                    + abs(pixel.greenComponent - background.greenComponent)
                    + abs(pixel.blueComponent - background.blueComponent) > 0.25
            }
        }
        guard let first = rows.first, let last = rows.last else { return nil }
        return CGFloat(first + last + 1) / (2 * scaleY)
    }

    func testSidebarMoreGlyphIsOnlyVisibleForTheActiveRowAtRest() throws {
        let summary = try LoomJSON.decoder.decode(SessionSummary.self, from: Data(#"{"id":"s","title":"Session"}"#.utf8))
        let active = SessionRow(session: summary, isActive: true, onArchive: {}, onDelete: {}, onToggleMark: {}, onSelect: {})
        let inactive = SessionRow(session: summary, isActive: false, onArchive: {}, onDelete: {}, onToggleMark: {}, onSelect: {})
        XCTAssertTrue(try sidebarActionsAreDrawn(in: active))
        XCTAssertFalse(try sidebarActionsAreDrawn(in: inactive))
    }

    func testSidebarWorkspaceActionsAreHiddenAtRest() throws {
        // An empty, collapsed registered workspace has both actions but no badge.
        let group = WorkspaceGroup(
            name: "Workspace", sessions: [], selection: .constant(nil), isCollapsed: true, isCurrentWorkspace: false,
            onToggle: {}, onNewSession: {}, onDeleteWorkspace: {}, onArchiveSession: { _ in },
            onDeleteSession: { _ in }, marked: [], onToggleMark: { _ in }, onMarkAll: { _ in }, onClearMarks: {},
        )
        XCTAssertFalse(try sidebarActionsAreDrawn(in: group))
    }

    /// Render the real native Menu, not just its SwiftUI label or visibility flag.
    private func sidebarActionsAreDrawn(in row: some View) throws -> Bool {
        _ = NSApplication.shared
        let size = CGSize(width: 244, height: 36)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless], backing: .buffered, defer: true,
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hosting = NSHostingView(rootView: row.frame(width: size.width, height: size.height).background(Theme.bg1))
        window.contentView = hosting
        window.alphaValue = 0
        window.orderBack(nil)
        hosting.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)

        let scaleX = CGFloat(bitmap.pixelsWide) / size.width
        let scaleY = CGFloat(bitmap.pixelsHigh) / size.height
        let centerY = bitmap.pixelsHigh / 2
        // One or two controls sit in the trailing rail; the matching center
        // pixel on each scanline is undisturbed by short titles or hover fills.
        for y in centerY - Int(8 * scaleY) ..< centerY + Int(8 * scaleY) {
            let background = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: y)?.usingColorSpace(.deviceRGB))
            for x in Int((size.width - 70) * scaleX) ..< Int((size.width - 7) * scaleX) {
                guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if abs(pixel.redComponent - background.redComponent)
                    + abs(pixel.greenComponent - background.greenComponent)
                    + abs(pixel.blueComponent - background.blueComponent) > 0.25
                {
                    return true
                }
            }
        }
        return false
    }

    /// Host the production chat without launching the Loom application.
    private func hostChat(
        _ store: SessionStore, layoutObserver: TurnChangeLayoutObserver? = nil, progressObserver: ProgressLayoutObserver? = nil,
    ) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 600),
            styleMask: [.borderless], backing: .buffered, defer: true,
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ChatView(
            store: store, viewMode: .constant(.chat),
        ).environment(\.turnChangeLayoutObserver, layoutObserver)
            .environment(\.progressLayoutObserver, progressObserver))
        // Order the window for native layout without showing it or taking focus.
        window.alphaValue = 0
        window.orderBack(nil)
        return window
    }

    private func transcriptScrollView(in window: NSWindow) -> NSScrollView? {
        func descendants(of view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView {
                return [scroll]
            }
            return view.subviews.flatMap(descendants)
        }
        guard let content = window.contentView else { return nil }
        content.layoutSubtreeIfNeeded()
        // The composer also contains a scroll view, but is much shorter.
        return descendants(of: content).max { $0.bounds.height < $1.bounds.height }
    }

    private func isRequestVisible(_ id: String, in scroll: NSScrollView) -> Bool {
        let identifier = NSUserInterfaceItemIdentifier(id)
        func marker(in view: NSView) -> NSView? {
            if view.identifier == identifier {
                return view
            }
            for subview in view.subviews {
                if let found = marker(in: subview) {
                    return found
                }
            }
            return nil
        }
        guard let document = scroll.documentView, let target = marker(in: document), !target.bounds.isEmpty
        else { return false }
        let card = document.convert(target.bounds, from: target)
        return scroll.documentVisibleRect.insetBy(dx: -1, dy: -1).contains(card)
    }

    private func transcriptBottomGap(_ scroll: NSScrollView) -> CGFloat {
        guard let document = scroll.documentView else { return .infinity }
        let visible = scroll.documentVisibleRect
        return document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
    }

    private func scrollTranscript(_ scroll: NSScrollView, toBottomGap gap: CGFloat) {
        guard let document = scroll.documentView else { return }
        let origin = document.isFlipped
            ? document.bounds.maxY - scroll.contentView.bounds.height - gap : document.bounds.minY + gap
        scroll.contentView.scroll(to: NSPoint(x: 0, y: origin))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func approvalScrollHistory(rowCount: Int = 60) -> String {
        (0 ..< rowCount).map { index in
            #"{"id":"later-\#(index)","role":"system","status":"final","parts":[{"kind":"text","text":"Later transcript row"}]}"#
        }.joined(separator: ",")
    }

    private func chatSnapshotForApprovalScroll(rowCount: Int = 60) -> Data {
        Data(#"""
        {"state":"running","session_id":"s","run_id":"r","model_name":"test","turn_count":1,"event_seq":1,
        "messages":[{"id":"tools","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[
        {"kind":"tool_call","tool_call":{"id":"c","name":"run_cmd"}}]},\#(approvalScrollHistory(rowCount: rowCount))]}
        """#.utf8)
    }

    private var completedChatClosure: String {
        #"{"run_id":"r","outcome":"succeeded","final_answer_message_ids":["final"],"duration_ms":126000}"#
    }

    private func completedChatSnapshot(sequence: UInt64) -> Data {
        Data(#"""
        {"state":"idle","session_id":"s","model_name":"test","turn_count":1,"event_seq":\#(sequence),
        "messages":[{"id":"tools","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[
          {"kind":"tool_call","tool_call":{"id":"c","name":"run_cmd"}},
          {"kind":"tool_result","tool_result":{"call_id":"c","status":"error","error":{"code":"permission_denied","message":"Approval denied"}}}]},\#(approvalScrollHistory()),
          {"id":"final","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"Done"}]}],
        "turn_closures":[\#(completedChatClosure)]}
        """#.utf8)
    }

    private func chatApprovalEvent(_ sequence: UInt64, id: String, callId: String) -> SSEFrame {
        event(sequence, "approval.requested", #"""
        {"approval_id":"\#(id)","call_id":"\#(callId)","tool_name":"run_cmd","risk":2,"description":"review","args_hash":"hash"}
        """#, runId: "r")
    }

    private func chatApprovalVerdict(_ sequence: UInt64, id: String, callId: String) -> SSEFrame {
        event(sequence, "approval.resolved", #"""
        {"approval_id":"\#(id)","call_id":"\#(callId)","decision":"deny","reviewer":"human"}
        """#, runId: "r")
    }

    private func click(_ point: NSPoint, in window: NSWindow) throws {
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0,
            ))
            window.sendEvent(event)
        }
    }

    private func chatReadingHistory(_ store: SessionStore, in window: NSWindow, frames: LifecycleFrames) async throws -> NSScrollView {
        try await waitFor {
            guard frames.attachments == [1], let scroll = self.transcriptScrollView(in: window),
                  let document = scroll.documentView else { return false }
            return document.bounds.height > scroll.documentVisibleRect.height + 420
        }
        let scroll = try XCTUnwrap(transcriptScrollView(in: window))
        scrollTranscript(scroll, toBottomGap: 400)
        try await waitFor { !store.processState.followingBottom && abs(self.transcriptBottomGap(scroll) - 400) < 2 }
        return scroll
    }

    func testChatShowsProgressShortcutOnlyWhenInlineProcessIsOffscreen() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: Data(#"""
        {"state":"running","session_id":"s","run_id":"r","model_name":"test","turn_count":2,"event_seq":1,
         "messages":[\#(approvalScrollHistory(rowCount: 26)),
         {"id":"prompt","role":"user","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"Latest prompt"}]}]}
        """#.utf8))
        var regions: [ProgressLayoutObserver.Region: CGRect] = [:]
        let window = hostChat(store, progressObserver: ProgressLayoutObserver { regions[$0] = $1 })
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        store.start()
        try await waitFor { frames.attachments == [1] && store.currentProcessID != nil }
        let id = try XCTUnwrap(store.currentProcessID)
        let scroll = try XCTUnwrap(transcriptScrollView(in: window))
        func windowPoint(_ frame: CGRect) -> NSPoint {
            host.convert(NSPoint(x: frame.midX, y: host.isFlipped ? frame.midY : host.bounds.maxY - frame.midY), to: nil)
        }
        func showsInlineProgress() -> Bool {
            guard let frame = regions[.process(id)], !frame.isNull, let document = scroll.documentView else { return false }
            return scroll.documentVisibleRect.contains(document.convert(windowPoint(frame), from: nil))
        }
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            guard let document = scroll.documentView, document.bounds.height > scroll.documentVisibleRect.height + 350
            else { return false }
            if self.transcriptBottomGap(scroll) > 2 {
                self.scrollTranscript(scroll, toBottomGap: 0)
                return false
            }
            return showsInlineProgress() && (regions[.shortcut] ?? .null).isNull
        }

        scrollTranscript(scroll, toBottomGap: 360)
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            return !store.processState.followingBottom && !showsInlineProgress() && !(regions[.shortcut] ?? .null).isNull
        }
        let shortcut = try XCTUnwrap(regions[.shortcut])
        try click(windowPoint(shortcut), in: window)
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            return showsInlineProgress() && (regions[.shortcut] ?? .null).isNull
        }
        XCTAssertFalse(store.showsLiveProcess, "locating progress must not expand it")

        // A long current answer puts its header offscreen above the live tail.
        // The same shortcut must jump up to the header, not down to the tail.
        let shortHeight = try XCTUnwrap(scroll.documentView).bounds.height
        frames.yield(event(2, "model.request_started", #"{"request_id":"live"}"#, runId: "r"))
        let reply = String(repeating: #"A paragraph in the live answer.\n\n"#, count: 54)
        frames.yield(event(3, "model.text_delta", #"{"request_id":"live","delta":"\#(reply)"}"#, runId: "r"))
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            guard let document = scroll.documentView, document.bounds.height > shortHeight + scroll.documentVisibleRect.height
            else { return false }
            if self.transcriptBottomGap(scroll) > 2 {
                self.scrollTranscript(scroll, toBottomGap: 0)
                return false
            }
            return !showsInlineProgress() && !(regions[.shortcut] ?? .null).isNull
        }
        try click(windowPoint(XCTUnwrap(regions[.shortcut])), in: window)
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            return showsInlineProgress() && (regions[.shortcut] ?? .null).isNull && !store.processState.followingBottom
        }
        XCTAssertGreaterThan(transcriptBottomGap(scroll), 100)
        XCTAssertFalse(store.showsLiveProcess)
    }

    func testChatProgressShortcutLocatesRunningToolRatherThanTheProcessHeading() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: Data(#"""
        {"state":"running","session_id":"s","run_id":"r","model_name":"test","turn_count":2,"event_seq":1,
         "messages":[\#(approvalScrollHistory(rowCount: 26)),
         {"id":"prompt","role":"user","metadata":{"run_id":"r"},"parts":[{"kind":"text","text":"Latest prompt"}]}]}
        """#.utf8))
        var regions: [ProgressLayoutObserver.Region: CGRect] = [:]
        let window = hostChat(store, progressObserver: ProgressLayoutObserver { regions[$0] = $1 })
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        store.start()
        try await waitFor { frames.attachments == [1] && store.currentProcessID != nil }
        let heading = try ProgressLayoutObserver.Region.process(XCTUnwrap(store.currentProcessID))
        let tool = ProgressLayoutObserver.Region.liveTool("worker")
        let scroll = try XCTUnwrap(transcriptScrollView(in: window))
        func windowPoint(_ frame: CGRect) -> NSPoint {
            host.convert(NSPoint(x: frame.midX, y: host.isFlipped ? frame.midY : host.bounds.maxY - frame.midY), to: nil)
        }
        func showsInline(_ region: ProgressLayoutObserver.Region) -> Bool {
            guard let frame = regions[region], !frame.isNull, let document = scroll.documentView else { return false }
            return scroll.documentVisibleRect.contains(document.convert(windowPoint(frame), from: nil))
        }
        func hasShortcut() -> Bool {
            !(regions[.shortcut] ?? .null).isNull
        }

        frames.yield(connected)
        let reply = String(repeating: #"A paragraph before the running tool.\n\n"#, count: 54)
        frames.yield(event(2, "model.response_completed", #"""
        {"request_id":"live","has_tool_calls":true,"text":"\#(reply)"}
        """#, runId: "r"))
        frames.yield(event(3, "tool.activity", #"{"call_id":"worker","tool_name":"run_cmd","running":true}"#, runId: "r"))
        try await waitFor { store.draft?.toolModels["worker"]?.status == .running }
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            guard let document = scroll.documentView,
                  document.bounds.height > scroll.documentVisibleRect.height + 900 else { return false }
            if self.transcriptBottomGap(scroll) > 2 {
                self.scrollTranscript(scroll, toBottomGap: 0)
                return false
            }
            return !showsInline(heading) && hasShortcut()
        }
        XCTAssertFalse(store.showsLiveProcess)
        XCTAssertFalse(showsInline(tool))
        try click(windowPoint(XCTUnwrap(regions[.shortcut])), in: window)
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            return store.showsLiveProcess && showsInline(tool) && !showsInline(heading) && !hasShortcut()
        }

        // An on-screen heading is not a substitute for the offscreen tool.
        let document = try XCTUnwrap(scroll.documentView)
        let point = try document.convert(windowPoint(XCTUnwrap(regions[heading])), from: nil)
        let distanceToBottom = document.isFlipped ? document.bounds.maxY - point.y : point.y - document.bounds.minY
        scrollTranscript(scroll, toBottomGap: distanceToBottom - scroll.documentVisibleRect.height / 2)
        try await waitFor { showsInline(heading) && !showsInline(tool) && hasShortcut() }
        try click(windowPoint(XCTUnwrap(regions[.shortcut])), in: window)
        try await waitFor { showsInline(tool) && !showsInline(heading) && !hasShortcut() }

        frames.yield(event(4, "tool.completed", #"{"call_id":"worker","tool_name":"run_cmd","status":"success"}"#, runId: "r"))
        try await waitFor {
            store.draft?.toolModels["worker"]?.status == .success && !showsInline(heading) && hasShortcut()
        }
        try click(windowPoint(XCTUnwrap(regions[.shortcut])), in: window)
        try await waitFor { showsInline(heading) && !hasShortcut() }
    }

    func testChatDockPrioritizesOffscreenApprovalThenQuestionAndKeepsLatestSeparate() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: chatSnapshotForApprovalScroll(rowCount: 28))
        var regions: [ProgressLayoutObserver.Region: CGRect] = [:]
        let window = hostChat(store, progressObserver: ProgressLayoutObserver { regions[$0] = $1 })
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        store.start()
        let scroll = try await chatReadingHistory(store, in: window, frames: frames)
        func clickShortcut(_ region: ProgressLayoutObserver.Region) throws {
            let frame = try XCTUnwrap(regions[region])
            XCTAssertFalse(frame.isNull)
            let point = NSPoint(x: frame.midX, y: host.isFlipped ? frame.midY : host.bounds.maxY - frame.midY)
            try click(host.convert(point, to: nil), in: window)
        }
        func shows(_ region: ProgressLayoutObserver.Region) -> Bool {
            !(regions[region] ?? .null).isNull
        }

        frames.yield(connected)
        frames.yield(event(2, "question.asked", #"{"question_id":"q","text":"Which approach?","options":[{"label":"A"}]}"#, runId: "r"))
        frames.yield(chatApprovalEvent(3, id: "review", callId: "c"))
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            return store.pendingRequestCount == 2 && shows(.requestShortcut) && shows(.latestShortcut) && !shows(.shortcut)
        }
        XCTAssertFalse(store.processState.followingBottom)
        XCTAssertFalse(isRequestVisible("approval-review", in: scroll))
        try clickShortcut(.requestShortcut)
        try await waitFor { self.isRequestVisible("approval-review", in: scroll) }
        XCTAssertFalse(store.showsLiveProcess)
        XCTAssertEqual(store.pendingRequestCount, 2)

        // With the approval visible, the other offscreen request is reachable.
        try await waitFor { shows(.requestShortcut) && shows(.latestShortcut) }
        try clickShortcut(.latestShortcut)
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            return self.transcriptBottomGap(scroll) <= 1 && !self.isRequestVisible("approval-review", in: scroll)
                && shows(.requestShortcut) && !shows(.latestShortcut) && !shows(.shortcut)
        }

        // If the only remaining request is already inline, neither a request
        // button nor a redundant "waiting for answer" progress button appears.
        frames.yield(chatApprovalVerdict(4, id: "review", callId: "c"))
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            return store.pendingApprovals.isEmpty && !shows(.requestShortcut) && !shows(.shortcut)
        }
        scrollTranscript(scroll, toBottomGap: 600)
        try await waitFor { shows(.requestShortcut) && !shows(.shortcut) }
        try clickShortcut(.requestShortcut)
        try await waitFor { self.isRequestVisible("question-q", in: scroll) && !shows(.requestShortcut) }
        XCTAssertEqual(store.pendingQuestions.map(\.id), ["q"])
        XCTAssertFalse(store.showsLiveProcess)
    }

    func testChatSendingFollowUpResumesFollowingBeforeTheTurnStarts() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: Data(#"""
        {"state":"idle","session_id":"s","model_name":"test","turn_count":1,"event_seq":1,
        "messages":[\#(approvalScrollHistory(rowCount: 28))]}
        """#.utf8))
        let promptPath = "/v1/sessions/s/prompts"
        LifecycleURLProtocol.holdPost(to: promptPath)
        let window = hostChat(store)
        defer { window.close() }
        store.start()
        let scroll = try await chatReadingHistory(store, in: window, frames: frames)

        store.composerDraft = "Follow-up"
        let submission = try XCTUnwrap(store.sendComposerDraft())
        try await waitFor {
            window.contentView?.layoutSubtreeIfNeeded()
            return LifecycleURLProtocol.commands.contains("POST \(promptPath)")
                && store.processState.followingBottom && self.transcriptBottomGap(scroll) < 8
        }
        XCTAssertTrue(store.sendingPrompt, "following should not wait for the POST or the SSE event")

        LifecycleURLProtocol.replyToPost(to: promptPath, status: 202, json: #"{"turn":2}"#)
        await submission.value
        frames.yield(event(2, "turn.started", #"{"prompt":"Follow-up","turn_index":2}"#))
        try await waitFor {
            window.contentView?.layoutSubtreeIfNeeded()
            return store.projectedRows.suffix(2).first?.id == "local-2"
                && store.projectedRows.last?.id == store.currentProcessID && store.processState.followingBottom
                && self.transcriptBottomGap(scroll) < 8
        }
        let document = try XCTUnwrap(scroll.documentView)
        let previousHeight = document.bounds.height
        frames.yield(event(3, "model.request_started", #"{"request_id":"req"}"#, runId: "next"))
        let reply = String(repeating: #"\n\nA new paragraph of the answer."#, count: 24)
        frames.yield(event(4, "model.text_delta", #"{"request_id":"req","delta":"\#(reply)"}"#, runId: "next"))
        try await waitFor {
            window.contentView?.layoutSubtreeIfNeeded()
            return document.bounds.height > previousHeight + 300
                && store.processState.followingBottom && self.transcriptBottomGap(scroll) < 8
        }
    }

    func testChatQueuingFollowUpResumesFollowingButDeliveryRespectsLaterManualScroll() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: chatSnapshotForApprovalScroll(rowCount: 28))
        LifecycleURLProtocol.respond(to: "/v1/sessions/s/prompts", status: 202, json: #"{"steered":true,"queue_len":1}"#)
        let window = hostChat(store)
        defer { window.close() }
        store.start()
        let scroll = try await chatReadingHistory(store, in: window, frames: frames)

        store.composerDraft = "Queued follow-up"
        let submission = try XCTUnwrap(store.sendComposerDraft())
        await submission.value
        frames.yield(event(2, "steer.queued", #"{"text":"Queued follow-up","queue_len":1}"#, runId: "r"))
        try await waitFor {
            window.contentView?.layoutSubtreeIfNeeded()
            return store.pendingPrompts.count == 1 && store.processState.followingBottom && self.transcriptBottomGap(scroll) < 8
        }

        scrollTranscript(scroll, toBottomGap: 400)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        try await waitFor { !store.processState.followingBottom && abs(self.transcriptBottomGap(scroll) - 400) < 2 }
        let document = try XCTUnwrap(scroll.documentView)
        let previousHeight = document.bounds.height
        frames.yield(event(3, "steer.injected", #"{"text":"Queued follow-up","message_id":"follow-up"}"#, runId: "r"))
        try await waitFor {
            window.contentView?.layoutSubtreeIfNeeded()
            return store.projectedRows.last?.id == "follow-up" && document.bounds.height > previousHeight
        }
        XCTAssertTrue(store.pendingPrompts.isEmpty)
        XCTAssertGreaterThan(transcriptBottomGap(scroll), 200)
        XCTAssertFalse(store.processState.followingBottom)
    }

    func testChatTurnIndexJumpsToAnUnrenderedPromptAndResumesFollowingAtTheTail() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: Data(#"""
        {"state":"running","session_id":"s","run_id":"r","model_name":"test","turn_count":3,"event_seq":1,
        "messages":[{"id":"first","role":"user","parts":[{"kind":"text","text":"First prompt"}]},
          \#(approvalScrollHistory(rowCount: 160)),
          {"id":"middle","role":"user","parts":[{"kind":"text","text":"Middle prompt"}]},
          {"id":"last","role":"user","parts":[{"kind":"text","text":"Latest prompt"}]}]}
        """#.utf8))
        let window = hostChat(store)
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        store.start()
        try await waitFor { store.transcript.turnIndex.count == 3 && frames.attachments == [1] }
        let transcript = try XCTUnwrap(transcriptScrollView(in: window))
        func selectTurn(offset: CGFloat) throws {
            let y = transcript.bounds.midY + (transcript.isFlipped ? offset : -offset)
            try click(transcript.convert(NSPoint(x: 10, y: y), to: nil), in: window)
        }
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            guard transcript.documentView != nil else { return false }
            if self.transcriptBottomGap(transcript) > 2 {
                self.scrollTranscript(transcript, toBottomGap: 0)
                return false
            }
            return store.processState.followingBottom
        }
        let initialHeight = try XCTUnwrap(transcript.documentView).bounds.height

        // Three marks, centered vertically. The newest-first render window
        // does not yet contain the first prompt.
        try selectTurn(offset: -13)
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            return !store.processState.followingBottom && self.transcriptBottomGap(transcript) > initialHeight
        }
        try await Task.sleep(for: .milliseconds(400))
        let document = try XCTUnwrap(transcript.documentView)
        func topGap() -> CGFloat {
            let visible = transcript.documentVisibleRect
            return document.isFlipped ? visible.minY - document.bounds.minY : document.bounds.maxY - visible.maxY
        }
        let readingOffset = topGap()
        XCTAssertLessThan(readingOffset, 56)

        let historyHeight = document.bounds.height
        frames.yield(event(2, "model.request_started", #"{"request_id":"live"}"#, runId: "r"))
        // The rail jumps to the start of a turn. Only a turn that fits in the
        // viewport also lands at the tail; keep the first streaming chunk short.
        let reply = String(repeating: "Streaming answer ", count: 12)
        frames.yield(event(3, "model.text_delta", #"{"request_id":"live","delta":"\#(reply)"}"#, runId: "r"))
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            return document.bounds.height > historyHeight
        }
        XCTAssertEqual(topGap(), readingOffset, accuracy: 2)
        XCTAssertFalse(store.processState.followingBottom)

        try selectTurn(offset: 13)
        try await waitFor { store.processState.followingBottom && self.transcriptBottomGap(transcript) < 20 }

        // Following is a live behavior, not just a flag set by the jump.
        let shortTurnHeight = document.bounds.height
        let continuation = String(repeating: #"\n\nAnother paragraph."#, count: 24)
        frames.yield(event(4, "model.text_delta", #"{"request_id":"live","delta":"\#(continuation)"}"#, runId: "r"))
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            return document.bounds.height > shortTurnHeight + transcript.documentVisibleRect.height
                && store.processState.followingBottom && self.transcriptBottomGap(transcript) < 20
        }

        // Once the answer is taller than the viewport, the same mark should
        // still reveal its prompt rather than skipping straight to the tail.
        try selectTurn(offset: 13)
        try await waitFor { !store.processState.followingBottom && self.transcriptBottomGap(transcript) > 20 }
    }

    func testChatClickTurnChangeRevealsDiffWithoutScrollingPastItsStart() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: Data(#"""
        {"state":"idle","session_id":"s","model_name":"test","turn_count":1,"event_seq":1,
        "messages":[\#(approvalScrollHistory(rowCount: 16)),
          {"id":"answer","role":"assistant","status":"final","metadata":{"run_id":"r"},
           "parts":[{"kind":"text","text":"Done"}]}],
        "turn_summaries":[{"run_id":"r","turn":1,"changes":[{"path":"large.txt","created":true,"edits":2}]}]}
        """#.utf8))
        let lines = (1 ... 110).map { "+diff line \($0)" }.joined(separator: #"\n"#)
        LifecycleURLProtocol.respond(to: "/v1/sessions/s/runs/r/changes", status: 200, json: #"""
        {"run_id":"r","entries":[{"path":"large.txt","before_size":0,"after_size":1540,"added":110,"removed":0,
        "diff":"@@ -0,0 +1,110 @@\n\#(lines)"}]}
        """#)
        var regions: [TurnChangeRegion: CGRect] = [:]
        let window = hostChat(store, layoutObserver: TurnChangeLayoutObserver { regions[$0] = $1 })
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        store.start()
        try await waitFor { store.projectedRows.last?.id == "tsm-r" }
        let scroll = try XCTUnwrap(transcriptScrollView(in: window))
        let document = try XCTUnwrap(scroll.documentView)
        func viewPoint(_ point: CGPoint) -> NSPoint {
            host.convert(NSPoint(x: point.x, y: host.isFlipped ? point.y : host.bounds.maxY - point.y), to: nil)
        }
        func clickRegion(_ region: TurnChangeRegion) throws {
            let frame = try XCTUnwrap(regions[region])
            try click(viewPoint(CGPoint(x: frame.midX, y: frame.midY)), in: window)
        }

        scrollTranscript(scroll, toBottomGap: 0)
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            guard let summary = regions[.summary("r")] else { return false }
            let center = document.convert(viewPoint(CGPoint(x: summary.midX, y: summary.midY)), from: nil)
            return scroll.documentVisibleRect.contains(center)
        }
        try clickRegion(.summary("r"))
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            return LifecycleURLProtocol.commands.contains("GET /v1/sessions/s/runs/r/changes") && regions[.file("large.txt")] != nil
        }
        let file = try XCTUnwrap(regions[.file("large.txt")])
        let center = document.convert(viewPoint(CGPoint(x: file.midX, y: file.midY)), from: nil)
        let distance = document.isFlipped ? document.bounds.maxY - center.y : center.y - document.bounds.minY
        // Put the file button just above the fade with its lower edge inside it.
        scrollTranscript(scroll, toBottomGap: distance - 38)
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            guard let positioned = regions[.file("large.txt")] else { return false }
            let actual = document.convert(viewPoint(CGPoint(x: positioned.midX, y: positioned.midY)), from: nil)
            return !store.processState.followingBottom && abs(actual.y - center.y) < 2
                && scroll.documentVisibleRect.insetBy(dx: 0, dy: 28).contains(actual)
        }
        try clickRegion(.file("large.txt"))
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            guard let diff = regions[.preview("large.txt")], diff.height > scroll.bounds.height else { return false }
            let start = document.convert(viewPoint(CGPoint(x: diff.midX, y: diff.minY + 8)), from: nil)
            return scroll.documentVisibleRect.insetBy(dx: 0, dy: 28).contains(start)
        }
    }

    private func followEarlierApproval(_ store: SessionStore, frames: LifecycleFrames, window: NSWindow) async throws {
        try await waitFor {
            guard let scroll = self.transcriptScrollView(in: window),
                  let document = scroll.documentView, document.bounds.height > scroll.bounds.height + 500
            else { return false }
            // Start at the tail, regardless of initial AppKit layout in XCTest.
            if self.transcriptBottomGap(scroll) > 8 {
                self.scrollTranscript(scroll, toBottomGap: 0)
                return false
            }
            return store.processState.followingBottom && frames.attachments.count == 1
        }

        frames.yield(chatApprovalEvent(2, id: "review", callId: "c"))
        try await waitFor { store.transcript.pendingApprovalRows["review"] == "tools" }
        // The card belongs to the first row, above 60 follow-on rows. A
        // plain snap to the transcript's bottom leaves it entirely offscreen.
        try await waitFor {
            guard let scroll = self.transcriptScrollView(in: window) else { return false }
            return self.isRequestVisible("approval-review", in: scroll) && self.transcriptBottomGap(scroll) > 8
        }
        XCTAssertTrue(store.processState.followingBottom)
    }

    func testChatAutomaticallyRevealsEarlierApprovalThenReturnsToLatest() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: chatSnapshotForApprovalScroll())
        let window = hostChat(store)
        defer { window.close() }
        store.start()
        try await followEarlierApproval(store, frames: frames, window: window)

        LifecycleURLProtocol.respond(body: completedChatSnapshot(sequence: 4))
        frames.yield(chatApprovalVerdict(3, id: "review", callId: "c"))
        frames.yield(event(4, "turn.finished", #"{"closure":\#(completedChatClosure)}"#, runId: "r"))
        try await waitFor {
            guard let scroll = self.transcriptScrollView(in: window) else { return false }
            return store.transcript.processSummaries["r"] != nil && self.transcriptBottomGap(scroll) <= 1
        }
        XCTAssertTrue(store.pendingApprovals.isEmpty)
        XCTAssertEqual(store.transcript.processSummaries["r"]?.durationMs, 126_000)
        XCTAssertEqual(store.transcript.processSummaries["r"]?.firstIssue?.id, "c")
        XCTAssertEqual(store.projectedRows.first, .process(.init(id: "process-r", runId: "r", expanded: false)))
        XCTAssertFalse(store.projectedRows.contains { $0.id == "tools" })
        XCTAssertEqual(store.projectedRows.last?.id, "final")

        // The programmatic follow ends when the tail is reached. A regular
        // scroll back into history must not be treated as following approvals.
        let scroll = try XCTUnwrap(transcriptScrollView(in: window))
        scrollTranscript(scroll, toBottomGap: 400)
        try await waitFor { !store.processState.followingBottom }
    }

    func testChatCancelsApprovalFollowingOnUserScroll() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: chatSnapshotForApprovalScroll())
        let window = hostChat(store)
        defer { window.close() }
        store.start()
        try await followEarlierApproval(store, frames: frames, window: window)

        // Programmatic scrolling produces the offset; this notification is
        // what distinguishes a user's scroll from a layout-driven move.
        let scroll = try XCTUnwrap(transcriptScrollView(in: window))
        scrollTranscript(scroll, toBottomGap: 400)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        try await waitFor { !store.processState.followingBottom && abs(self.transcriptBottomGap(scroll) - 400) < 2 }

        // The next approval has no saved tool row yet. Its fallback card
        // extends the tail, but neither that resize nor resolving the first
        // approval should bring the reader back to the bottom.
        frames.yield(chatApprovalEvent(3, id: "next-review", callId: "next"))
        try await waitFor { store.unmatchedApprovalTools.first?.callId == "next" }
        frames.yield(chatApprovalVerdict(4, id: "review", callId: "c"))
        try await waitFor { store.pendingApprovals.map(\.approvalId) == ["next-review"] }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertGreaterThanOrEqual(transcriptBottomGap(scroll), 398)
        XCTAssertFalse(store.processState.followingBottom)
    }

    func testChatKeepsHistoryPositionWhenAnApprovalArrives() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        // Fit inside the first rendered page to isolate approval reflow from
        // progressive history backfill, which other tests exercise.
        LifecycleURLProtocol.respond(body: chatSnapshotForApprovalScroll(rowCount: 28))
        let window = hostChat(store)
        defer { window.close() }
        store.start()
        try await waitFor {
            guard frames.attachments.count == 1, let scroll = self.transcriptScrollView(in: window),
                  let document = scroll.documentView, document.bounds.height > scroll.bounds.height + 500
            else { return false }
            if self.transcriptBottomGap(scroll) > 2 {
                self.scrollTranscript(scroll, toBottomGap: 0)
                return false
            }
            return store.processState.followingBottom
        }
        let scroll = try XCTUnwrap(transcriptScrollView(in: window))
        scrollTranscript(scroll, toBottomGap: 400)
        // Observe the new reading position before delivering the approval event.
        try await waitFor { !store.processState.followingBottom && abs(self.transcriptBottomGap(scroll) - 400) < 2 }
        let document = try XCTUnwrap(scroll.documentView)
        let previousHeight = document.bounds.height
        // The suffix after the tool row is unchanged. Measure from the reading
        // edge, so a shorter viewport is not mistaken for a scroll.
        let readingPosition = transcriptBottomGap(scroll) + scroll.documentVisibleRect.height
        frames.yield(chatApprovalEvent(2, id: "review", callId: "c"))
        try await waitFor {
            window.contentView?.layoutSubtreeIfNeeded()
            return store.transcript.pendingApprovalRows["review"] == "tools" && document.bounds.height > previousHeight
        }
        // Allow the new layout and any programmatic scroll to settle.
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(transcriptBottomGap(scroll) + scroll.documentVisibleRect.height, readingPosition, accuracy: 2)
        XCTAssertFalse(store.processState.followingBottom)
    }

    func testSubmittingApprovalKeepsItsToolVisibleUntilTheVerdict() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        let snapshot = Data(#"""
        {"state":"awaiting_approval","session_id":"s","run_id":"r","model_name":"test","turn_count":1,"event_seq":1,
        "messages":[{"id":"tools","role":"assistant","status":"final","metadata":{"run_id":"r"},"parts":[
        {"kind":"tool_call","tool_call":{"id":"c","name":"run_cmd"}}]}],
        "pending_requests":[{"kind":"approval","id":"review","approval":
        {"approval_id":"review","call_id":"c","tool_name":"run_cmd","risk":2,"description":"review","args_hash":"hash"}}]}
        """#.utf8)
        LifecycleURLProtocol.respond(body: snapshot)
        let path = "/v1/sessions/s/approvals/review"
        LifecycleURLProtocol.holdPost(to: path)
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        let request = try XCTUnwrap(store.pendingApprovals.first)
        XCTAssertEqual(store.projectedRows.map(\.id), ["process-r", "tools"])
        XCTAssertTrue(store.unmatchedApprovalTools.isEmpty)

        let submission = Task { await store.resolveApproval(request, decision: .deny) }
        try await waitFor { LifecycleURLProtocol.commands.contains("POST \(path)") }
        await store.resolveApproval(request, decision: .allow)
        XCTAssertEqual(LifecycleURLProtocol.commands.filter { $0 == "POST \(path)" }.count, 1)
        await store.refresh()
        XCTAssertEqual(store.resolvingApprovalIds, ["review"])
        XCTAssertEqual(store.pendingApprovals, [request])
        XCTAssertEqual(store.projectedRows.map(\.id), ["process-r", "tools"])

        LifecycleURLProtocol.replyToPost(to: path, status: 409, json: #"{"error":{"code":"binding_mismatch","message":"Retry approval"}}"#)
        await submission.value
        XCTAssertTrue(store.resolvingApprovalIds.isEmpty)
        XCTAssertEqual(store.pendingApprovals, [request])
        XCTAssertTrue(store.lastError?.contains("Retry approval") == true)

        LifecycleURLProtocol.respond(to: path, status: 200, json: #"{"resolved":true}"#)
        await store.resolveApproval(request, decision: .deny)
        XCTAssertEqual(store.resolvingApprovalIds, ["review"])
        XCTAssertEqual(store.projectedRows.map(\.id), ["process-r", "tools"])
        frames.yield(event(2, "approval.resolved", #"{"approval_id":"review","call_id":"c","decision":"deny","reviewer":"human","actor":"loom-native"}"#, runId: "r"))
        try await waitFor { store.pendingApprovals.isEmpty }
        XCTAssertTrue(store.resolvingApprovalIds.isEmpty)
        XCTAssertEqual(store.state, .running)
        guard case let .message(row) = store.transcript.rows.first,
              case let .tool(tool) = row.items.first
        else { return XCTFail("missing tool row") }
        XCTAssertEqual(tool.approvals.results.first?.decision, "deny")
        XCTAssertEqual(tool.approvals.results.first?.actor, "loom-native")
    }

    func testQuestionSubmissionKeepsDraftAcrossFailureAndWaitsForCanonicalAnswer() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: Data(#"""
        {"state":"running","session_id":"s","model_name":"test","turn_count":1,"run_id":"r","event_seq":1,
        "pending_requests":[{"kind":"question","id":"q","question":{"id":"q","text":"Which approach?",
        "options":[{"label":"A"},{"label":"B"}]}}]}
        """#.utf8))
        let path = "/v1/sessions/s/questions/q"
        LifecycleURLProtocol.holdPost(to: path)
        store.start()
        try await waitFor { frames.attachments.count == 1 }
        let question = try XCTUnwrap(store.pendingQuestions.first)
        let draft = QuestionAnswerDraft(selected: ["A"], customText: "With tests")
        store.setQuestionDraft(draft, for: question)

        let submission = Task { await store.answerQuestion(question, selected: ["A"], customText: "With tests", skipped: false) }
        try await waitFor { LifecycleURLProtocol.commands.contains("POST \(path)") }
        await store.answerQuestion(question, selected: [], customText: nil, skipped: true)
        XCTAssertEqual(LifecycleURLProtocol.commands.filter { $0 == "POST \(path)" }.count, 1)
        await store.refresh()
        XCTAssertTrue(store.isAnsweringQuestion(question))
        XCTAssertEqual(store.pendingQuestions, [question])
        XCTAssertEqual(store.questionDrafts[question.id], draft)

        LifecycleURLProtocol.replyToPost(to: path, status: 503, json: #"{"error":{"code":"unavailable","message":"Please retry"}}"#)
        await submission.value
        XCTAssertFalse(store.isAnsweringQuestion(question))
        XCTAssertTrue(store.questionAnswerErrors[question.id]?.contains("Please retry") == true)
        XCTAssertEqual(store.questionDrafts[question.id], draft)
        XCTAssertEqual(store.pendingQuestions, [question])

        LifecycleURLProtocol.respond(to: path, status: 200, json: #"{"resolved":true}"#)
        await store.answerQuestion(question, selected: ["A"], customText: draft.customText, skipped: false)
        XCTAssertTrue(store.isAnsweringQuestion(question))
        XCTAssertNil(store.questionAnswerErrors[question.id])
        frames.yield(event(2, "question.answered", #"{"question_id":"q","skipped":false}"#, runId: "r"))
        try await waitFor { store.pendingQuestions.isEmpty }
        XCTAssertNil(store.questionDrafts[question.id])
        XCTAssertFalse(store.isAnsweringQuestion(question))
        XCTAssertEqual(store.questionReceipts.first?.summary, "已回答：A、With tests")
    }

    func testVersionedQueueWithdrawsOnlyMatchingID() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: Data(#"""
        {"state":"running","session_id":"s","model_name":"test","turn_count":1,"turn_id":"turn_old","event_seq":10,
        "queue_revision":2,"pending_prompts":[{"id":"msg_one","text":"same"},{"id":"msg_two","text":"same"}]}
        """#.utf8))
        LifecycleURLProtocol.respond(to: "/v1/sessions/s/prompts/msg_two", status: 204)
        store.start()
        try await waitFor { frames.attachments == [10] }
        frames.yield(connected)
        frames.yield(event(11, "steer.queued", #"{"id":"msg_one","text":"same","queue_len":1,"revision":1}"#))
        frames.yield(event(12, "steer.queued", #"{"id":"msg_two","text":"same","queue_len":2,"revision":2}"#))
        try await waitFor { store.connection == .live }
        XCTAssertEqual(store.pendingPrompts.map(\.id), ["msg_one", "msg_two"])

        try await store.withdrawQueuedPrompt(XCTUnwrap(store.pendingPrompts.last))
        XCTAssertEqual(LifecycleURLProtocol.commands.filter { $0.hasPrefix("DELETE ") }, ["DELETE /v1/sessions/s/prompts/msg_two"])
        XCTAssertEqual(store.pendingPrompts.map(\.id), ["msg_one"])
        frames.yield(event(13, "steer.dequeued", #"{"ids":["msg_two"],"revision":3,"reason":"withdrawn"}"#))
        frames.yield(event(14, "steer.queued", #"{"id":"msg_three","text":"same","queue_len":2,"revision":4,"queue":"followup"}"#))
        try await waitFor { store.pendingPrompts.count == 2 }
        XCTAssertEqual(store.pendingPrompts.map(\.id), ["msg_one", "msg_three"])
        XCTAssertTrue(try XCTUnwrap(store.pendingPrompts.last).waitsForNextTurn)
    }

    func testStopChoiceIncludesAcknowledgedQueueBeforeSSEAndNeverRetargets() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let frames = LifecycleFrames()
        let store = makeStore(api, frames: frames)
        defer { store.stop() }
        LifecycleURLProtocol.respond(body: Data(#"""
        {"state":"running","session_id":"s","model_name":"test","turn_count":1,"turn_id":"turn_old","event_seq":10,
        "queue_revision":0,"pending_prompts":[]}
        """#.utf8))
        LifecycleURLProtocol.respond(to: "/v1/sessions/s/prompts", status: 202, json: #"{"steered":true,"queue_revision":1}"#)
        store.start()
        try await waitFor { frames.attachments == [10] }
        frames.yield(connected)
        try await waitFor { store.connection == .live }
        XCTAssertFalse(store.needsStopChoice)
        store.composerDraft = "follow-up"
        await store.sendComposerDraft()?.value
        XCTAssertTrue(store.pendingPrompts.isEmpty)
        XCTAssertTrue(store.needsStopChoice)
        XCTAssertTrue(store.canStopAndClearQueue)

        frames.yield(event(11, "steer.dequeued", #"{"ids":["ignored"],"revision":0,"reason":"cleared"}"#))
        frames.yield(event(12, "turn.started", #"{"turn_id":"turn_new","prompt":"starting"}"#))
        try await waitFor { store.turnId == "turn_new" }
        // Neither a late cancellation signal nor an open stop picker may
        // target the new turn with the old turn ID.
        frames.yield(event(13, "run.cancel_requested", #"{"turn_id":"turn_old"}"#))
        frames.yield(event(14, "steer.queued", #"{"id":"msg_next","text":"next","queue_len":1,"revision":1}"#))
        try await waitFor { !store.pendingPrompts.isEmpty }
        XCTAssertEqual(store.state, .running)
        await store.stopTurn(expectedTurnId: "turn_old", clearQueue: true)
        XCTAssertEqual(LifecycleURLProtocol.commands.filter { $0.hasPrefix("POST ") }, ["POST /v1/sessions/s/prompts"])
        XCTAssertEqual(store.pendingPrompts.map(\.id), ["msg_next"])

        LifecycleURLProtocol.respond(to: "/v1/sessions/s/stop", status: 202, json: #"{"status":"cancelling","cleared_ids":["msg_next"]}"#)
        await store.stopTurn(expectedTurnId: "turn_new", clearQueue: true)
        XCTAssertEqual(LifecycleURLProtocol.commands.last { $0.hasPrefix("POST ") }, "POST /v1/sessions/s/stop")
        XCTAssertEqual(store.state, .cancelling)
        XCTAssertTrue(store.pendingPrompts.isEmpty)
        XCTAssertEqual(store.notices.last, "已清除 1 条待发送消息。")
    }

    /// stop() stays terminal: a stopped store must not restart via
    /// store(for:)'s resume nudge.
    func testStopRemainsTerminal() async throws {
        let (api, session) = try makeAPI()
        defer { session.invalidateAndCancel() }
        let store = SessionStore(sessionId: "s", api: api)
        store.start()
        try await waitFor { store.hasLoaded }
        store.stop()
        XCTAssertFalse(store.isStreaming)
        store.start()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(store.isStreaming)
    }
}
