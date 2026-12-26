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

/// TranscriptModel derivation: tool call/result pairing across messages,
/// orphaned results, the action-row turn gate, and the render model's
/// status/diff derivation.
final class TranscriptModelTests: XCTestCase {
    private func user(_ id: String, _ text: String) -> Message {
        Message(id: id, role: .user, status: .final, parts: [.text(text)], createdAt: nil)
    }

    private func assistant(_ id: String, _ parts: [ContentPart]) -> Message {
        Message(id: id, role: .assistant, status: .final, parts: parts, createdAt: nil)
    }

    private func call(_ id: String, name: String = "read_file", arguments: JSONValue? = nil) -> ContentPart {
        .toolCall(ContentPart.ToolCall(id: id, name: name, arguments: arguments))
    }

    private func planCall(_ id: String, statuses: [String] = ["completed", "completed"]) -> ContentPart {
        call(id, name: "update_task", arguments: .object([
            "action": .string("plan"),
            "plan": .array(statuses.enumerated().map { index, status in
                .object(["goal": .string("Step \(index + 1)"), "status": .string(status)])
            }),
        ]))
    }

    private func result(_ callId: String, status: String = "success") -> ContentPart {
        .toolResult(ContentPart.ToolResult(
            callId: callId, status: status,
            content: [.text("ok")], error: nil,
            startedAt: nil, finishedAt: nil,
        ))
    }

    // MARK: Turn index

    func testTurnIndexUsesOpeningPromptsAndSkipsProcessMessages() {
        var steer = user("steer", "also check")
        steer.metadata = ["kind": "steer", "run_id": "r"]
        var continuation = user("resume", "internal instructions")
        continuation.metadata = ["kind": "plan_reconcile", "run_id": "r"]
        let messages = [
            assistant("intro", [.text("Introduction")]),
            user("first", "  Compare\n  DuckDB and SQLite "),
            steer, continuation,
            runMessage("final", [.text("First paragraph.\n\nSecond paragraph.")]),
            runMessage("work", [.text("Hidden progress"), call("read"), result("read")]),
            user("next", "Where are files stored?"),
            runMessage("live", [.text("Still working")], run: "next-run"),
        ]
        let model = TranscriptModel.build(
            messages: messages, midTurn: true, turnClosures: [successClosure], activeRunId: "next-run",
        )

        XCTAssertEqual(model.turnIndex, [
            .init(id: "first", number: 1, prompt: "Compare DuckDB and SQLite", reply: "First paragraph. Second paragraph."),
            .init(id: "next", number: 2, prompt: "Where are files stored?", reply: nil),
        ])
        for expanded in [Set<String>(), ["r"]] {
            let rows = model.projectedRows(
                expandedRuns: expanded,
                currentProcess: .init(id: "process-next-run", runId: "next-run", expanded: false, isLive: true),
            )
            XCTAssertEqual(rows.map(\.id).filter { ["first", "next"].contains($0) }, ["first", "next"])
        }
        let settled = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure])
        XCTAssertEqual(settled.turnIndex.last?.reply, "Still working")
    }

    func testNeedsUserKeepsBlockingAnswerVisibleWhenNextPromptStarts() {
        let request = "Sign in and send a new message to continue."
        var continuation = user("reconcile", "Check the plan")
        continuation.metadata = ["kind": "plan_reconcile", "run_id": "r"]
        let messages = [
            user("first", "Deploy"),
            runMessage("auth", [call("auth"), result("auth", status: "error")]),
            continuation,
            runMessage("context", [.text("Deployment is ready.")]),
            runMessage("final", [.text(request)]),
            runMessage("progress", [.text("Not part of the answer")]),
        ]
        let closure = TurnClosure(runId: "r", outcome: "needs_user", finalAnswerMessageIds: ["context", "final"])
        let stopped = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [closure])
        XCTAssertEqual(stopped.projectedRows(expandedRuns: []).map(\.id), ["first", "process-r", "context", "final"])
        XCTAssertEqual(stopped.turnIndex.map(\.reply), [request])
        XCTAssertEqual(stopped.processSummaries["r"]?.tools.map(\.status), [.failed])

        let next = [user("next", "Signed in. Continue."), runMessage("live", [.text("Resuming")], run: "next-run", status: .draft)]
        let resumed = TranscriptModel.build(
            messages: messages + next, midTurn: true, turnClosures: [closure], activeRunId: "next-run",
        )
        XCTAssertEqual(resumed.turnIndex, [
            .init(id: "first", number: 1, prompt: "Deploy", reply: request),
            .init(id: "next", number: 2, prompt: "Signed in. Continue.", reply: nil),
        ])
        XCTAssertEqual(resumed.projectedRows(expandedRuns: []).map(\.id), ["first", "process-r", "context", "final", "next", "live"])
    }

    func testTurnIndexBoundsPreviewsAndKeepsImageOnlyPrompts() {
        let image = ContentPart.ImageContent(mediaType: "image/png", data: "image")
        let prompt = Message(id: "image", role: .user, status: .final, parts: [.image(image)], createdAt: nil)
        let longText = String(repeating: "字", count: 300)
        let model = TranscriptModel.build(messages: [
            prompt, assistant("answer", [.text(longText)]), user("long", longText), user("blank", " \n "),
        ], midTurn: false)

        XCTAssertEqual(model.turnIndex, [
            .init(id: "image", number: 1, prompt: "图片消息", reply: String(longText.prefix(260)) + "…"),
            .init(id: "long", number: 2, prompt: String(longText.prefix(120)) + "…", reply: nil),
            .init(id: "blank", number: 3, prompt: "无文本消息", reply: nil),
        ])
        XCTAssertTrue(TranscriptModel.empty.turnIndex.isEmpty)
    }

    // MARK: Explicit turn closure projection

    private func runMessage(_ id: String, _ parts: [ContentPart], run: String = "r", status: MessageStatus = .final) -> Message {
        Message(id: id, role: .assistant, status: status, parts: parts, createdAt: nil, metadata: ["run_id": run])
    }

    private var successClosure: TurnClosure {
        TurnClosure(runId: "r", outcome: "succeeded", finalAnswerMessageIds: ["final"])
    }

    func testClosureEligibilityIsExplicitAndComplete() {
        let messages = [runMessage("process", [.text("working")]), runMessage("final", [.text("done")])]
        let legacy = TranscriptModel.build(messages: messages, midTurn: false)
        XCTAssertEqual(legacy.projectedRows(expandedRuns: []), legacy.rows)
        for outcome in ["succeeded", "needs_user"] {
            let invalidIDs: [[String]?] = [nil, [], [""], ["final", "missing"], ["final", "final"]]
            for ids in invalidIDs {
                let closure = TurnClosure(runId: "r", outcome: outcome, finalAnswerMessageIds: ids)
                let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [closure])
                XCTAssertTrue(model.processes.isEmpty)
                XCTAssertEqual(model.projectedRows(expandedRuns: []), legacy.rows)
            }
            let closure = TurnClosure(runId: "r", outcome: outcome, finalAnswerMessageIds: ["final"])
            let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [closure])
            XCTAssertEqual(model.projectedRows(expandedRuns: []).map(\.id), ["process-r", "final"])
            let live = TranscriptModel.build(messages: messages, midTurn: true, turnClosures: [closure], activeRunId: "r")
            XCTAssertTrue(live.processes.isEmpty)
            XCTAssertTrue(TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [closure, closure]).processes.isEmpty)
        }
        for outcome in [nil, "failed", "cancelled", "budget_exhausted", "truncated", "unknown"] {
            let closure = TurnClosure(runId: "r", outcome: outcome, finalAnswerMessageIds: ["final"])
            XCTAssertTrue(TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [closure]).processes.isEmpty)
        }
    }

    func testFinalReferencesRequireSameRunFinalStatusAndAnswerContent() {
        for final in [
            runMessage("final", [.text("done")], run: "other"),
            runMessage("final", [.text("done")], status: .draft),
            runMessage("final", [.text("done")], status: .interrupted),
            runMessage("final", [.reasoning(.init(text: "thinking", redacted: nil, durationMs: nil))]),
            user("final", "not an answer"),
        ] {
            let model = TranscriptModel.build(messages: [runMessage("process", [.text("work")]), final], midTurn: false, turnClosures: [successClosure])
            XCTAssertTrue(model.processes.isEmpty)
        }
        let duplicate = runMessage("final", [.text("answer")])
        XCTAssertTrue(TranscriptModel.build(messages: [duplicate, duplicate], midTurn: false, turnClosures: [successClosure]).processes.isEmpty)
    }

    func testApprovalProjectionMatchesOnlyTheOwningRunWithoutOpeningTheProcess() throws {
        var request = try LoomJSON.decoder.decode(ApprovalRequestedPayload.self, from: Data(#"{"approval_id":"pending","call_id":"shared","tool_name":"run_cmd","risk":2,"description":"review","args_hash":"hash"}"#.utf8))
        request.runId = "r"
        let result = try LoomJSON.decoder.decode(ApprovalResolvedPayload.self, from: Data(#"{"approval_id":"old-review","call_id":"shared","run_id":"old","decision":"deny","reviewer":"auto_review","reason":"Outside scope"}"#.utf8))
        let ambiguous = try LoomJSON.decoder.decode(ApprovalResolvedPayload.self, from: Data(#"{"approval_id":"untagged","call_id":"shared","decision":"allow"}"#.utf8))
        let messages = [
            runMessage("old-call", [call("shared", name: "run_cmd"), self.result("shared")], run: "old"),
            runMessage("hidden-process", [.text("Intermediate log"), call("unrelated"), self.result("unrelated")]),
            runMessage("current-call", [.text("More intermediate log"), call("shared", name: "run_cmd"), self.result("shared")]),
            runMessage("final", [.text("answer")]),
        ]
        let model = TranscriptModel.build(
            messages: messages, midTurn: false, turnClosures: [successClosure],
            pendingApprovals: [request], approvalResults: [result, ambiguous],
        )
        XCTAssertEqual(model.pendingApprovalRows, ["pending": "current-call"])
        let folded = model.projectedRows(expandedRuns: [])
        XCTAssertEqual(folded.map(\.id), ["old-call", "process-r", "current-call", "final"])
        XCTAssertEqual(folded[1], .process(.init(id: "process-r", runId: "r", expanded: false)))
        guard case let .message(old) = model.rows[0], case let .tool(oldTool) = old.items.first,
              case let .message(current) = folded[2], case let .tool(currentTool) = current.items.first
        else { return XCTFail("missing tool rows") }
        XCTAssertEqual(oldTool.approvals, ToolApprovals(results: [result]))
        XCTAssertEqual(currentTool.approvals, ToolApprovals(pending: [request]))
        XCTAssertEqual(current.items, [.tool(currentTool)])
        XCTAssertEqual(model.projectedRows(expandedRuns: ["r"]).map(\.id), ["old-call", "process-r", "hidden-process", "current-call", "final"])

        let settled = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure], approvalResults: [result])
        XCTAssertEqual(settled.projectedRows(expandedRuns: []).map(\.id), ["old-call", "process-r", "final"])
        XCTAssertEqual(settled.rows.first, model.rows.first)
    }

    func testInlineProcessFollowsPromptBeforeSteersAndKeepsItsIdentityAfterCompletion() {
        var prompt = user("u", "question")
        prompt.metadata = ["run_id": "r"]
        var steer = user("steer", "one more thing")
        steer.metadata = ["kind": "steer", "run_id": "r"]
        let liveMessages = [prompt, steer, runMessage("read", [call("c"), result("c")]),
                            runMessage("failed", [call("bad"), result("bad", status: "error")]),
                            runMessage("progress", [.text("Working")])]
        let live = TranscriptModel.build(messages: liveMessages, midTurn: true, activeRunId: "r")
        let id = "process-pending-turn"
        let compact = TranscriptModel.ProcessRowModel(id: id, runId: "r", expanded: false, isLive: true)
        XCTAssertEqual(live.projectedRows(expandedRuns: [], currentProcess: compact).map(\.id),
                       ["u", id, "steer", "progress"])
        XCTAssertEqual(live.currentProcessTools.map(\.id), ["c", "bad"])
        XCTAssertEqual(live.currentProcessTools.map(\.status), [.success, .failed])
        XCTAssertTrue(live.toolLocation(callId: "bad", runId: "r")?.isLiveProcess == true)
        let expanded = TranscriptModel.ProcessRowModel(id: id, runId: "r", expanded: true, isLive: true)
        XCTAssertEqual(live.projectedRows(expandedRuns: ["r"], currentProcess: expanded).map(\.id),
                       ["u", id, "steer", "read", "failed", "progress"])

        let closing = TranscriptModel.build(messages: liveMessages, midTurn: false, closingProcessRunId: "r")
        XCTAssertEqual(closing.projectedRows(expandedRuns: [], currentProcess: compact).map(\.id),
                       ["u", id, "steer", "progress"])
        let finished = TranscriptModel.build(
            messages: liveMessages + [runMessage("final", [.text("answer")])], midTurn: false, turnClosures: [successClosure],
        )
        let completed = finished.projectedRows(expandedRuns: [], currentProcess: compact, processRowIDs: ["r": id])
        XCTAssertEqual(completed.map(\.id), ["u", id, "steer", "final"])
        XCTAssertEqual(completed[1], .process(.init(id: id, runId: "r", expanded: false)))
    }

    func testInlineProcessWithoutPromptDoesNotInsertIntoCompletedHistory() {
        let messages = [user("previous", "question"), runMessage("work", [.text("working")]),
                        runMessage("final", [.text("answer")])]
        let live = TranscriptModel.build(messages: messages, midTurn: true, turnClosures: [successClosure], activeRunId: "new")
        let process = TranscriptModel.ProcessRowModel(id: "process-new", runId: "new", expanded: false, isLive: true)
        XCTAssertEqual(live.projectedRows(expandedRuns: [], currentProcess: process).map(\.id),
                       ["previous", "process-r", "final", "process-new"])
    }

    func testPureQADoesNotCreateEmptyProcessEntryEvenWithDuration() {
        var closure = successClosure
        closure.durationMs = 126_000
        let model = TranscriptModel.build(messages: [user("u", "hi"), runMessage("final", [.text("hello")])], midTurn: false, turnClosures: [closure])
        XCTAssertTrue(model.processes.isEmpty)
        XCTAssertEqual(model.projectedRows(expandedRuns: []).map(\.id), ["u", "final"])
    }

    @MainActor
    func testProcessDisclosureUsesOnlyItsOwnTerminalDuration() throws {
        let thought = ContentPart.Reasoning(text: "thinking", redacted: nil, durationMs: 1000)
        let messages = [runMessage("work", [.reasoning(thought)]), runMessage("final", [.text("answer")])]
        let examples: [(Int64?, String)] = [
            (nil, "执行过程"), (0, "执行过程"), (-1, "执行过程"), (420, "执行过程 · 420 毫秒"),
            (11000, "执行过程 · 11 秒"), (60000, "执行过程 · 1 分 00 秒"), (126_000, "执行过程 · 2 分 06 秒"),
            (3_726_000, "执行过程 · 1 小时 2 分 06 秒"),
        ]
        for (elapsed, title) in examples {
            var closure = successClosure
            closure.durationMs = elapsed
            let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [closure])
            let summary = try XCTUnwrap(model.processSummaries["r"])
            let disclosure = ProcessDisclosure(expanded: false, summary: summary, toggle: {}, onLocate: { _ in })
            XCTAssertEqual(disclosure.title, title)
            XCTAssertEqual(model.projectedRows(expandedRuns: []).map(\.id), ["process-r", "final"])
        }
    }

    func testFinalReasoningSeparatesFromBodyImagesArtifactsAndReconstructs() {
        let reasoning = ContentPart.Reasoning(text: "thought", redacted: nil, durationMs: 10)
        let image = ContentPart.ImageContent(mediaType: "image/png", data: "image")
        let artifact = ContentPart.Artifact(id: "artifact", size: 1, mediaType: "text/plain")
        let model = TranscriptModel.build(messages: [
            user("u", "question"), runMessage("final", [.reasoning(reasoning), .text("answer"), .image(image), .artifact(artifact)]),
        ], midTurn: false, turnClosures: [successClosure])
        let folded = model.projectedRows(expandedRuns: [])
        XCTAssertEqual(folded.map(\.id), ["u", "process-r", "final"])
        guard case let .message(final) = folded.last else { return XCTFail("missing final") }
        XCTAssertEqual(final.items, [.markdown("answer"), .image(image), .artifact(artifact)])
        XCTAssertTrue(final.showActions)
        let expanded = model.projectedRows(expandedRuns: ["r"]).filter { row in
            if case .process = row {
                return false
            }; return true
        }
        XCTAssertEqual(expanded, model.rows)
    }

    func testDetailedAnswerSentWithClosingPlanStaysVisibleBesideRecap() {
        let thought = ContentPart.Reasoning(text: "Check the report", redacted: nil, durationMs: 10)
        let report = "## Full report\n\n[Download CSV](https://example.com/report.csv)"
        let messages = [
            user("u", "Generate a report"),
            runMessage("work", [.text("Fetching data"), call("query"), result("query", status: "error")]),
            runMessage("report", [.reasoning(thought), .text(report), planCall("close")]),
            runMessage("plan-result", [result("close")]),
            runMessage("final", [.text("Report ready.")]),
        ]
        let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure])
        let folded = model.projectedRows(expandedRuns: [])
        XCTAssertEqual(folded.map(\.id), ["u", "process-r", "report", "final"])
        guard let row = folded.first(where: { $0.id == "report" }), case let .message(reportRow) = row
        else { return XCTFail("missing detailed report") }
        XCTAssertEqual(reportRow.items, [.markdown(report)])
        XCTAssertEqual(reportRow.message, messages[2])
        XCTAssertEqual(model.processSummaries["r"]?.issueLabel, "1 次执行失败")
        XCTAssertEqual(model.toolLocation(callId: "close", runId: "r")?.rowId, "report")

        let expanded = model.projectedRows(expandedRuns: ["r"]).filter { $0.id != "process-r" }
        XCTAssertEqual(expanded, model.rows)
        XCTAssertEqual(model.projectedRows(expandedRuns: []), folded)
    }

    func testClosingPlanProseStaysFoldedWhenItIsNotSuccessfulTerminalBookkeeping() {
        var steer = user("steer", "also check")
        steer.metadata = ["kind": "steer", "run_id": "r"]
        let cases: [(label: String, parts: [ContentPart], tail: [Message], visible: [String])] = [
            ("unfinished plan", [planCall("p", statuses: ["completed", "in_progress"]), result("p")], [], []),
            ("failed plan", [planCall("p"), result("p", status: "error")], [], []),
            ("mixed tools", [planCall("p"), result("p"), call("t"), result("t")], [], []),
            ("continued work", [planCall("p"), result("p")], [runMessage("tool", [call("t"), result("t")])], []),
            ("user steer", [planCall("p"), result("p")], [steer], ["steer"]),
        ]
        for example in cases {
            let messages = [runMessage("work", [.text("Still working")] + example.parts)]
                + example.tail + [runMessage("final", [.text("Actual answer")])]
            let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure])
            XCTAssertEqual(model.projectedRows(expandedRuns: []).map(\.id), ["process-r"] + example.visible + ["final"], example.label)
        }
    }

    func testProcessIsFlatOrderedAcrossSteerAndKeepsSummaryVisible() {
        let messages = [
            user("u", "q"),
            runMessage("tools", [call("c1"), result("c1"), call("c2"), result("c2")]),
            user("steer", "also check"),
            runMessage("work", [.text("more work")]),
            runMessage("final", [.text("answer")]),
        ]
        let model = TranscriptModel.build(messages: messages, midTurn: false, turnSummaries: [summary("r", ["x"])], turnClosures: [successClosure])
        XCTAssertEqual(model.projectedRows(expandedRuns: []).map(\.id), ["u", "process-r", "steer", "final", "tsm-r"])
        let expanded = model.projectedRows(expandedRuns: ["r"]).filter { row in
            if case .process = row {
                return false
            }; return true
        }
        XCTAssertEqual(expanded, model.rows)
        guard case let .message(tools) = model.rows[1] else { return XCTFail("tools") }
        XCTAssertEqual(tools.items.count, 2)
        XCTAssertFalse(tools.items.contains {
            if case .toolGroup = $0 {
                return true
            }; return false
        })
        XCTAssertEqual(model.toolLocation(callId: "c2")?.rowId, "tools")
        XCTAssertEqual(model.toolLocation(callId: "c2")?.processRunId, "r")
        XCTAssertEqual(model.toolLocation(callId: "c2")?.scrollId, ToolRevealRequest.scrollId(callId: "c2", rowId: "tools"))
        // A new active run must not prevent the completed earlier run projection.
        XCTAssertEqual(TranscriptModel.build(messages: messages, midTurn: true, turnClosures: [successClosure], activeRunId: "new").processes["r"], ["final"])
    }

    func testMultipleFinalAnswersAndLongHiddenProcessKeepFinalInTailWindow() {
        let process = (0 ..< 80).map { runMessage("p\($0)", [.text("work")]) }
        let closure = TurnClosure(runId: "r", outcome: "succeeded", finalAnswerMessageIds: ["f1", "f2"])
        let messages = [user("u", "q")] + process + [runMessage("f1", [.text("one")]), runMessage("f2", [.text("two")])]
        let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [closure])
        XCTAssertEqual(model.projectedRows(expandedRuns: []).suffix(30).map(\.id), ["u", "process-r", "f1", "f2"])
        XCTAssertEqual(model.projectedRows(expandedRuns: ["r"]).filter {
            if case .process = $0 {
                return false
            }; return true
        }, model.rows)
        XCTAssertTrue(TranscriptModel.build(messages: Array(messages.dropLast()), midTurn: false, turnClosures: [closure]).processes.isEmpty)
        let invisible = TranscriptModel.build(messages: [runMessage("p", [.text("  ")]), runMessage("final", [.text("answer")])], midTurn: false, turnClosures: [successClosure])
        XCTAssertTrue(invisible.processes.isEmpty)
    }

    func testReadingDefersAutoFoldButManualChoicesSurviveReturningToLatest() {
        var state = TurnProcessState()
        XCTAssertFalse(state.setFollowingBottom(false))
        state.observeRun("already-back-at-finish")
        XCTAssertFalse(state.setFollowingBottom(true))
        state.reconcile(eligibleRuns: ["already-back-at-finish"])
        XCTAssertTrue(state.expandedRuns.isEmpty)

        XCTAssertFalse(state.setFollowingBottom(false))
        state.observeRun("resume-following")
        state.observeRun("keep-open")
        state.observeRun("close-manually")
        let eligible: Set = ["resume-following", "keep-open", "close-manually", "old-history"]
        state.reconcile(eligibleRuns: eligible)
        XCTAssertEqual(state.expandedRuns, ["resume-following", "keep-open", "close-manually"])
        state.setExpanded(runId: "keep-open", expanded: true)
        state.setExpanded(runId: "close-manually", expanded: false)

        XCTAssertFalse(state.setSelectingText(true))
        XCTAssertFalse(state.setFollowingBottom(true)) // do not hide a selection under the pointer
        XCTAssertEqual(state.expandedRuns, ["resume-following", "keep-open"])
        XCTAssertTrue(state.setSelectingText(false))
        XCTAssertEqual(state.expandedRuns, ["keep-open"])
        XCTAssertFalse(state.setFollowingBottom(false))
        state.reconcile(eligibleRuns: eligible) // duplicate snapshots do not reopen settled runs
        XCTAssertEqual(state.expandedRuns, ["keep-open"])
    }

    func testCompletedToolIssuesAreSummarizedAndNavigableInSuccessfulRun() {
        let badArgs = "unknown field \"workdir\""
        let messages = [
            runMessage("work", [call("bad", name: "run_cmd")]),
            runMessage("rejected", [.toolResult(.init(callId: "bad", status: "error", content: nil,
                                                      error: .init(code: "prepare_failed", message: badArgs),
                                                      startedAt: nil, finishedAt: nil))]),
            runMessage("edit", [call("edit", name: "write"), result("edit", status: "error")]),
            runMessage("timeout", [call("timeout"), result("timeout", status: "timeout")]),
            runMessage("cancelled", [call("cancelled"), .toolResult(.init(callId: "cancelled", status: "cancelled", content: nil,
                                                                          error: .init(code: "cancelled", message: "stop"),
                                                                          startedAt: nil, finishedAt: nil))]),
            runMessage("unexpected", [call("unexpected"), .toolResult(.init(callId: "unexpected", status: "success", content: nil,
                                                                            error: .init(code: "error", message: "failed"),
                                                                            startedAt: nil, finishedAt: nil))]),
            runMessage("retry", [call("retry", name: "run_cmd"), result("retry")]),
            runMessage("final", [.text("done")]),
        ]
        let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure])
        XCTAssertEqual(model.projectedRows(expandedRuns: []).map(\.id), ["process-r", "final"])
        let summary = model.processSummaries["r"]
        XCTAssertEqual(summary?.issueLabel, "3 次执行失败 · 1 次准备失败 · 1 次取消")
        XCTAssertEqual(summary?.tools.map(\.status), [.preparationFailed, .failed, .failed, .cancelled, .failed, .success])
        XCTAssertEqual(summary?.issues.map(\.id), ["bad", "edit", "timeout", "cancelled", "unexpected"])
        XCTAssertEqual(summary?.firstIssue?.id, "bad")
        XCTAssertEqual(model.toolLocation(callId: "bad", runId: "r")?.processRunId, "r")
        XCTAssertEqual(Array(model.projectedRows(expandedRuns: ["r"]).dropFirst()), model.rows)
        guard case let .message(row) = model.rows.first, case let .tool(tool) = row.items.first else {
            return XCTFail("missing original tool")
        }
        XCTAssertEqual(tool.errorMessage, badArgs)
    }

    func testCommandExitFailureIsCountedButDoesNotKeepTurnOpen() {
        let messages = [
            runMessage("command", [call("cmd", name: "run_cmd"), richResult("cmd", [
                .text(#"{"stdout":"","stderr":"error","exit_code":1}"#),
            ])]),
            runMessage("retry", [call("retry", name: "run_cmd"), richResult("retry", [
                .text(#"{"stdout":"","stderr":"warning only","exit_code":0}"#),
            ])]),
            runMessage("final", [.text("done")]),
        ]
        let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure])
        XCTAssertEqual(model.projectedRows(expandedRuns: []).map(\.id), ["process-r", "final"])
        XCTAssertEqual(model.processSummaries["r"]?.issueLabel, "1 次执行失败")
        XCTAssertEqual(model.processSummaries["r"]?.firstIssue?.id, "cmd")
    }

    func testIncompleteOrAmbiguousToolResultsBlockFoldingEvenAfterRecovery() {
        let badResults: [[ContentPart]] = [
            [], [result("c", status: "running")], [result("c", status: "ok")],
            [result("c", status: "unknown")], [result("c"), result("c", status: "error")],
        ]
        for results in badResults {
            let messages = [user("prompt", "Work"),
                            runMessage("work", [.text("working"), call("c")]),
                            runMessage("results", results),
                            runMessage("recovery", [call("recovered"), result("recovered")]),
                            runMessage("final", [.text("done")]),
                            runMessage("progress", [.text("still working")])]
            for outcome in ["succeeded", "needs_user"] {
                let closure = TurnClosure(runId: "r", outcome: outcome, finalAnswerMessageIds: ["final"])
                let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [closure])
                XCTAssertTrue(model.processes.isEmpty)
                XCTAssertEqual(model.projectedRows(expandedRuns: []), model.rows)
                XCTAssertEqual(model.turnIndex.first?.reply, "still working")
            }
        }
        let orphan = TranscriptModel.build(messages: [runMessage("work", [.text("work"), result("orphan", status: "error")]),
                                                      runMessage("final", [.text("done")])], midTurn: false, turnClosures: [successClosure])
        XCTAssertTrue(orphan.processes.isEmpty)
    }

    func testRecoveredCrossRunResultDisplaysButCannotAuthorizeFolding() {
        for resultRun: String? in ["other", nil] {
            var carrier = runMessage("result", [result("c")])
            carrier.metadata = resultRun.map { ["run_id": $0] }
            let messages = [runMessage("work", [call("c")]), carrier,
                            runMessage("final", [.text("done")])]
            let before = messages
            let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure])
            XCTAssertTrue(model.processes.isEmpty)
            XCTAssertEqual(model.projectedRows(expandedRuns: []), model.rows)
            XCTAssertEqual(model.rows.map(\.id), ["work", "final"])
            guard case let .message(row) = model.rows.first, case let .tool(tool) = row.items.first
            else { return XCTFail("missing recovered tool") }
            XCTAssertEqual(tool.status, .success)
            XCTAssertEqual(tool.fullOutput, "ok")
            XCTAssertEqual(messages, before)
            XCTAssertEqual(row.message, messages[0])
        }
    }

    func testLegacyCallDisplaysLastGlobalResultStampedWithNewRun() {
        let messages = [
            assistant("legacy", [call("c")]),
            runMessage("earlier", [result("c", status: "error")], run: "recovery1"),
            runMessage("latest", [result("c")], run: "recovery2"),
        ]
        let before = messages
        let model = TranscriptModel.build(messages: messages, midTurn: false)
        XCTAssertEqual(model.rows.map(\.id), ["legacy"])
        guard case let .message(row) = model.rows.first, case let .tool(tool) = row.items.first
        else { return XCTFail("missing legacy tool") }
        XCTAssertEqual(tool.status, .success)
        XCTAssertEqual(tool.fullOutput, "ok")
        XCTAssertEqual(messages, before)
        XCTAssertEqual(row.message, messages[0])
    }

    func testDisplayPrefersLastSameRunResultWhenCallIDsConflict() {
        let model = TranscriptModel.build(messages: [
            runMessage("work", [.text("work"), call("c"), result("c")]),
            runMessage("other", [call("c"), result("c"), result("c", status: "error")], run: "other"),
            runMessage("final", [.text("done")]),
        ], midTurn: false, turnClosures: [successClosure])
        XCTAssertNotNil(model.processes["r"])
        XCTAssertEqual(model.projectedRows(expandedRuns: []).map(\.id), ["process-r", "other", "final"])
        guard case let .message(work) = model.rows.first, case let .tool(first) = work.items.last,
              case let .message(other) = model.rows[1], case let .tool(second) = other.items.first
        else { return XCTFail("missing conflicting tools") }
        XCTAssertEqual(first.status, .success)
        XCTAssertEqual(second.status, .failed)
    }

    func testDeliveryAndReviewRemainVisibleWithoutEmptyProcessHeader() {
        let image = ContentPart.ImageContent(mediaType: "image/png", data: "image")
        let artifact = ContentPart.Artifact(id: "artifact", size: 10, mediaType: "text/plain")
        for name in ["write", "edit", "apply_patch", "multi_edit", "MultiEdit", "write_file"] {
            let messages = [runMessage("delivery", [.image(image), .artifact(artifact), call("c", name: name), result("c")]),
                            runMessage("final", [.text("answer")])]
            let before = messages
            let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure])
            let rowsBefore = model.rows
            let folded = model.projectedRows(expandedRuns: [])
            XCTAssertEqual(folded.map(\.id), ["process-r", "final", "delivery-delivery"], name)
            guard case let .delivery(delivery) = folded.last,
                  case let .message(source) = model.rows.first,
                  case let .tool(tool) = delivery.items.last
            else { return XCTFail("delivery") }
            XCTAssertEqual(delivery.source, source)
            XCTAssertEqual(delivery.items.count, 3)
            XCTAssertTrue(delivery.showsReview)
            XCTAssertTrue(tool.needsReview) // absent diff still needs an entrance to the original process
            XCTAssertNil(tool.diff)
            XCTAssertEqual(model.projectedRows(expandedRuns: ["r"]).filter {
                if case .process = $0 {
                    return false
                }; return true
            }, rowsBefore)
            XCTAssertEqual(model.rows, rowsBefore)
            XCTAssertEqual(messages, before)
            XCTAssertEqual(model.toolLocation(callId: "c")?.processRunId, "r")
        }
        var unsupported = readTool("review")
        unsupported.diff = "unsupported diff"
        XCTAssertTrue(unsupported.needsReview)
        unsupported.diff = String(repeating: "+line\n", count: 1000)
        XCTAssertTrue(unsupported.needsReview)
        XCTAssertTrue(unsupported.hasDelivery(showsReview: true))
        XCTAssertFalse(unsupported.hasDelivery(showsReview: false))
    }

    private func richResult(
        _ id: String, _ content: [ContentPart], status: String = "success", imageReference: String? = nil,
    ) -> ContentPart {
        .toolResult(.init(callId: id, status: status, content: content, error: nil,
                          startedAt: nil, finishedAt: nil, metadata: imageReference.map { ["image_reference": $0] }))
    }

    private func picture(_ id: String) -> ContentPart.Artifact {
        ContentPart.Artifact(id: id, size: 42, mediaType: "image/png", presentOnly: true)
    }

    private func presentation(_ image: ContentPart.Artifact, modern: Bool = true) -> Message {
        runMessage(image.id, [
            call(image.id, name: "present_image"),
            richResult(image.id, [.text("Image prepared"), .artifact(image)], imageReference: modern ? image.id : nil),
        ])
    }

    private func messageRow(_ id: String, in rows: [TranscriptModel.Row]) throws -> TranscriptModel.MessageRowModel {
        let row = try XCTUnwrap(rows.first { $0.id == id })
        guard case let .message(message) = row else { throw XCTSkip("Expected a message row for \(id)") }
        return message
    }

    private func deliveries(_ rows: [TranscriptModel.Row]) -> [TranscriptModel.DeliveryRowModel] {
        rows.compactMap { row in
            if case let .delivery(delivery) = row {
                return delivery
            }
            return nil
        }
    }

    func testToolDeliveryUsesNormalizedInlineArtifactsAndCommandStreams() {
        let image = ContentPart.ImageContent(mediaType: "image/png", data: "original-base64")
        let artifact = ContentPart.Artifact(id: "download", size: 10, mediaType: "application/pdf")
        let stdout = ContentPart.Artifact(id: "out", size: 12, mediaType: "text/plain")
        let stderr = ContentPart.Artifact(id: "err", size: 13, mediaType: "text/plain")
        var hidden = ContentPart.Artifact(id: "model-only", size: 10, mediaType: "application/pdf")
        hidden.modelOnly = true
        let messages = [
            runMessage("inline", [call("image", name: "generate_image"),
                                  richResult("image", [.image(image), .artifact(artifact), .artifact(hidden)])]),
            runMessage("attachment", [call("file", name: "resource"),
                                      richResult("file", [.artifact(artifact), .artifact(hidden)])]),
            runMessage("hidden", [.artifact(hidden), call("hidden-tool", name: "view_image"),
                                  richResult("hidden-tool", [.artifact(hidden)])]),
            runMessage("command", [call("cmd", name: "run_cmd"), richResult("cmd", [
                .text("{\"stdout\":\"ok\",\"stderr\":\"warn\",\"stdout_artifact\":{\"id\":\"out\"},\"stderr_artifact\":{\"id\":\"err\"}}"),
                .artifact(stdout), .artifact(stderr), .artifact(artifact), .artifact(hidden),
            ])]),
            runMessage("final", [.text("answer")]),
        ]
        let before = messages
        let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure])
        let rowsBefore = model.rows
        let folded = model.projectedRows(expandedRuns: [])
        XCTAssertEqual(folded.map(\.id), ["process-r", "final", "delivery-inline", "delivery-attachment", "delivery-command"])
        let delivered = deliveries(folded)
        guard delivered.count == 3,
              case let .tool(inline) = delivered[0].items.first,
              case let .tool(file) = delivered[1].items.first,
              case let .tool(command) = delivered[2].items.first
        else { return XCTFail("missing normalized media") }
        XCTAssertEqual(inline.images, [image])
        XCTAssertTrue(inline.artifacts.isEmpty) // inline images take precedence over all artifact refs
        XCTAssertEqual(file.artifacts, [artifact])
        XCTAssertEqual(command.artifacts, [artifact])
        XCTAssertEqual(command.deliveryArtifacts, [artifact])
        XCTAssertEqual(command.outputAttachments.map(\.name), ["stdout", "stderr"])
        XCTAssertEqual(command.outputAttachments.map(\.artifact), [stdout, stderr])
        XCTAssertTrue(command.commandOutputFormatted)
        XCTAssertEqual(command.fullOutput, "stdout:\nok\n\nstderr:\nwarn")
        XCTAssertEqual(delivered.map(\.source), model.rows.compactMap {
            guard case let .message(row) = $0, ["inline", "attachment", "command"].contains(row.message.id) else { return nil }
            return row
        })
        XCTAssertEqual(model.projectedRows(expandedRuns: ["r"]).filter {
            if case .process = $0 {
                return false
            }; return true
        }, rowsBefore)
        XCTAssertEqual(model.rows, rowsBefore)
        XCTAssertEqual(messages, before)
        XCTAssertEqual(folded, model.projectedRows(expandedRuns: [])) // independent stable result identities
    }

    func testCommandInlineDeliveryPreservesStreamsAndFiltersModelOnlyRefs() {
        let image = ContentPart.ImageContent(mediaType: "image/png", data: "original-base64")
        let stdout = ContentPart.Artifact(id: "out", size: 12, mediaType: "text/plain")
        let stderr = ContentPart.Artifact(id: "err", size: 13, mediaType: "text/plain")
        let unrelated = ContentPart.Artifact(id: "download", size: 14, mediaType: "application/pdf")
        var hidden = ContentPart.Artifact(id: "hidden", size: 15, mediaType: "text/plain")
        hidden.modelOnly = true
        // A JSON reference alone must never promote a model-only artifact.
        for stderrID in [stderr.id, hidden.id] {
            let messages = [runMessage("command", [call("cmd", name: "run_cmd"), richResult("cmd", [
                .text("{\"stdout\":\"ok\",\"stderr\":\"warn\",\"stdout_artifact\":{\"id\":\"out\"},\"stderr_artifact\":{\"id\":\"\(stderrID)\"}}"),
                .image(image), .artifact(stdout), .artifact(stderr), .artifact(unrelated), .artifact(hidden),
            ])]), runMessage("final", [.text("answer")])]
            let before = messages
            let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure])
            let originalRows = model.rows
            let folded = model.projectedRows(expandedRuns: [])
            XCTAssertEqual(folded.map(\.id), ["process-r", "final", "delivery-command"])
            guard let delivery = deliveries(folded).first,
                  case let .tool(command) = delivery.items.first,
                  case let .message(source) = originalRows.first,
                  case let .tool(sourceTool) = source.items.first
            else { return XCTFail("missing command delivery") }
            XCTAssertEqual(command.images, [image])
            XCTAssertTrue(command.artifacts.isEmpty) // inline hides unrelated and unclaimed visual refs
            XCTAssertTrue(command.deliveryArtifacts.isEmpty)
            XCTAssertEqual(command.outputAttachments.map(\.name), stderrID == hidden.id ? ["stdout"] : ["stdout", "stderr"])
            XCTAssertEqual(command.outputAttachments.map(\.artifact), stderrID == hidden.id ? [stdout] : [stdout, stderr])
            XCTAssertFalse(command.outputAttachments.contains { $0.artifact.modelOnly })
            XCTAssertTrue(command.commandOutputFormatted)
            XCTAssertEqual(command.fullOutput, "stdout:\nok\n\nstderr:\nwarn")
            XCTAssertEqual(command, sourceTool)
            XCTAssertEqual(delivery.source, source)
            XCTAssertEqual(model.projectedRows(expandedRuns: ["r"]).filter {
                if case .process = $0 {
                    return false
                }; return true
            }, originalRows)
            XCTAssertEqual(model.rows, originalRows)
            XCTAssertEqual(messages, before)
        }
    }

    func testWeatherWorkflowPlacesLegacyChartInAnswerWithoutPromotingAutomaticCommandLogs() throws {
        let chart = ContentPart.Artifact(id: "chart", size: 193_332, mediaType: "image/png", presentOnly: true)
        let commandSteps = [("inspect", "7 2026-10-22 2026-10-28"),
                            ("plot", "Font check passed; chart saved"), ("cleanup", "cleaned")]
        var messages = [user("u", "weather"), runMessage("skill", [call("skill", name: "read_skill")]),
                        runMessage("skill-result", [result("skill")]),
                        runMessage("glob", [call("glob", name: "glob")]), runMessage("glob-result", [result("glob")])]
        for (id, stdout) in commandSteps {
            let log = ContentPart.Artifact(id: "stdout-\(id)", size: 10, mediaType: "text/plain")
            messages.append(runMessage(id, [call(id, name: "run_cmd")]))
            messages.append(runMessage("\(id)-result", [richResult(id, [
                .text("{\"stdout\":\"\(stdout)\",\"stderr\":\"\",\"stdout_artifact\":{\"id\":\"\(log.id)\"},\"exit_code\":0}"),
                .artifact(log),
            ])]))
            if id == "plot" {
                messages.append(runMessage("present", [call("present", name: "present_image")]))
                messages.append(runMessage("present-result", [richResult("present", [.text("chart.png"), .artifact(chart)])]))
            }
        }
        let answer = "## Weather\r\n\r\nWeather table and key findings\r\n\r\nDetails follow."
        messages.append(runMessage("final", [.text(answer)]))
        let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure])
        let folded = model.projectedRows(expandedRuns: [])
        XCTAssertEqual(folded.map(\.id), ["u", "process-r", "final"])
        let final = try messageRow("final", in: folded)
        XCTAssertEqual(final.items, [.answerMarkdown([
            .heading(level: 2, text: "Weather"), .prose("Weather table and key findings"),
            .answerImage(artifact: chart, caption: "展示的图片"), .prose("Details follow."),
        ])])
        XCTAssertTrue(final.showActions)
        XCTAssertEqual(final.message, messages.last)
        XCTAssertEqual(final.message.copyText, answer)
        let expanded = model.projectedRows(expandedRuns: ["r"])
        XCTAssertEqual(try messageRow("final", in: expanded), final)
        guard case let .tool(presenter) = try messageRow("present", in: expanded).items.first
        else { return XCTFail("missing presentation tool") }
        XCTAssertEqual(presenter.fullOutput, "chart.png")
        XCTAssertTrue(presenter.artifacts.isEmpty)
        for row in model.rows {
            if case let .message(source) = row, case let .tool(command) = source.items.first, command.name == "run_cmd" {
                XCTAssertEqual(command.outputAttachments.count, 1)
                XCTAssertFalse(command.hasDelivery(showsReview: false))
                XCTAssertTrue(command.deliveryArtifacts.isEmpty)
            }
        }
        XCTAssertEqual(expanded.filter { $0.id != "process-r" }, model.rows)
        let live = TranscriptModel.build(messages: messages, midTurn: true, turnClosures: [successClosure], activeRunId: "r")
        XCTAssertEqual(live.projectedRows(expandedRuns: []), live.rows)
        guard case let .tool(liveTool) = try messageRow("present", in: live.rows).items.first
        else { return XCTFail("missing live presentation") }
        XCTAssertEqual(liveTool.artifacts, [chart])
    }

    func testModernAnswerChoosesOnePictureAndReviewStaysInExpandedProcess() throws {
        let rejected = picture("draft-chart")
        let chosen = picture("final-chart")
        let answer = "比较两个方案。\n\n![最终结果 **趋势图**](loom-image:final-chart)\n\n## 结论\n正文继续。"
        let first = runMessage("opening", [.text("先看结论。")])
        let untypedCopy = ContentPart.Artifact(id: chosen.id, size: chosen.size, mediaType: nil)
        let final = runMessage("final", [.text(answer), .artifact(untypedCopy)])
        let closure = TurnClosure(runId: "r", outcome: "succeeded", finalAnswerMessageIds: ["final", "opening"])
        let model = TranscriptModel.build(messages: [
            presentation(rejected), presentation(chosen),
            runMessage("write", [call("write", name: "write"), result("write"), .artifact(chosen)]), first, final,
        ], midTurn: false, turnSummaries: [summary("r", ["plot.png"])], turnClosures: [closure])

        let folded = model.projectedRows(expandedRuns: [])
        XCTAssertEqual(folded.map(\.id), ["process-r", "opening", "final"])
        let answerRow = try messageRow("final", in: folded)
        XCTAssertEqual(answerRow.message, final)
        XCTAssertTrue(answerRow.showActions)
        XCTAssertEqual(answerRow.items, [.answerMarkdown([
            .prose("比较两个方案。"), .answerImage(artifact: chosen, caption: "最终结果 趋势图"),
            .heading(level: 2, text: "结论"), .prose("正文继续。"),
        ])])

        let expanded = model.projectedRows(expandedRuns: ["r"])
        XCTAssertEqual(expanded.map(\.id), ["process-r", rejected.id, chosen.id, "write", "tsm-r", "opening", "final"])
        XCTAssertEqual(try messageRow("final", in: expanded), answerRow)
        guard case let .tool(source) = try messageRow(chosen.id, in: expanded).items.first,
              case let .tool(unselected) = try messageRow(rejected.id, in: expanded).items.first
        else { return XCTFail("missing process tools") }
        XCTAssertEqual(source.name, "present_image")
        XCTAssertEqual(source.callId, chosen.id)
        XCTAssertEqual(source.fullOutput, "Image prepared")
        XCTAssertTrue(source.artifacts.isEmpty)
        XCTAssertEqual(unselected.artifacts, [rejected])
        XCTAssertFalse(try messageRow("write", in: expanded).items.contains(.artifact(chosen)))
        XCTAssertEqual(model.projectedRows(expandedRuns: []), folded)
    }

    func testPresentationDoesNotGuessWhenLegacyFallbackIsIneligible() throws {
        let chart = picture("chart")
        let older = presentation(chart, modern: false)
        let final = runMessage("final", [.text("Answer")])
        let image = ContentPart.ImageContent(mediaType: "image/png", data: "inline")
        let examples = [
            [presentation(chart), final],
            [older, presentation(picture("other"), modern: false), final],
            [older, presentation(picture("modern")), final],
            [runMessage("chart", [call("chart", name: "present_image"),
                                  richResult("chart", [.artifact(chart), .artifact(picture("extra"))])]), final],
            [older, runMessage("final", [.text("![Missing](loom-image:missing)")])],
            [older, runMessage("final", [.text("Answer"), .image(image)])],
            [older, runMessage("final", [.text("Answer"), .artifact(picture("native"))])],
        ]
        for messages in examples {
            let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure])
            let folded = model.projectedRows(expandedRuns: [])
            XCTAssertEqual(folded.map(\.id), ["process-r", "final"])
            XCTAssertTrue(model.runsWithAnswerImages.isEmpty)
            let expanded = model.projectedRows(expandedRuns: ["r"])
            guard case let .tool(tool) = try messageRow(chart.id, in: expanded).items.first
            else { return XCTFail("missing original preview") }
            XCTAssertTrue(tool.artifacts.contains(chart))
        }
    }

    func testLegacyPictureAtBeginningOfFirstFinalWhenThereIsNoParagraph() throws {
        let chart = picture("chart")
        let closure = TurnClosure(runId: "r", outcome: "succeeded", finalAnswerMessageIds: ["final", "first"])
        let model = TranscriptModel.build(messages: [
            presentation(chart, modern: false), runMessage("first", [.text("## 图表"), .text("- 查看详情")]),
            runMessage("final", [.text("后记")]),
        ], midTurn: false, turnClosures: [closure])
        let rows = model.projectedRows(expandedRuns: [])
        XCTAssertEqual(try messageRow("first", in: rows).items, [
            .answerMarkdown([.answerImage(artifact: chart, caption: "展示的图片"), .heading(level: 2, text: "图表")]),
            .markdown("- 查看详情"),
        ])
        XCTAssertEqual(try messageRow("final", in: rows).items, [.markdown("后记")])
    }

    func testAnswerImageRequiresAPrecedingSuccessfulDisplayArtifactFromTheSameRun() throws {
        let chart = picture("chart")
        let answer = "![Final](loom-image:chart)"
        let final = runMessage("final", [.text(answer)])
        let hidden = ContentPart.Artifact(id: chart.id, size: chart.size, mediaType: chart.mediaType,
                                          modelOnly: true, presentOnly: true)
        let nonImage = ContentPart.Artifact(id: chart.id, size: chart.size, mediaType: "text/plain", presentOnly: true)
        let examples = [
            [runMessage("elsewhere", [call("chart", name: "present_image"),
                                      richResult("chart", [.artifact(chart)], imageReference: chart.id)], run: "other"),
             runMessage("process", [.text("working")]), final],
            [runMessage("different-tool", [call("chart", name: "generate_image"),
                                           richResult("chart", [.artifact(chart)], imageReference: chart.id)]), final],
            [runMessage("failed-tool", [call("chart", name: "present_image"),
                                        richResult("chart", [.artifact(chart)], status: "error")]), final],
            [presentation(hidden), final],
            [presentation(nonImage), final],
            [runMessage("mismatched", [call("chart", name: "present_image"),
                                       richResult("chart", [.artifact(chart)], imageReference: "elsewhere")]), final],
            [runMessage("raw-id", [call("chart", name: "present_image"),
                                   richResult("chart", [.text(chart.id)], imageReference: chart.id)]), final],
            [final, presentation(chart)],
            [runMessage("source", [call("chart", name: "present_image")]), final,
             runMessage("received-later", [richResult("chart", [.artifact(chart)], imageReference: chart.id)])],
        ]
        for messages in examples {
            let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure])
            XCTAssertTrue(model.runsWithAnswerImages.isEmpty, "\(messages.map(\.id))")
            XCTAssertEqual(try messageRow("final", in: model.projectedRows(expandedRuns: [])).items, [.markdown(answer)])
        }
    }

    func testImageProjectionLeavesIntermediateTextAndUnverifiedTerminalOrderUntouched() throws {
        let chart = picture("chart")
        let answer = "![Example](loom-image:chart)"
        let messages = [presentation(chart), runMessage("progress", [.text(answer)]), runMessage("final", [.text("Done")])]
        let closed = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure])
        XCTAssertEqual(closed.projectedRows(expandedRuns: []).map(\.id), ["process-r", "final"])
        XCTAssertEqual(try messageRow("progress", in: closed.projectedRows(expandedRuns: ["r"])).items, [.markdown(answer)])
        XCTAssertTrue(closed.runsWithAnswerImages.isEmpty)

        for (closures, midTurn) in [
            ([], false), ([successClosure, successClosure], false), ([successClosure], true),
            ([TurnClosure(runId: "r", outcome: "failed", finalAnswerMessageIds: ["final"])], false),
            ([TurnClosure(runId: "r", outcome: "cancelled")], false),
        ] {
            let model = TranscriptModel.build(messages: [presentation(chart), runMessage("final", [.text(answer)])],
                                              midTurn: midTurn, turnSummaries: [summary("r", ["plot.png"])],
                                              turnClosures: closures, activeRunId: midTurn ? "r" : nil)
            let rows = model.projectedRows(expandedRuns: [])
            XCTAssertEqual(rows.map(\.id), [chart.id, "final", "tsm-r"])
            XCTAssertEqual(try messageRow("final", in: rows).items, [.markdown(answer)])
            guard case let .tool(tool) = try messageRow(chart.id, in: rows).items.first
            else { return XCTFail("missing original preview") }
            XCTAssertEqual(tool.artifacts, [chart])
        }
    }

    func testClippedCommandDefersOnlyAmbiguousLogsAndPreservesOriginalRefs() {
        let log = ContentPart.Artifact(id: "out", size: 10, mediaType: "text/plain")
        let unknown = ContentPart.Artifact(id: "unknown", size: 12, mediaType: nil)
        let chart = ContentPart.Artifact(id: "chart", size: 20, mediaType: "image/png")
        for output in ["{\"stdout\":\"clipped", "{\"stdout\":\"missing stderr\"}", ""] {
            for artifacts in [[log, unknown], [log, unknown, chart]] {
                let messages = [runMessage("command", [call("cmd", name: "run_cmd"), richResult("cmd", [
                    .text(output),
                ] + artifacts.map { .artifact($0) })]), runMessage("final", [.text("answer")])]
                let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure])
                guard case let .message(source) = model.rows.first, case let .tool(tool) = source.items.first
                else { return XCTFail("missing command") }
                XCTAssertEqual(tool.artifacts, artifacts)
                XCTAssertEqual(tool.deliveryArtifacts, artifacts.filter { $0.id == chart.id })
                XCTAssertEqual(deliveries(model.projectedRows(expandedRuns: [])).count, artifacts.contains(chart) ? 1 : 0)
                XCTAssertEqual(model.projectedRows(expandedRuns: ["r"]).filter {
                    if case .process = $0 {
                        return false
                    }; return true
                }, model.rows)
            }
        }
    }

    func testExplicitCommandFileAndFinalLogReferencesRemainDeliverable() {
        let log = ContentPart.Artifact(id: "out", size: 10, mediaType: "text/plain")
        let report = ContentPart.Artifact(id: "report", size: 20, mediaType: "text/plain")
        let messages = [runMessage("command", [call("cmd", name: "run_cmd"), richResult("cmd", [
            .text("{\"stdout\":\"done\",\"stderr\":\"\",\"stdout_artifact\":{\"id\":\"out\"}}"),
            .artifact(log), .artifact(report),
        ])]), runMessage("final", [.text("answer"), .artifact(log)])]
        let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure])
        let folded = model.projectedRows(expandedRuns: [])
        XCTAssertEqual(folded.map(\.id), ["process-r", "final", "delivery-command"])
        guard let delivery = deliveries(folded).first, case let .tool(command) = delivery.items.first,
              case let .message(final) = folded[1]
        else { return XCTFail("missing explicit deliverables") }
        XCTAssertEqual(command.deliveryArtifacts, [report])
        XCTAssertEqual(command.outputAttachments.map(\.artifact), [log])
        XCTAssertEqual(final.items, [.markdown("answer"), .artifact(log)])
    }

    func testFinalToolIsProcessButFinalBodyMediaRemainOnlyInFinal() {
        let image = ContentPart.ImageContent(mediaType: "image/png", data: "image")
        let artifact = ContentPart.Artifact(id: "artifact", size: 10, mediaType: "text/plain")
        let model = TranscriptModel.build(messages: [runMessage("final", [
            .text("answer"), .image(image), .artifact(artifact),
            call("write", name: "write"), richResult("write", [.image(image)]),
        ])], midTurn: false, turnClosures: [successClosure])
        let folded = model.projectedRows(expandedRuns: [])
        XCTAssertEqual(folded.map(\.id), ["process-r", "final", "delivery-final"])
        guard case let .message(final) = folded[1], let delivery = deliveries(folded).first,
              case .tool = delivery.items.first
        else { return XCTFail("final tool") }
        XCTAssertEqual(final.items, [.markdown("answer"), .image(image), .artifact(artifact)])
        XCTAssertEqual(delivery.items.count, 1)
        XCTAssertTrue(delivery.isFinal)
        XCTAssertTrue(delivery.showsReview)
        XCTAssertEqual(model.projectedRows(expandedRuns: ["r"]).filter {
            if case .process = $0 {
                return false
            }; return true
        }, model.rows)
    }

    func testDeliveryAnchorsLastFinalInTranscriptOrderAcrossRunsAndSteer() {
        let image = ContentPart.ImageContent(mediaType: "image/png", data: "image")
        let artifact = ContentPart.Artifact(id: "artifact", size: 10, mediaType: "text/plain")
        let messages = [
            user("u", "question"), runMessage("early", [.image(image)]),
            runMessage("f1", [.text("one")]), user("steer", "also check"),
            runMessage("late", [.artifact(artifact)]), runMessage("f2", [.text("two")]),
            runMessage("after-final", [.image(image)]),
            user("next", "next question"), runMessage("p2", [.artifact(artifact)], run: "r2"),
            runMessage("f3", [.text("three")], run: "r2"),
        ]
        let closures = [TurnClosure(runId: "r", outcome: "succeeded", finalAnswerMessageIds: ["f2", "f1"]),
                        TurnClosure(runId: "r2", outcome: "succeeded", finalAnswerMessageIds: ["f3"])]
        let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: closures)
        let folded = model.projectedRows(expandedRuns: [])
        XCTAssertEqual(folded.map(\.id), ["u", "process-r", "f1", "steer", "f2", "delivery-early", "delivery-late",
                                          "delivery-after-final", "next", "process-r2", "f3", "delivery-p2"])
        XCTAssertEqual(deliveries(folded).map { $0.source.message.metadata?["run_id"] }, ["r", "r", "r", "r2"])
        XCTAssertEqual(model.projectedRows(expandedRuns: ["r", "r2"]).filter {
            if case .process = $0 {
                return false
            }; return true
        }, model.rows)
        XCTAssertEqual(deliveries(model.projectedRows(expandedRuns: ["r"])).map(\.source.message.id), ["p2"])
    }

    func testSameRunSummaryIsOnlyReviewEntranceAndAnchorsBesideResult() {
        let image = ContentPart.ImageContent(mediaType: "image/png", data: "image")
        let messages = [runMessage("write", [call("c1", name: "write"), result("c1")]),
                        runMessage("final", [.text("answer"), call("c2", name: "edit"), richResult("c2", [.image(image)])]),
                        runMessage("later", [.text("process after answer")])]
        for summaries in [[summary("other", ["x"])], [summary("r", [])], []] {
            let model = TranscriptModel.build(messages: messages, midTurn: false, turnSummaries: summaries,
                                              turnClosures: [successClosure])
            XCTAssertEqual(deliveries(model.projectedRows(expandedRuns: [])).filter(\.showsReview).count, 2)
        }
        let model = TranscriptModel.build(messages: messages, midTurn: false, turnSummaries: [summary("r", ["x"])],
                                          turnClosures: [successClosure])
        let folded = model.projectedRows(expandedRuns: [])
        XCTAssertEqual(folded.map(\.id), ["process-r", "final", "delivery-final", "tsm-r"])
        XCTAssertTrue(deliveries(folded).allSatisfy { !$0.showsReview })
        XCTAssertEqual(folded.filter {
            if case .turnSummary = $0 {
                return true
            }; return false
        }.count, 1)
        XCTAssertEqual(model.projectedRows(expandedRuns: ["r"]).filter {
            if case .process = $0 {
                return false
            }; return true
        }, model.rows)
        XCTAssertEqual(model.toolLocation(callId: "c2")?.rowId, "final")
        XCTAssertEqual(model.toolLocation(callId: "c2")?.processRunId, "r")
    }

    func testDiffOnlyToolDeliveryReferencesWholeSourceWithoutEscapingProse() {
        for diff in ["unsupported diff", String(repeating: "+line\n", count: 1000)] {
            var tool = readTool("diff")
            tool.diff = diff
            let source = TranscriptModel.MessageRowModel(
                message: runMessage("diff-source", [.text("working")]),
                items: [.markdown("working"), .tool(tool)], showActions: false,
            )
            let final = TranscriptModel.MessageRowModel(
                message: runMessage("final", [.text("answer")]), items: [.markdown("answer")], showActions: true,
            )
            let model = TranscriptModel(rows: [.message(source), .message(final)], processes: ["r": ["final"]])
            let folded = model.projectedRows(expandedRuns: [])
            XCTAssertEqual(folded.map(\.id), ["process-r", "final", "delivery-diff-source"])
            guard let delivery = deliveries(folded).first else { return XCTFail("missing diff review") }
            XCTAssertEqual(delivery.source, source)
            XCTAssertEqual(delivery.items, [.tool(tool)])
            XCTAssertTrue(delivery.showsReview)
            XCTAssertEqual(model.projectedRows(expandedRuns: ["r"]).filter {
                if case .process = $0 {
                    return false
                }; return true
            }, model.rows)
        }
    }

    func testRichToolProjectionDoesNotChangeLiveOrUntrustedClosureRows() {
        let artifact = ContentPart.Artifact(id: "download", size: 10, mediaType: "text/plain")
        let messages = [runMessage("rich", [.text("working"), call("c", name: "write"),
                                            richResult("c", [.artifact(artifact)])]),
                        runMessage("final", [.text("answer")])]
        for model in [
            TranscriptModel.build(messages: messages, midTurn: true, turnClosures: [successClosure], activeRunId: "r"),
            TranscriptModel.build(messages: messages, midTurn: false),
            TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure, successClosure]),
        ] {
            XCTAssertTrue(model.processes.isEmpty)
            XCTAssertEqual(model.projectedRows(expandedRuns: []), model.rows)
            XCTAssertTrue(deliveries(model.projectedRows(expandedRuns: [])).isEmpty)
        }
    }

    func testInternalContinuationKindsDoNotSplitSteerOrSummary() throws {
        for kind in ["plan_reconcile", "goal_continue"] {
            let continuation = try LoomJSON.decoder.decode(Message.self, from: Data("""
            {"id":"continuation","role":"user","status":"final","metadata":{"run_id":"r","kind":"\(kind)"},
            "parts":[{"kind":"text","text":"continue work"}]}
            """.utf8))
            XCTAssertEqual(continuation.metadata?["kind"], kind)
            XCTAssertTrue(continuation.isInternalContinuation)
            var steer = user("steer", "also check")
            steer.metadata = ["run_id": "r", "kind": "steer"]
            let messages = [user("u", "q"), runMessage("work", [.text("work")]),
                            steer, continuation, runMessage("final", [.text("done")])]
            let model = TranscriptModel.build(messages: messages, midTurn: false,
                                              turnSummaries: [summary("r", ["x"])], turnClosures: [successClosure])
            XCTAssertEqual(model.projectedRows(expandedRuns: []).map(\.id), ["u", "process-r", "steer", "final", "tsm-r"])
            XCTAssertEqual(model.projectedRows(expandedRuns: ["r"]).filter {
                if case .process = $0 {
                    return false
                }
                return true
            }, model.rows)
            for closures in [[], [TurnClosure(runId: "r", outcome: "failed")],
                             [TurnClosure(runId: "r", outcome: "succeeded", finalAnswerMessageIds: ["missing"])]]
            {
                let untrusted = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: closures)
                XCTAssertEqual(untrusted.projectedRows(expandedRuns: []), untrusted.rows)
                XCTAssertTrue(untrusted.rows.contains { $0.id == "continuation" })
            }
            let live = TranscriptModel.build(messages: messages, midTurn: true,
                                             turnClosures: [successClosure], activeRunId: "r")
            XCTAssertEqual(live.projectedRows(expandedRuns: []), live.rows)
            let failed = messages + [runMessage("failed", [call("c"), result("c", status: "error")])]
            let recovered = TranscriptModel.build(messages: failed, midTurn: false,
                                                  turnSummaries: [summary("r", ["x"])], turnClosures: [successClosure])
            XCTAssertEqual(recovered.projectedRows(expandedRuns: []).map(\.id), ["u", "process-r", "steer", "final", "tsm-r"])
            XCTAssertEqual(recovered.processSummaries["r"]?.issueLabel, "1 次执行失败")
            XCTAssertEqual(recovered.rows.filter {
                if case .turnSummary = $0 {
                    return true
                }; return false
            }.count, 1)
        }
    }

    func testInternalUserAloneCreatesProcessButNotRealTurnBoundary() {
        for kind in ["plan_reconcile", "goal_continue"] {
            var continuation = user("continuation", "continue work")
            continuation.metadata = ["run_id": "r", "kind": kind]
            let messages = [user("u", "question"), continuation, runMessage("final", [.text("answer")])]
            let model = TranscriptModel.build(messages: messages, midTurn: false, turnClosures: [successClosure])
            XCTAssertEqual(model.projectedRows(expandedRuns: []).map(\.id), ["u", "process-r", "final"])
            XCTAssertEqual(model.projectedRows(expandedRuns: ["r"]).filter {
                if case .process = $0 {
                    return false
                }
                return true
            }, model.rows)

            // A trailing synthetic user must not close the assistant action row
            // or move the active history boundary past the current run's tools.
            let activeMessages = [user("u", "question"),
                                  runMessage("tools", [call("c1"), result("c1"), call("c2"), result("c2")]),
                                  runMessage("work", [.text("work")]), continuation]
            let active = TranscriptModel.build(messages: activeMessages, midTurn: true,
                                               turnSummaries: [summary("r", ["x"])])
            guard case let .message(tools) = active.rows[1],
                  case let .message(work) = active.rows[2]
            else { return XCTFail("missing active rows") }
            XCTAssertFalse(tools.items.contains {
                if case .toolGroup = $0 {
                    return true
                }; return false
            })
            XCTAssertFalse(work.showActions)
            XCTAssertEqual(active.rows.map(\.id), ["u", "tools", "work", "continuation", "tsm-r"])

            // Unknown kinds and untagged users remain real user input.
            let userMetadata: [[String: String]?] = [nil, ["run_id": "r"], ["run_id": "r", "kind": "other"]]
            for metadata in userMetadata {
                var realUser = user("real", "actual input")
                realUser.metadata = metadata
                let real = TranscriptModel.build(messages: messages + [realUser], midTurn: false,
                                                 turnClosures: [successClosure])
                XCTAssertEqual(real.projectedRows(expandedRuns: []).last?.id, "real")
            }
        }
    }

    func testProcessStateDefaultsHistoryCollapsedAndBoundsAllRunCollections() {
        var state = TurnProcessState()
        state.reconcile(eligibleRuns: ["history"])
        XCTAssertFalse(state.expandedRuns.contains("history"))
        state.setExpanded(runId: "history", expanded: true)
        state.reconcile(eligibleRuns: ["history"])
        XCTAssertTrue(state.expandedRuns.contains("history"))
        for index in 0 ..< 450 {
            let run = "run-\(index)"
            state.observeRun(run)
            state.setExpanded(runId: run, expanded: true)
        }
        XCTAssertEqual(state.retainedRunCount, 400)
        XCTAssertEqual(state.expandedRuns.count, 400)
        XCTAssertEqual(state.observedRuns.count, 400)
        XCTAssertFalse(state.expandedRuns.contains("run-0"))
        XCTAssertTrue(state.expandedRuns.contains("run-449"))
        state.reconcile(eligibleRuns: ["run-449"])
        XCTAssertTrue(state.expandedRuns.contains("run-449"))
        var noGeometryYet = TurnProcessState()
        noGeometryYet.observeRun("live")
        noGeometryYet.reconcile(eligibleRuns: ["live"])
        XCTAssertFalse(noGeometryYet.expandedRuns.contains("live"))
    }

    // MARK: Rows & pairing

    func testToolResultArrivingInLaterMessageMergesIntoCallRow() {
        let model = TranscriptModel.build(messages: [
            assistant("a1", [call("c1")]),
            assistant("a2", [result("c1")]),
        ], midTurn: false)

        // The result-only message folds into the call's block; only the
        // call row remains.
        XCTAssertEqual(model.rows.count, 1)
        guard case let .message(rowModel) = model.rows[0],
              case let .tool(render) = rowModel.items[0]
        else {
            return XCTFail("expected a tool item")
        }
        XCTAssertEqual(render.status, .success)
        XCTAssertEqual(render.fullOutput, "ok")
    }

    func testOrphanToolResultIsDropped() {
        let model = TranscriptModel.build(messages: [
            assistant("a1", [result("nope")]),
        ], midTurn: false)
        XCTAssertTrue(model.rows.isEmpty)
    }

    func testModelOnlyArtifactsAreFiltered() {
        var artifact = ContentPart.Artifact(id: "art_1", size: 10, mediaType: "image/png")
        artifact.modelOnly = true
        let model = TranscriptModel.build(messages: [
            assistant("a1", [.text("done"), .artifact(artifact)]),
        ], midTurn: false)
        XCTAssertEqual(model.rows.count, 1)
        guard case let .message(rowModel) = model.rows[0] else {
            return XCTFail("expected a message row")
        }
        XCTAssertEqual(rowModel.items.count, 1)
        guard case .markdown = rowModel.items[0] else {
            return XCTFail("expected only the markdown item")
        }
    }

    // MARK: Action-row turn gate (WebUI closeTurn)

    func testActionsAttachToLastAssistantTextBeforeNextUser() {
        let model = TranscriptModel.build(messages: [
            assistant("a1", [.text("first")]),
            assistant("a2", [.text("second")]),
            user("u1", "next"),
        ], midTurn: false)
        let actions = model.rows.compactMap { row -> String? in
            guard case let .message(model) = row, model.showActions else { return nil }
            return model.message.id
        }
        XCTAssertEqual(actions, ["a2"])
    }

    func testTailActionsGatedByMidTurn() {
        let messages = [
            user("u1", "hi"),
            assistant("a1", [.text("answer")]),
        ]
        func tailShowsActions(_ model: TranscriptModel) -> Bool? {
            guard case let .message(rowModel) = model.rows.last else { return nil }
            return rowModel.showActions
        }
        XCTAssertEqual(
            tailShowsActions(TranscriptModel.build(messages: messages, midTurn: false)),
            true,
        )
        XCTAssertEqual(
            tailShowsActions(TranscriptModel.build(messages: messages, midTurn: true)),
            false,
        )
    }

    // MARK: Turn summaries (WebUI closeTurn / .block-turn-summary)

    private func summary(_ runId: String, _ paths: [String]) -> TurnSummary {
        TurnSummary(
            runId: runId, turn: 1, cancelled: nil, failed: nil,
            changes: paths.map { TurnFileChange(path: $0, created: true, edits: 1, size: nil) },
        )
    }

    private func assistant(_ id: String, _ text: String, runId: String) -> Message {
        var message = assistant(id, [.text(text)])
        message.metadata = ["run_id": runId]
        return message
    }

    func testTurnSummaryMountsAtTurnBoundaryAndTail() {
        let model = TranscriptModel.build(messages: [
            user("u1", "q1"),
            assistant("a1", "first", runId: "run_1"),
            user("u2", "q2"),
            assistant("a2", "second", runId: "run_2"),
        ], midTurn: false, turnSummaries: [
            summary("run_1", ["a.txt"]),
            summary("run_2", ["b.txt"]),
        ])
        // run_1's card sits between its last block and the next user
        // bubble; run_2's closes the transcript tail.
        XCTAssertEqual(model.rows.map(\.id), ["u1", "a1", "tsm-run_1", "u2", "a2", "tsm-run_2"])
    }

    func testTurnSummarySkippedWithoutMatchingRunIdOrFiles() {
        // No run_id metadata: no boundary, no card.
        let untagged = TranscriptModel.build(messages: [
            user("u1", "q1"),
            assistant("a1", [.text("first")]),
        ], midTurn: false, turnSummaries: [summary("run_1", ["a.txt"])])
        XCTAssertEqual(untagged.rows.map(\.id), ["u1", "a1"])

        // Empty changes: the card itself is skipped (WebUI filters
        // change-less summaries before building the map).
        let empty = TranscriptModel.build(messages: [
            user("u1", "q1"),
            assistant("a1", "first", runId: "run_1"),
        ], midTurn: false, turnSummaries: [
            TurnSummary(runId: "run_1", turn: 1, cancelled: nil, failed: nil, changes: []),
        ])
        XCTAssertEqual(empty.rows.map(\.id), ["u1", "a1"])
    }

    func testTurnSummaryEmitsOncePerRun() {
        let model = TranscriptModel.build(messages: [
            user("u1", "q1"),
            assistant("a1", "first", runId: "run_1"),
            assistant("a2", "more", runId: "run_1"),
        ], midTurn: false, turnSummaries: [summary("run_1", ["a.txt"])])
        XCTAssertEqual(model.rows.map(\.id), ["u1", "a1", "a2", "tsm-run_1"])
    }

    func testTurnSummariesCloseAtRunChangeWithoutUserMessage() {
        let model = TranscriptModel.build(messages: [
            user("u1", "q1"),
            assistant("a1", "first", runId: "run_1"),
            assistant("a2", "more", runId: "run_1"),
            assistant("a3", "second", runId: "run_2"),
        ], midTurn: false, turnSummaries: [
            summary("run_1", ["a.txt"]),
            summary("run_2", ["b.txt"]),
        ])
        XCTAssertEqual(
            model.rows.map(\.id),
            ["u1", "a1", "a2", "tsm-run_1", "a3", "tsm-run_2"],
        )
    }

    // MARK: Read-only success grouping

    private func readTool(
        _ id: String, name: String = "read_file", status: String = "success",
        content: [ContentPart] = [.text("output")], durationMs: Int64? = nil,
        error: ContentPart.ToolResult.ResultError? = nil,
    ) -> ToolRenderModel {
        let start = durationMs.map { _ in Date(timeIntervalSince1970: 1000) }
        return ToolRenderModel(item: ToolBlockItem(
            call: ContentPart.ToolCall(id: id, name: name, arguments: nil),
            result: ContentPart.ToolResult(
                callId: id, status: status, content: content, error: error,
                startedAt: start,
                finishedAt: durationMs.map { start!.addingTimeInterval(Double($0) / 1000) },
            ),
        ))
    }

    private func flatten(_ items: [TranscriptModel.Item]) -> [TranscriptModel.Item] {
        items.flatMap { item in
            if case let .toolGroup(group) = item {
                return group.tools.map { TranscriptModel.Item.tool($0) }
            }
            return [item]
        }
    }

    func testReadOnlySuccessGroupsAtTwoAndKeepsSingleton() {
        let first = readTool("c1")
        let second = readTool("c2", name: "list_dir")
        XCTAssertEqual(TranscriptModel.groupReadOnlyTools([.tool(first)]), [.tool(first)])
        let source: [TranscriptModel.Item] = [.tool(first), .tool(second)]
        let grouped = TranscriptModel.groupReadOnlyTools(source)
        guard case let .toolGroup(group) = grouped.first else { return XCTFail("expected group") }
        XCTAssertEqual(grouped.count, 1)
        XCTAssertEqual(group.id, "tool-group-c1")
        XCTAssertEqual(group.tools, [first, second])
        XCTAssertEqual(group.verbs, ["读取文件", "列出目录"])
        XCTAssertEqual(flatten(grouped), source)
        XCTAssertEqual(grouped, TranscriptModel.groupReadOnlyTools(source))
    }

    func testReadOnlyGroupCapEightPreservesOrderAndRemainder() {
        for count in [8, 9, 10, 17] {
            let source = (0 ..< count).map { TranscriptModel.Item.tool(readTool("c\($0)")) }
            let grouped = TranscriptModel.groupReadOnlyTools(source)
            XCTAssertEqual(flatten(grouped), source)
            XCTAssertEqual(grouped.count, (count + 7) / 8)
            for item in grouped {
                if case let .toolGroup(group) = item {
                    XCTAssertTrue((2 ... 8).contains(group.tools.count))
                }
            }
            if count % 8 == 1 {
                XCTAssertEqual(grouped.last, source.last)
            }
        }
    }

    func testEveryVisibleContentKindBreaksToolGroups() {
        let boundaries: [TranscriptModel.Item] = [
            .markdown("answer"),
            .reasoning(ContentPart.Reasoning(text: "thinking", redacted: nil, durationMs: nil)),
            .image(ContentPart.ImageContent(mediaType: "image/png", data: "image")),
            .artifact(ContentPart.Artifact(id: "art", size: 1, mediaType: "text/plain")),
        ]
        for boundary in boundaries {
            let source: [TranscriptModel.Item] = [
                .tool(readTool("c1")), .tool(readTool("c2")), boundary,
                .tool(readTool("c3")), .tool(readTool("c4")),
            ]
            let grouped = TranscriptModel.groupReadOnlyTools(source)
            XCTAssertEqual(grouped.count, 3)
            XCTAssertEqual(grouped[1], boundary)
            XCTAssertEqual(flatten(grouped), source)
        }
    }

    func testRunningFailedCancelledAndUnknownSuccessAliasesStayUngrouped() {
        var tools = ["failed", "cancelled", "running", "ok", "done", "unknown"].map {
            readTool("c-\($0)", status: $0)
        }
        tools.append(ToolRenderModel(item: ToolBlockItem(
            call: ContentPart.ToolCall(id: "running", name: "read_file", arguments: nil), result: nil,
        )))
        tools.append(readTool("error", error: .init(code: "error", message: "")))
        var live = ToolCallState(id: "live", name: "read_file")
        live.status = .success
        tools.append(ToolRenderModel(live: live))
        for tool in tools {
            let source: [TranscriptModel.Item] = [.tool(readTool("first")), .tool(tool), .tool(readTool("last"))]
            XCTAssertFalse(tool.canGroupReadOnlySuccess)
            XCTAssertEqual(TranscriptModel.groupReadOnlyTools(source), source)
        }
    }

    func testOnlyExactWhitelistNamesAreEligible() {
        let allowed = ["read_file", "list_dir", "glob", "grep", "search", "search_text", "web_fetch",
                       "web_search", "kb_search", "kb_read", "read_skill"]
        for name in allowed {
            XCTAssertTrue(readTool(name, name: name).canGroupReadOnlySuccess, name)
        }
        let excluded = ["edit", "write", "run_cmd", "update_plan", "delegate_task", "resource",
                        "read_skill_resource", "mcp__read_file", "Read_file", "read_file_extra"]
        for name in excluded {
            XCTAssertFalse(readTool(name, name: name).canGroupReadOnlySuccess, name)
        }
    }

    func testRichResultsErrorsAttachmentsAndDiffNeverGroup() {
        var hiddenArtifact = ContentPart.Artifact(id: "hidden", size: 1, mediaType: "text/plain")
        hiddenArtifact.modelOnly = true
        let artifact = ContentPart.Artifact(id: "art", size: 1, mediaType: "text/plain")
        let image = ContentPart.ImageContent(mediaType: "image/png", data: "image")
        var attachment = readTool("attachment")
        attachment.outputAttachments = [.init(name: "stdout", artifact: artifact)]
        var diff = readTool("diff")
        diff.diff = "+ rich"
        var error = readTool("error")
        error.errorMessage = ""
        let tools = [
            readTool("image", content: [.image(image)]),
            readTool("artifact", content: [.artifact(artifact)]),
            readTool("hidden", content: [.artifact(hiddenArtifact)]),
            readTool("both", content: [.image(image), .artifact(artifact)]),
            attachment, diff, error,
        ]
        for tool in tools {
            XCTAssertFalse(tool.canGroupReadOnlySuccess)
            let source: [TranscriptModel.Item] = [.tool(readTool("first")), .tool(tool), .tool(readTool("last"))]
            XCTAssertEqual(TranscriptModel.groupReadOnlyTools(source), source)
        }
    }

    func testGroupDurationIsSumOnlyWhenAllDefinedAndVerbsDeduplicate() {
        let first = readTool("c1", name: "grep", durationMs: 250)
        let second = readTool("c2", name: "search_text", durationMs: 750)
        let group = ToolGroupModel(tools: [first, second])
        XCTAssertEqual(group.combinedDurationMs, 1000)
        XCTAssertEqual(group.verbs, ["搜索内容"])
        XCTAssertNil(ToolGroupModel(tools: [first, readTool("missing")]).combinedDurationMs)
        var overflowing = first
        overflowing.durationMs = Int64.max
        XCTAssertNil(ToolGroupModel(tools: [overflowing, second]).combinedDurationMs)
    }

    func testBuildGroupsWithinMessageAndDoesNotMutateSource() {
        let messages = [assistant("a", [call("c1"), call("c2"), result("c1"), result("c2")])]
        let before = messages
        let model = TranscriptModel.build(messages: messages, midTurn: false)
        guard case let .message(row) = model.rows.first,
              case let .toolGroup(group) = row.items.first else { return XCTFail("expected history group") }
        XCTAssertEqual(row.message, messages[0])
        XCTAssertEqual(group.tools.map(\.callId), ["c1", "c2"])
        XCTAssertEqual(messages, before)
        XCTAssertEqual(model, TranscriptModel.build(messages: messages, midTurn: false))
    }

    func testMessageRunUserSystemAndSummaryBoundariesRemainIntact() {
        var first = assistant("a1", [call("c1"), result("c1")])
        first.metadata = ["run_id": "run1"]
        var second = assistant("a2", [call("c2"), result("c2")])
        second.metadata = ["run_id": "run2"]
        let system = Message(id: "system", role: .system, status: .final, parts: [.text("notice")], createdAt: nil)
        let model = TranscriptModel.build(messages: [first, second, system, user("u", "next")], midTurn: false,
                                          turnSummaries: [summary("run1", ["file"])])
        XCTAssertEqual(model.rows.map(\.id), ["a1", "tsm-run1", "a2", "system", "u"])
        for row in model.rows {
            if case let .message(message) = row {
                XCTAssertFalse(message.items.contains {
                    if case .toolGroup = $0 {
                        return true
                    }; return false
                })
            }
        }
    }

    func testInterruptedAndActionRowsKeepIndividualTools() {
        let interrupted = Message(
            id: "interrupted", role: .assistant, status: .interrupted,
            parts: [call("c1"), call("c2"), result("c1"), result("c2")], createdAt: nil,
        )
        let action = assistant("action", [.text("answer"), call("c3"), call("c4"), result("c3"), result("c4")])
        let model = TranscriptModel.build(messages: [interrupted, action], midTurn: false)
        for row in model.rows {
            guard case let .message(message) = row else { return XCTFail("expected message") }
            XCTAssertFalse(message.items.contains {
                if case .toolGroup = $0 {
                    return true
                }; return false
            })
        }
        guard case let .message(last) = model.rows.last else { return XCTFail("expected action row") }
        XCTAssertTrue(last.showActions)
    }

    func testInvisibleTextAndArtifactPartsStillBreakGrouping() {
        var artifact = ContentPart.Artifact(id: "hidden", size: 1, mediaType: "text/plain")
        artifact.modelOnly = true
        for boundary in [ContentPart.text(" \n"), .artifact(artifact)] {
            let model = TranscriptModel.build(messages: [assistant("a", [
                call("c1"), boundary, call("c2"), result("c1"), result("c2"),
            ])], midTurn: false)
            guard case let .message(row) = model.rows.first else { return XCTFail("expected row") }
            XCTAssertEqual(row.items.count, 2)
            XCTAssertFalse(row.items.contains {
                if case .toolGroup = $0 {
                    return true
                }; return false
            })
        }
    }

    func testMidTurnGroupsPastHistoryButNotCurrentPersistedFinalSegments() {
        let messages = [
            user("past-user", "past"),
            assistant("past", [call("p1"), call("p2"), result("p1"), result("p2")]),
            user("current-user", "current"),
            assistant("current", [call("c1"), call("c2"), result("c1"), result("c2")]),
            assistant("current-later", [call("c3"), call("c4"), result("c3"), result("c4")]),
        ]
        let active = TranscriptModel.build(messages: messages, midTurn: true)
        let settled = TranscriptModel.build(messages: messages, midTurn: false)
        for (index, id) in [(1, "past"), (3, "current"), (4, "current-later")] {
            guard case let .message(activeRow) = active.rows[index],
                  case let .message(settledRow) = settled.rows[index],
                  case .toolGroup = settledRow.items.first else { return XCTFail("expected settled group") }
            XCTAssertEqual(activeRow.message.id, id)
            XCTAssertEqual(flatten(activeRow.items), flatten(settledRow.items))
            if id == "past" {
                XCTAssertEqual(activeRow, settledRow)
            } else {
                XCTAssertEqual(activeRow.items.count, 2)
                for item in activeRow.items {
                    guard case .tool = item else { return XCTFail("active tool must remain visible") }
                }
            }
        }
    }

    func testIndexedNextAssistantPreservesNilRunAndTrailingUserBoundaries() {
        let messages = [
            runMessage("first", [.text("first")]),
            user("boundary", "next"),
            assistant("no-run", [.text("legacy")]),
            runMessage("later", [.text("later")]),
            user("tail1", "next"), user("tail2", "next"),
        ]
        let model = TranscriptModel.build(
            messages: messages, midTurn: false, turnSummaries: [summary("r", ["file"])],
        )
        // The nil-run assistant is the immediate next assistant: do not skip it
        // and incorrectly treat the user boundary as a same-run steer.
        XCTAssertEqual(model.rows.map(\.id), ["first", "tsm-r", "boundary", "no-run", "later", "tail1", "tail2"])
        let onlyUsers = (0 ..< 1000).map { user("u\($0)", "next") }
        XCTAssertEqual(TranscriptModel.build(messages: onlyUsers, midTurn: false).rows.map(\.id), onlyUsers.map(\.id))
    }

    func testMidTurnWithoutUserBoundaryKeepsAllToolsVisible() {
        let messages = [assistant("a", [call("c1"), call("c2"), result("c1"), result("c2")])]
        let model = TranscriptModel.build(messages: messages, midTurn: true)
        guard case let .message(row) = model.rows.first else { return XCTFail("expected row") }
        XCTAssertEqual(row.items.count, 2)
        for item in row.items {
            guard case .tool = item else { return XCTFail("active tool must remain visible") }
        }
    }

    func testTraceToolLookupFindsGroupedAndIndividualCallsWithoutChangingIdentity() {
        let model = TranscriptModel.build(messages: [assistant("a", [
            call("c1"), call("c2"), result("c1"), result("c2"),
            call("edit", name: "edit"), result("edit"),
        ])], midTurn: true)
        // Put the same source into a finished earlier turn so grouping is enabled.
        guard case let .message(source) = model.rows.first else { return XCTFail("expected row") }
        let grouped = TranscriptModel.build(messages: [source.message, user("next", "next")], midTurn: true)
        guard case let .message(row) = grouped.rows.first,
              case let .toolGroup(group) = row.items.first else { return XCTFail("expected group") }
        let identity = group.id
        XCTAssertTrue(row.containsTool(callId: "c1"))
        XCTAssertTrue(row.containsTool(callId: "c2"))
        XCTAssertTrue(row.containsTool(callId: "edit"))
        XCTAssertFalse(row.containsTool(callId: "missing"))
        XCTAssertTrue(group.containsTool(callId: "c2"))
        XCTAssertFalse(group.containsTool(callId: "edit"))
        XCTAssertFalse(group.containsTool(callId: nil))
        XCTAssertEqual(group.id, identity)
        XCTAssertEqual(row.message, source.message)
        for callId in ["c1", "c2", "edit"] {
            XCTAssertEqual(grouped.toolLocation(callId: callId), TranscriptModel.ToolLocation(
                rowId: "a", scrollId: ToolRevealRequest.scrollId(callId: callId, rowId: "a"),
            ))
        }
        XCTAssertNil(grouped.toolLocation(callId: "missing"))
        XCTAssertNotEqual(grouped.toolLocation(callId: "c1"), grouped.toolLocation(callId: "c2"))
    }

    func testToolLocationDisambiguatesReusedCallIDsAcrossRuns() throws {
        let model = TranscriptModel.build(messages: [
            runMessage("a1", [call("same"), result("same")], run: "r1"),
            runMessage("a2", [call("same"), result("same")], run: "r2"),
        ], midTurn: false)
        let first = try XCTUnwrap(model.toolLocation(callId: "same", runId: "r1"))
        let second = try XCTUnwrap(model.toolLocation(callId: "same", runId: "r2"))
        XCTAssertEqual(first.rowId, "a1")
        XCTAssertEqual(second.rowId, "a2")
        XCTAssertNotEqual(first.scrollId, second.scrollId)
        XCTAssertNotEqual(second.scrollId, ToolRevealRequest.scrollId(callId: "same"))
        XCTAssertNil(model.toolLocation(callId: "same", runId: "other"))
    }

    func testMessageRowEqualityIncludesRevealTarget() {
        let source = assistant("a", [call("c1"), call("c2"), result("c1"), result("c2")])
        let model = TranscriptModel.build(messages: [source], midTurn: false)
        guard case let .message(row) = model.rows.first else { return XCTFail("expected row") }
        let plain = MessageRow(row: row)
        let request = ToolRevealRequest(callId: "c2", sequence: 1, rowId: "a")
        let targeted = MessageRow(row: row, toolRevealRequest: request)
        XCTAssertNotEqual(plain, targeted)
        XCTAssertEqual(targeted, MessageRow(row: row, toolRevealRequest: request))
        XCTAssertNotEqual(targeted, MessageRow(
            row: row, toolRevealRequest: ToolRevealRequest(callId: "c1", sequence: 1, rowId: "a"),
        ))
        // A repeated locate invalidates equality even for the same call.
        XCTAssertNotEqual(targeted, MessageRow(
            row: row, toolRevealRequest: ToolRevealRequest(callId: "c2", sequence: 2, rowId: "a"),
        ))
    }

    func testCurrentModelReferenceDoesNotMislabelBareSnapshotModel() {
        XCTAssertEqual(currentModelReference(provider: "p", model: "actual", defaultRef: "q/default"), "p/actual")
        XCTAssertEqual(currentModelReference(provider: "", model: "actual", defaultRef: "q/default"), "actual")
        // Even matching names cannot identify a provider unambiguously.
        XCTAssertEqual(currentModelReference(provider: "", model: "default", defaultRef: "q/default"), "default")
        XCTAssertEqual(currentModelReference(provider: "", model: "actual", defaultRef: nil), "actual")
        XCTAssertEqual(currentModelReference(provider: "", model: "", defaultRef: "q/default"), "q/default")
        XCTAssertEqual(currentModelReference(provider: "", model: "", defaultRef: nil), "")
    }

    func testMarkdownHeadingScaleMatchesDesignContract() {
        XCTAssertEqual((1 ... 6).map(markdownHeadingSize), [22, 18, 16, 15, 15, 15])
    }

    // MARK: ToolRenderModel

    func testStatusMappingAndDuration() {
        let started = Date(timeIntervalSince1970: 1000)
        let finished = started.addingTimeInterval(1.25)
        let item = ToolBlockItem(
            call: ContentPart.ToolCall(id: "c", name: "run_cmd", arguments: nil),
            result: ContentPart.ToolResult(
                callId: "c", status: "timeout",
                content: nil, error: nil,
                startedAt: started, finishedAt: finished,
            ),
        )
        let model = ToolRenderModel(item: item)
        XCTAssertEqual(model.status, .failed)
        XCTAssertEqual(model.durationMs, 1250)

        let pending = ToolRenderModel(item: ToolBlockItem(
            call: ContentPart.ToolCall(id: "c", name: "run_cmd", arguments: nil),
            result: nil,
        ))
        XCTAssertEqual(pending.status, .pending)
    }

    func testDeniedApprovalDoesNotHideAnActualCommandFailureOrDuplicateItsDiagnostic() throws {
        let denial = try LoomJSON.decoder.decode(ApprovalResolvedPayload.self, from: Data(#"{"approval_id":"a","call_id":"cmd","reviewer":"auto_review","decision":"deny","reason":"Outside scope"}"#.utf8))
        var state = ToolCallState(id: "cmd", name: "run_cmd", status: .error)
        state.durationMs = 3
        state.errorCode = "permission_denied"
        state.errorMessage = "Not executed"
        state.preview = "Not executed"
        let blocked = ToolRenderModel(live: state)
        XCTAssertEqual(blocked.displayStatus, .permissionBlocked)
        XCTAssertNil(blocked.executionDurationMs)
        XCTAssertNil(blocked.distinctOutput)
        XCTAssertEqual(blocked.fullOutput, "Not executed")

        var denied = blocked
        denied.approvals.results = [denial]
        let summary = try ProcessSummary(tools: [XCTUnwrap(denied.processSummaryEntry)], durationMs: nil)
        XCTAssertEqual(summary.issueLabel, "1 次审批拒绝")
        XCTAssertEqual(denied.displayStatus, .approvalDenied)

        state.errorCode = "execution_failed"
        state.preview = #"{"stdout":"","stderr":"file unavailable","exit_code":1}"#
        var failed = ToolRenderModel(live: state)
        failed.approvals.results = [denial]
        XCTAssertEqual(failed.displayStatus, .failed)
        XCTAssertEqual(failed.executionDurationMs, 3)
        XCTAssertTrue(failed.distinctOutput?.contains("file unavailable") == true)
    }

    func testLiveIssueSummaryPrefersTerminalHistoryAndPreservesFailureDeliverables() {
        let pdf = ContentPart.Artifact(id: "report", size: 10, mediaType: "application/pdf")
        let snapshot = TranscriptModel.build(messages: [
            runMessage("saved", [call("shared")]),
            runMessage("failure", [call("with-output"), richResult("with-output", [.artifact(pdf)], status: "error")]),
        ], midTurn: true, activeRunId: "r")
        let compact = TranscriptModel.ProcessRowModel(id: "process-r", runId: "r", expanded: false, isLive: true)
        let rows = snapshot.projectedRows(expandedRuns: [], currentProcess: compact)
        XCTAssertEqual(rows.map(\.id), ["process-r", "failure"])
        guard case let .message(row) = rows.last, case let .toolDelivery(output) = row.items.first else {
            return XCTFail("failed tool's deliverable should survive without its log")
        }
        XCTAssertEqual(output.deliveryArtifacts, [pdf])
        var draft = DraftTurn()
        draft.upsertTool(ToolCallState(id: "shared", name: "read_file", status: .error))
        draft.upsertTool(ToolCallState(id: "with-output", name: "read_file", status: .running))
        XCTAssertTrue(draft.visibleSegments(showingProcess: false).isEmpty)
        let summary = ProcessSummary.merge(saved: snapshot.currentProcessTools, draft: draft.processTools, durationMs: nil)
        XCTAssertEqual(summary.issues.map(\.id), ["shared", "with-output"])
        XCTAssertEqual(summary.issueLabel, "2 次执行失败")
    }

    func testEditArgsProduceUnifiedDiffWithPathHeader() {
        let args: JSONValue = .object([
            "path": .string("src/main.swift"),
            "old_string": .string("let a = 1\nlet b = 2\n"),
            "new_string": .string("let a = 1\nlet b = 3\n"),
        ])
        let model = ToolRenderModel(item: ToolBlockItem(
            call: ContentPart.ToolCall(id: "c", name: "edit", arguments: args),
            result: nil,
        ))
        let diff = try? XCTUnwrap(model.diff)
        XCTAssertTrue(diff?.hasPrefix("+++ b/src/main.swift\n") == true)
        XCTAssertTrue(diff?.contains("- let b = 2") == true)
        XCTAssertTrue(diff?.contains("+ let b = 3") == true)
        // The memoized path returns the identical rendering.
        let again = ToolRenderModel(item: ToolBlockItem(
            call: ContentPart.ToolCall(id: "c", name: "edit", arguments: args),
            result: nil,
        ))
        XCTAssertEqual(again.diff, model.diff)
    }

    func testWriteArgsProducePureAdditionDiff() {
        let args: JSONValue = .object([
            "path": .string("new.txt"),
            "content": .string("hello\nworld\n"),
        ])
        let model = ToolRenderModel(item: ToolBlockItem(
            call: ContentPart.ToolCall(id: "c", name: "write", arguments: args),
            result: nil,
        ))
        XCTAssertEqual(model.diff, "+++ b/new.txt\n+ hello\n+ world")
    }

    // MARK: parseDiff

    func testParseDiffCountsAndFileLabel() {
        let parsed = parseDiff("+++ b/f.txt\n  ctx\n- old\n+ new\n+ more")
        XCTAssertEqual(parsed.file, "f.txt")
        XCTAssertEqual(parsed.adds, 2)
        XCTAssertEqual(parsed.dels, 1)
        XCTAssertEqual(parsed.lines.count, 4)
        XCTAssertEqual(parsed.lines[0].kind, .ctx)
        XCTAssertEqual(parsed.lines[1].kind, .del)
        XCTAssertEqual(parsed.lines[1].sign, "−")
        XCTAssertEqual(parsed.lines[2].kind, .add)
    }

    func testDiffDistinguishesOmittedContextFromLiteralDots() {
        let parsed = parseDiff("+++ b/f.txt\n+...\n ...\n...\n-...")
        XCTAssertEqual(parsed.lines.map(\.kind), [.add, .ctx, .omitted, .del])
        XCTAssertEqual(parsed.lines.map(\.text), ["...", "...", "...", "..."])
        XCTAssertEqual(parsed.adds, 1)
        XCTAssertEqual(parsed.dels, 1)
    }

    func testDiffParseCacheReturnsConsistentResults() {
        let text = "+ a\n+ b"
        XCTAssertEqual(DiffParseCache.parse(text).lines.count, parseDiff(text).lines.count)
    }

    // MARK: Command output / attachment merging

    func testRunCmdHistoryMergesOnlyMatchingOutputArtifacts() {
        let stdout = ContentPart.Artifact(id: "stdout-id", size: 738, mediaType: "text/plain")
        let unrelated = ContentPart.Artifact(id: "other-id", size: 12, mediaType: "text/plain")
        let payload = """
        {"stdout":"first\\nsecond","stderr":"","exit_code":0,"stdout_artifact":{"id":"stdout-id","size":738}}
        """
        let result = ContentPart.ToolResult(
            callId: "cmd", status: "success",
            content: [.text(payload), .artifact(stdout), .artifact(unrelated)],
            error: nil, startedAt: nil, finishedAt: nil,
        )
        let model = ToolRenderModel(item: ToolBlockItem(
            call: ContentPart.ToolCall(id: "cmd", name: "run_cmd", arguments: nil), result: result,
        ))
        XCTAssertTrue(model.output?.contains("first\nsecond") == true)
        XCTAssertFalse(model.output?.contains("\\n") == true)
        XCTAssertEqual(model.outputAttachments.map(\.name), ["stdout"])
        XCTAssertEqual(model.outputAttachments.first?.artifact.id, stdout.id)
        XCTAssertEqual(model.artifacts.map(\.id), [unrelated.id])
        XCTAssertEqual(model.output, "stdout:\nfirst\nsecond\n\n退出码：0")
        XCTAssertEqual(model.fullOutput, "stdout:\nfirst\nsecond\n\nexit code: 0")
    }

    func testRunCmdLiveCompleteJSONMergesBothStreams() {
        var state = ToolCallState(id: "cmd", name: "run_cmd")
        state.preview = """
        {"stdout":"ok","stderr":"warning","stdout_artifact":{"id":"out"},"stderr_artifact":{"id":"err"},"stdout_preview_truncated":true}
        """
        state.artifacts = [
            ContentPart.Artifact(id: "out", size: 120, mediaType: "text/plain"),
            ContentPart.Artifact(id: "err", size: 8, mediaType: "text/plain"),
        ]
        let model = ToolRenderModel(live: state)
        XCTAssertEqual(model.outputAttachments.map(\.name), ["stdout", "stderr"])
        XCTAssertTrue(model.artifacts.isEmpty)
        XCTAssertTrue(model.commandOutputFormatted)
        XCTAssertTrue(model.commandOutputTruncated)
        XCTAssertEqual(model.output, "stdout（预览已截断）:\nok\n\nstderr:\nwarning")
        XCTAssertEqual(model.fullOutput, "stdout (preview truncated):\nok\n\nstderr:\nwarning")
    }

    func testRunCmdLiveTruncatedJSONPreservesPreviewAndArtifact() {
        var state = ToolCallState(id: "cmd", name: "run_cmd")
        state.preview = "{\"stdout\":\"partial"
        state.artifacts = [ContentPart.Artifact(id: "stdout-id", size: 738, mediaType: "text/plain")]
        let model = ToolRenderModel(live: state)
        XCTAssertEqual(model.output, state.preview)
        XCTAssertTrue(model.outputAttachments.isEmpty)
        XCTAssertEqual(model.artifacts.map(\.id), ["stdout-id"])
    }

    // MARK: Live conversion

    func testLiveToolCallStateConvertsToSameShape() {
        var state = ToolCallState(id: "c", name: "edit")
        state.target = "f.swift"
        state.status = .success
        state.durationMs = 42
        state.preview = "preview output"
        let model = ToolRenderModel(live: state)
        XCTAssertEqual(model.name, "edit")
        XCTAssertEqual(model.target, "f.swift")
        XCTAssertEqual(model.status, .success)
        XCTAssertEqual(model.durationMs, 42)
        XCTAssertEqual(model.output, "preview output")
        XCTAssertEqual(model.fullOutput, "preview output")
    }
}
