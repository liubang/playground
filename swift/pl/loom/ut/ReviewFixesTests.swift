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
import SwiftUI
import XCTest

private final class ReviewFixesURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    private static var capturedURLs: [String] = []

    static func reset(_ next: ((URLRequest) throws -> (HTTPURLResponse, Data))? = nil) {
        lock.lock()
        handler = next
        capturedURLs = []
        lock.unlock()
    }

    static var urls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return capturedURLs
    }

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.lock.lock()
        if let raw = request.url?.absoluteString {
            Self.capturedURLs.append(raw)
        }
        let current = Self.handler
        Self.lock.unlock()
        guard let current else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try current(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
final class ReviewFixesTests: XCTestCase {
    private func makeMockAPI() throws -> (APIClient, URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReviewFixesURLProtocol.self]
        let session = URLSession(configuration: config)
        let api = try APIClient(
            baseURL: XCTUnwrap(URL(string: "http://127.0.0.1:7680")),
            token: "tok",
            session: session,
        )
        return (api, session)
    }

    private func makePNGData() throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0,
        ))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func makeTIFFData() throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0,
        ))
        return try XCTUnwrap(rep.representation(using: .tiff, properties: [:]))
    }

    // MARK: - 1. Composer pasteboard: Finder non-image file icon TIFF must not import as image

    func testFinderNonImageFileWithIconTIFFDoesNotImportAsImage() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let swiftFile = dir.appendingPathComponent("App.swift")
        try "let x = 1\n".write(to: swiftFile, atomically: true, encoding: .utf8)
        let iconTIFF = try makeTIFFData()

        // Simulate Finder copying a .swift file: one item carrying .fileURL, .string, and public.tiff icon.
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString(swiftFile.absoluteString, forType: .fileURL)
        item.setString("App.swift", forType: .string)
        item.setData(iconTIFF, forType: .tiff)
        XCTAssertTrue(pb.writeObjects([item]))

        XCTAssertFalse(ComposerImagePasteboard.containsImages(pb))
        XCTAssertTrue(ComposerImagePasteboard.sources(pb).isEmpty)

        // Contrast: a real image file URL still imports as .file(url).
        let pngFile = dir.appendingPathComponent("shot.png")
        try makePNGData().write(to: pngFile)
        pb.clearContents()
        let imgItem = NSPasteboardItem()
        imgItem.setString(pngFile.absoluteString, forType: .fileURL)
        imgItem.setData(iconTIFF, forType: .tiff)
        XCTAssertTrue(pb.writeObjects([imgItem]))

        XCTAssertTrue(ComposerImagePasteboard.containsImages(pb))
        let sources = ComposerImagePasteboard.sources(pb)
        XCTAssertEqual(sources.count, 1)
        if case let .file(url) = sources.first {
            XCTAssertEqual(url.lastPathComponent, "shot.png")
        } else {
            XCTFail("expected .file source for real PNG file URL")
        }
    }

    // MARK: - 2. Approval failure after pause() (session switch) releases submission lock

    func testApprovalFailureAfterPauseReleasesSubmissionLock() async throws {
        let (api, session) = try makeMockAPI()
        defer { session.invalidateAndCancel() }
        let approvalJSON = #"""
        {"kind":"approval","id":"a1","approval":{"approval_id":"a1","call_id":"c1","tool_name":"run_cmd","description":"echo hi","risk":2,"args_hash":"h1"}}
        """#
        let snapBody = #"{"state":"awaiting_approval","session_id":"s","model_name":"test","turn_count":1,"event_seq":1,"pending_requests":[\#(approvalJSON)]}"#
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:7680"))
        var failApproval: CheckedContinuation<Void, Never>?

        ReviewFixesURLProtocol.reset { request in
            if request.url?.path.hasSuffix("/snapshot") == true {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(snapBody.utf8))
            }
            // Block the approval POST briefly so pause() runs while in-flight.
            let sema = DispatchSemaphore(value: 0)
            Task { @MainActor in
                await withCheckedContinuation { cont in
                    failApproval = cont
                }
                sema.signal()
            }
            sema.wait()
            return (
                HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!,
                Data(#"{"error":{"code":"internal","message":"boom"}}"#.utf8),
            )
        }
        defer { ReviewFixesURLProtocol.reset() }

        let store = SessionStore(sessionId: "s", api: api)
        await store.refresh()
        let approval = try XCTUnwrap(store.pendingApprovals.first)

        let task = Task { await store.resolveApproval(approval, decision: .allow) }
        for _ in 0 ..< 50 where failApproval == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.resolvingApprovalIds, ["a1"])

        // Switch away to another session (bumps loopEpoch) before POST fails.
        store.pause()
        failApproval?.resume()
        await task.value

        // Lock must be released so switching back does not permanently deadlock the card.
        XCTAssertTrue(store.resolvingApprovalIds.isEmpty)
        XCTAssertNil(store.lastError)
    }

    // MARK: - 3. DraftTurn.completeResponse preserves DraftText UUID

    func testDraftTurnCompleteResponsePreservesTextSegmentID() {
        var draft = DraftTurn()
        draft.appendText("hello ")
        draft.appendText("world")
        XCTAssertEqual(draft.segments.count, 1)
        let originalID = draft.segments[0].id

        draft.completeResponse(canonicalText: "hello world!")
        XCTAssertEqual(draft.segments.count, 1)
        XCTAssertEqual(draft.segments[0].id, originalID)
        if case let .text(text) = draft.segments[0] {
            XCTAssertEqual(text.text, "hello world!")
            XCTAssertFalse(text.live)
        } else {
            XCTFail("expected text segment")
        }
    }

    // MARK: - 4. Question draft survives resync & stale cancelled feedback clears on new turn

    func testQuestionDraftSurvivesResyncAndStaleCancelClearsOnNewTurn() async throws {
        let (api, session) = try makeMockAPI()
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:7680"))
        let question = #"{"kind":"question","id":"q1","question":{"id":"q1","text":"Pick one","options":[{"label":"A"}]}}"#
        let snap1 = #"{"state":"running","session_id":"s","model_name":"test","turn_count":1,"turn_id":"t1","event_seq":1,"pending_requests":[\#(question)]}"#
        let snap2 = #"{"state":"idle","session_id":"s","model_name":"test","turn_count":2,"event_seq":10,"pending_requests":[]}"#

        var currentSnap = snap1
        ReviewFixesURLProtocol.reset { _ in
            (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(currentSnap.utf8))
        }
        defer { ReviewFixesURLProtocol.reset() }

        let store = SessionStore(sessionId: "s", api: api)
        await store.refresh()
        let q = try XCTUnwrap(store.pendingQuestions.first)
        store.setQuestionDraft(QuestionAnswerDraft(selected: ["A"], customText: "unsent note"), for: q)

        // Simulate snapshot refresh with same pending question.
        await store.refresh()
        XCTAssertEqual(store.questionDrafts[q.id]?.customText, "unsent note")
        XCTAssertEqual(store.questionDrafts[q.id]?.selected, ["A"])

        // Turn 2 completes while away: stale feedback does not leak onto newer turn.
        currentSnap = snap2
        await store.refresh()
        XCTAssertEqual(store.turnCount, 2)
        XCTAssertNil(store.turnFeedback)
    }

    // MARK: - 5. Markdown CRLF, loom-image link stripping, bold-italic, and fence metadata highlighting

    func testMarkdownCRLFAndInlineAndFenceMetadata() {
        let crlf = "Heading\r\n\r\n| A | B |\r\n| --- | --- |\r\n| 1 | 2 |\r\n\r\n---\r\n"
        let blocks = MarkdownText.splitBlocks(crlf)
        XCTAssertTrue(blocks.contains {
            if case .table = $0 {
                return true
            }
            return false
        })
        XCTAssertTrue(blocks.contains {
            if case .rule = $0 {
                return true
            }
            return false
        })

        let rendered = renderInlineMarkdown("See [img](loom-image:art-1) and ***both***", size: 15)
        for run in rendered.runs {
            XCTAssertNotEqual(run.link?.scheme, "loom-image")
        }

        XCTAssertEqual(SyntaxHighlighter.normalizedLanguage(#"swift title="Demo.swift""#), "swift")
        XCTAssertEqual(SyntaxHighlighter.normalizedLanguage("ts:linenos"), "typescript")
        XCTAssertEqual(SyntaxHighlighter.normalizedLanguage("c++ foo=bar"), "cpp")
        XCTAssertNil(SyntaxHighlighter.normalizedLanguage("plain title=note"))
        XCTAssertNil(SyntaxHighlighter.normalizedLanguage("   "))
        XCTAssertNil(SyntaxHighlighter.normalizedLanguage(":::"))
    }

    // MARK: - 6. APIClient encodes '+' in query parameters for Go url.QueryUnescape

    func testAPIClientEncodesPlusInQueryParams() async throws {
        let (api, session) = try makeMockAPI()
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:7680"))
        ReviewFixesURLProtocol.reset { _ in
            (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"workspace_id":"ws1","path":"c++/main.cpp","entries":[],"truncated":false}"#.utf8),
            )
        }
        defer { ReviewFixesURLProtocol.reset() }

        _ = try await api.workspaceFiles("ws1", path: "c++/main.cpp")
        let captured = try XCTUnwrap(ReviewFixesURLProtocol.urls.first)
        XCTAssertTrue(captured.contains("c%2B%2B"), "Expected + encoded as %2B in \(captured)")
    }

    // MARK: - 7. EventStreamClient does not permanently disable WS on transient failures

    func testEventStreamClientWSDowngradePolicy() throws {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:7680"))
        XCTAssertFalse(EventStreamClient.shouldPermanentlyDisableWS(response: nil))
        XCTAssertFalse(EventStreamClient.shouldPermanentlyDisableWS(
            response: HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil),
        ))
        XCTAssertFalse(EventStreamClient.shouldPermanentlyDisableWS(
            response: HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: nil),
        ))
        XCTAssertFalse(EventStreamClient.shouldPermanentlyDisableWS(
            response: HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil),
        ))
        XCTAssertTrue(EventStreamClient.shouldPermanentlyDisableWS(
            response: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil),
        ))
        XCTAssertTrue(EventStreamClient.shouldPermanentlyDisableWS(
            response: HTTPURLResponse(url: url, statusCode: 405, httpVersion: nil, headerFields: nil),
        ))
        XCTAssertTrue(EventStreamClient.shouldPermanentlyDisableWS(
            response: HTTPURLResponse(url: url, statusCode: 501, httpVersion: nil, headerFields: nil),
        ))
    }

    // MARK: - 8. AppState preserves saved remote server addresses

    func testAppStateBundledLocalAddressDetection() {
        XCTAssertTrue(AppState.isBundledLocalAddress(""))
        XCTAssertTrue(AppState.isBundledLocalAddress("  "))
        XCTAssertTrue(AppState.isBundledLocalAddress("http://127.0.0.1:7680"))
        XCTAssertTrue(AppState.isBundledLocalAddress("http://127.0.0.1:7680/"))
        XCTAssertFalse(AppState.isBundledLocalAddress("https://loom.corp.example:8443"))
        XCTAssertFalse(AppState.isBundledLocalAddress("http://127.0.0.1:9999"))
    }

    // MARK: - 9. Settings: tools.path_extra clearing, CRLF listText, MCP no-op dirty guard, rename rollback

    func testSettingsToolsPathExtraCanBeClearedAndCRLFNormalized() {
        XCTAssertTrue(knownTopKeys.contains("tools"))
        let orig: [String: JSONValue] = [
            "tools": .object(["path_extra": .array([.string("/opt/bin")])]),
            "custom_ext": .string("keep-me"),
        ]
        var cfg: [String: JSONValue] = [:]
        preserveUnmanaged(&cfg, orig: orig)
        XCTAssertNil(cfg["tools"], "Cleared managed tools.path_extra must not be resurrected by preserveUnmanaged")
        XCTAssertEqual(cfg["custom_ext"], .string("keep-me"))

        XCTAssertEqual(mcpListTextItems("read_file\r\nwrite_file\r\n"), ["read_file", "write_file"])

        var collected: [String: JSONValue] = [:]
        let spec = FieldSpec("tools.path_extra", type: .listText)
        collectValue(spec, .text("/a\r\n/b\r\n"), into: &collected)
        XCTAssertEqual(getPath(collected, "tools.path_extra"), .array([.string("/a"), .string("/b")]))
    }

    func testSettingsMcpAutoReviewNoOpDoesNotMarkDirtyAndRenameRollsBackOnInvalidSave() async throws {
        let (api, session) = try makeMockAPI()
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:7680"))
        let cfgJSON = #"""
        {
          "path": "/tmp/config.yaml",
          "exists": true,
          "revision": "rev-1",
          "config": {
            "default": "deepseek/chat",
            "providers": [{"name": "deepseek", "type": "openai", "base_url": "https://api.deepseek.com", "models": [{"name": "chat"}]}],
            "mcp_servers": {"fs": {"command": "mcp-fs", "auto_review_tools": ["read"]}}
          }
        }
        """#
        ReviewFixesURLProtocol.reset { request in
            if request.url?.path.hasSuffix("/config") == true {
                if request.httpMethod == "PUT" {
                    return (
                        HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!,
                        Data(#"{"error":{"code":"internal","message":"save failed"}}"#.utf8),
                    )
                }
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(cfgJSON.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("[]".utf8))
        }
        defer { ReviewFixesURLProtocol.reset() }

        let store = SettingsStore(api: api)
        await store.load()
        XCTAssertFalse(store.dirty)

        // Selecting an already-selected MCP tool set must not mark Settings dirty.
        let mcpId = try XCTUnwrap(store.draft.mcpServers.first?.id)
        store.setMcpAutoReviewSelection(mcpId, tools: ["read"], enabled: true)
        XCTAssertFalse(store.dirty)

        // 1) Validation failure must roll back cascaded provider renames.
        let provId = try XCTUnwrap(store.draft.providers.first?.id)
        store.patchProvider(provId, key: "name", .text("ds"))
        store.setGlobal("limits.max_output_tokens", .text("not-a-number"))
        await store.save()
        XCTAssertEqual(store.draft.globals["default"]?.textValue, "deepseek/chat")

        // 2) Server PUT failure must also roll back cascaded provider renames.
        store.setGlobal("limits.max_output_tokens", .text("8192"))
        await store.save()
        XCTAssertEqual(store.draft.globals["default"]?.textValue, "deepseek/chat")
    }

    // MARK: - 10. WorkspaceExplorerStore failed subdirectory collapses expanded

    func testExplorerFailedSubdirCollapsesExpanded() async throws {
        let (api, session) = try makeMockAPI()
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:7680"))
        ReviewFixesURLProtocol.reset { request in
            if request.url?.query?.contains("path=broken") == true {
                return (
                    HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"error":{"code":"io","message":"boom"}}"#.utf8),
                )
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"workspace_id":"ws1","path":"","entries":[{"name":"broken","path":"broken","kind":"dir","size":0}],"truncated":false}"#.utf8),
            )
        }
        defer { ReviewFixesURLProtocol.reset() }

        let explorer = WorkspaceExplorerStore(api: api)
        explorer.bind(workspaceId: "ws1")
        try await Task.sleep(for: .milliseconds(50))
        explorer.toggleDir("broken")
        for _ in 0 ..< 50 where explorer.isLoading("broken") {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(explorer.expanded.contains("broken"))
    }

    // MARK: - 11. ToastCenter per-host cap preserves sticky window error toasts

    func testToastCenterSheetToastsDoNotEvictWindowStickyToast() {
        let center = ToastCenter()
        let windowHost = center.registerHost()
        center.post("critical sticky error", info: false, sticky: true)

        let sheetHost = center.registerHost()
        for i in 1 ... 6 {
            center.post("sheet info \(i)", info: true, sticky: false)
        }
        XCTAssertEqual(center.items(for: sheetHost).count, 4)
        XCTAssertEqual(center.items(for: windowHost).map(\.msg), ["critical sticky error"])

        center.unregisterHost(sheetHost)
        XCTAssertEqual(center.items(for: windowHost).map(\.msg), ["critical sticky error"])
    }

    // MARK: - 12. WorkspaceRegistrationDraft trims path and resets custom name

    func testWorkspaceRegistrationDraftTrimsAndResetsCustomName() {
        var draft = WorkspaceRegistrationDraft()
        draft.rootPath = "  /Users/dev/project-a \n"
        XCTAssertNil(draft.pathError)
        XCTAssertTrue(draft.canRegister)
        XCTAssertEqual(draft.trimmedRootPath, "/Users/dev/project-a")
        XCTAssertEqual(draft.suggestedName, "project-a")

        draft.displayName = "Custom A"
        XCTAssertEqual(draft.registrationName, "Custom A")
        draft.resetCustomName()
        draft.rootPath = "/Users/dev/project-b"
        XCTAssertEqual(draft.registrationName, "project-b")
    }

    // MARK: - 13. End-to-end SwiftUI view hosting smoke test (QuestionCard, ApprovalCard, DiffLines)

    func testEndToEndSwiftUIViewHostingLayout() {
        let question = PendingRequest.Question(
            id: "q1",
            text: "Choose deployment target",
            options: [
                .init(label: "Staging", description: "Deploy to staging"),
                .init(label: "Production", description: "Deploy to prod"),
            ],
            allowMultiple: true,
        )
        let diff = DiffParseCache.parse("--- a/foo.swift\n+++ b/foo.swift\n@@ -1,2 +1,2 @@\n-let a = 1\n+let a = 2\n")
        let view = VStack(spacing: 12) {
            QuestionCard(
                question: question,
                answer: .constant(QuestionAnswerDraft(selected: ["Staging"], customText: "Line 1\nLine 2")),
                submitting: false,
                error: nil,
            ) { _, _, _ in }
            DiffLines(lines: diff.lines[...], scrollsVertically: false)
        }
        .frame(width: 640)

        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        XCTAssertGreaterThan(host.fittingSize.height, 100)
    }

    // MARK: - 14. Failed deleteSession must not invoke onDeleted (preserves selection)

    func testFailedDeleteSessionPreservesSelectionAndCycleSafeOrdering() async throws {
        let (api, session) = try makeMockAPI()
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:7680"))
        ReviewFixesURLProtocol.reset { request in
            if request.httpMethod == "DELETE" {
                return (
                    HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"error":{"code":"internal","message":"delete failed"}}"#.utf8),
                )
            }
            if request.url?.path.hasSuffix("/workspaces") == true {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"workspaces":[{"id":"ws1","name":"One","root_path":"/tmp/one","is_default":true}]}"#.utf8),
                )
            }
            if request.url?.path.hasSuffix("/sessions") == true {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"sessions":[{"id":"a","workspace_id":"ws1","parent_session_id":"b"},{"id":"b","workspace_id":"ws1","parent_session_id":"a"}],"next_cursor":""}"#.utf8),
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }
        defer { ReviewFixesURLProtocol.reset() }

        let list = SessionListStore(api: api)
        await list.load()
        // Cyclic parent_session_id links must still be included without infinite recursion.
        XCTAssertEqual(Set(list.orderedSessionIds()), Set(["a", "b"]))

        var selectionCleared = false
        let deleted = await list.deleteSession("a") { _ in selectionCleared = true }
        XCTAssertFalse(deleted)
        XCTAssertFalse(selectionCleared)
    }

    // MARK: - 15. Batch 1: Typography scale & light-mode code-well contrast separation

    func testTypographyScaleAndLightCodeWellSeparation() {
        // Headings (including H4-H6) must stay strictly above prose size.
        XCTAssertLessThan(Theme.proseSize, markdownHeadingSize(4))
        XCTAssertLessThan(markdownHeadingSize(4), markdownHeadingSize(3))
        XCTAssertLessThan(markdownHeadingSize(3), markdownHeadingSize(2))
        XCTAssertLessThan(markdownHeadingSize(2), markdownHeadingSize(1))

        // In light mode, codeWellSurface must visually separate from cardSurface (bg1).
        var lightEnv = EnvironmentValues()
        lightEnv.colorScheme = .light
        let card = Theme.cardSurface.resolve(in: lightEnv)
        let well = Theme.codeWellSurface.resolve(in: lightEnv)
        XCTAssertNotEqual(card.red, well.red)
    }

    // MARK: - 16. Batch 3: `@file` & `/command` trigger detection, Unicode replacement & filtering

    func testComposerCompletionTriggerAndUnicodeReplacement() throws {
        // Slash triggers at start of buffer or start of a new line, never mid-path.
        let t1 = try XCTUnwrap(ComposerCompletionTrigger.detect(in: "/res", caretUTF16: 4))
        XCTAssertEqual(t1.kind, .slash)
        XCTAssertEqual(t1.query, "res")
        XCTAssertEqual(t1.replaceRange, NSRange(location: 0, length: 4))

        let t2 = try XCTUnwrap(ComposerCompletionTrigger.detect(in: "你好\n/sk", caretUTF16: 6))
        XCTAssertEqual(t2.kind, .slash)
        XCTAssertEqual(t2.query, "sk")
        XCTAssertEqual(t2.replaceRange, NSRange(location: 3, length: 3))

        XCTAssertNil(ComposerCompletionTrigger.detect(in: "path/to/file", caretUTF16: 12))
        XCTAssertNil(ComposerCompletionTrigger.detect(in: "https://example.com", caretUTF16: 19))

        // `@` triggers at start or after whitespace, never mid-email.
        let f1 = try XCTUnwrap(ComposerCompletionTrigger.detect(in: "请检查 @App", caretUTF16: 8))
        XCTAssertEqual(f1.kind, .file)
        XCTAssertEqual(f1.query, "App")
        XCTAssertEqual(f1.replaceRange, NSRange(location: 4, length: 4))

        XCTAssertNil(ComposerCompletionTrigger.detect(in: "mail user@example.com", caretUTF16: 21))

        // UTF-16 safe replacement in the middle of a Chinese sentence with no double spaces.
        let inserted = f1.apply(insertion: "@swift/LoomApp.swift", to: "请检查 @App 的实现")
        XCTAssertEqual(inserted.text, "请检查 @swift/LoomApp.swift 的实现")
        XCTAssertEqual(inserted.caretUTF16, ("请检查 @swift/LoomApp.swift" as NSString).length)

        let atEnd = f1.apply(insertion: "@swift/LoomApp.swift", to: "请检查 @App")
        XCTAssertEqual(atEnd.text, "请检查 @swift/LoomApp.swift ")
        XCTAssertEqual(atEnd.caretUTF16, ("请检查 @swift/LoomApp.swift " as NSString).length)

        // Slash items merge built-in commands + enabled skills and exclude disabled skills.
        let skills = [
            SkillsOverview.SkillInfo(name: "review", description: "Code review", scope: "shared", path: "/a", disabled: false),
            SkillsOverview.SkillInfo(name: "off", description: "Disabled", scope: "shared", path: "/b", disabled: true),
        ]
        let allSlash = ComposerCompletionItem.slashItems(skills: skills, query: "")
        XCTAssertEqual(allSlash.map(\.insertion), ["/resume-task", "/review"])
        let filtered = ComposerCompletionItem.slashItems(skills: skills, query: "rev")
        XCTAssertEqual(filtered.map(\.insertion), ["/review"])
    }

    // MARK: - 17. Batch 3: In-conversation ⌘F search matcher

    func testTranscriptSearchMatcherFindsProseAndSummaries() throws {
        let m1 = try LoomJSON.decoder.decode(
            Message.self,
            from: Data(#"{"id":"m1","role":"user","parts":[{"kind":"text","text":"Check Bazel config"}]}"#.utf8),
        )
        let m2 = try LoomJSON.decoder.decode(
            Message.self,
            from: Data(#"{"id":"m2","role":"assistant","metadata":{"run_id":"run-1"},"parts":[{"kind":"text","text":"Updated BUILD.bazel cleanly"}]}"#.utf8),
        )
        let summary = try LoomJSON.decoder.decode(
            TurnSummary.self,
            from: Data(#"{"run_id":"run-1","changes":[{"path":"swift/pl/loom/BUILD.bazel","edits":1}]}"#.utf8),
        )
        let rows: [TranscriptModel.Row] = [
            .message(.init(message: m1, items: [], showActions: false, isLiveProcess: false)),
            .message(.init(message: m2, items: [.markdown("Updated BUILD.bazel cleanly")], showActions: true, isLiveProcess: false)),
            .turnSummary(summary),
        ]

        let hits = TranscriptSearchMatcher.matches(for: "bazel", in: rows)
        XCTAssertEqual(hits.map(\.rowId), ["m1", "m2", rows[2].id])
        XCTAssertEqual(hits[1].runIdToExpand, "run-1")
        XCTAssertTrue(TranscriptSearchMatcher.matches(for: "   ", in: rows).isEmpty)
    }

    // MARK: - 18. Batch 2 & 3: End-to-end SwiftUI hosting for new conversation components

    func testEndToEndConversationPolishViewsLayout() throws {
        let approval = try LoomJSON.decoder.decode(
            ApprovalRequestedPayload.self,
            from: Data(#"{"approval_id":"a1","call_id":"c1","tool_name":"run_cmd","description":"rm -rf build","risk":3,"args_hash":"h1"}"#.utf8),
        )
        var tool = ToolRenderModel(live: ToolCallState(id: "c1", name: "run_cmd", target: "rm -rf build", status: .running))
        tool.approvals = ToolApprovals(pending: [approval], results: [])
        let summary = try LoomJSON.decoder.decode(
            TurnSummary.self,
            from: Data(#"{"run_id":"r1","changes":[{"path":"swift/pl/loom/views/ChatView.swift","edits":2}]}"#.utf8),
        )
        let plan = try LoomJSON.decoder.decode(
            PlanPayload.self,
            from: Data(#"{"items":[{"index":0,"goal":"Verify build","status":"blocked","blocker":"Need confirmation"}]}"#.utf8),
        )

        let view = VStack(spacing: 12) {
            TranscriptSearchBar(
                query: .constant("ChatView"),
                focusToken: 1,
                matchCount: 3,
                currentIndex: 0,
                onPrevious: {},
                onNext: {},
                onClose: {},
            )
            ToolBlock(
                model: tool,
                approvalActions: .init(shortcutsEnabled: false, resolvingIds: [], resolve: { _, _ in }),
            )
            TurnSummaryView(summary: summary, onOpenFileDiff: { _ in })
            PlanPanel(plan: plan, isActive: true, onDraftCommand: { _ in })
            ComposerCompletionPanel(
                kind: .slash,
                items: ComposerCompletionItem.builtInSlashCommands,
                loading: false,
                highlightedID: .constant("cmd:resume-task"),
                keyboardScrollToken: 0,
                onSelect: { _ in },
                onDismiss: {},
            )
        }
        .frame(width: 680)

        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        XCTAssertGreaterThan(host.fittingSize.height, 200)
    }

    // MARK: - 19. Batch 2: Prompt history deduplication & filtering

    func testUserPromptHistorySkipsInternalContinuationsAndAdjacentDuplicates() async throws {
        let (api, session) = try makeMockAPI()
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:7680"))
        let snap = """
        {
          "state":"idle",
          "session_id":"s-hist",
          "model_name":"test",
          "turn_count":2,
          "event_seq":5,
          "messages":[
            {"id":"u1","role":"user","parts":[{"kind":"text","text":"First prompt"}]},
            {"id":"a1","role":"assistant","parts":[{"kind":"text","text":"Reply 1"}]},
            {"id":"u2","role":"user","parts":[{"kind":"text","text":"First prompt"}]},
            {"id":"u3","role":"user","metadata":{"kind":"plan_reconcile"},"parts":[{"kind":"text","text":"Hidden continuation"}]},
            {"id":"u4","role":"user","parts":[{"kind":"text","text":"   "}]},
            {"id":"u5","role":"user","parts":[{"kind":"text","text":"Second prompt"}]}
          ]
        }
        """
        ReviewFixesURLProtocol.reset { _ in
            (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(snap.utf8))
        }
        defer { ReviewFixesURLProtocol.reset() }

        let store = SessionStore(sessionId: "s-hist", api: api)
        await store.refresh()
        XCTAssertEqual(store.userPromptHistory, ["First prompt", "Second prompt"])
    }

    // MARK: - 20. Settings: accurate dirty state, per-tab dirty indicators & local discard

    func testSettingsDirtyRevertsCleanlyAndTracksDirtyTabsAndDiscard() async throws {
        let (api, session) = try makeMockAPI()
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:7680"))
        let cfgJSON = #"""
        {
          "path": "/tmp/config.yaml",
          "exists": true,
          "revision": "rev-1",
          "config": {
            "default": "deepseek/chat",
            "limits": {"max_tokens": 1000},
            "providers": [
              {"name": "deepseek", "type": "openai", "base_url": "https://api.deepseek.com", "models": [{"name": "chat"}]},
              {"name": "claude", "type": "anthropic", "base_url": "https://api.anthropic.com", "models": [{"name": "sonnet"}]}
            ]
          }
        }
        """#
        ReviewFixesURLProtocol.reset { _ in
            (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(cfgJSON.utf8))
        }
        defer { ReviewFixesURLProtocol.reset() }

        let store = SettingsStore(api: api)
        await store.load()
        XCTAssertFalse(store.dirty)
        XCTAssertTrue(store.dirtyTabs.isEmpty)
        XCTAssertEqual(store.cfgRawPath, "/tmp/config.yaml")
        XCTAssertEqual(store.draftModelRefs, ["deepseek/chat", "claude/sonnet"])
        XCTAssertEqual(store.draftOpenAIProviderNames, ["deepseek"])

        // Edit then revert back to original value: hasUnsavedChanges & dirtyTabs must clear automatically.
        store.setGlobal("limits.max_tokens", .text("2000"))
        XCTAssertTrue(store.hasUnsavedChanges)
        XCTAssertEqual(store.dirtyTabs, ["limits"])

        store.setGlobal("limits.max_tokens", .text("1000"))
        XCTAssertFalse(store.hasUnsavedChanges)
        XCTAssertTrue(store.dirtyTabs.isEmpty)

        // Multi-tab edits + local discard restores baseline without hitting the network.
        store.setGlobal("limits.max_tokens", .text("4000"))
        store.addWorkspaceCard()
        XCTAssertEqual(store.dirtyTabs, ["limits", "system"])
        store.discardDraftChanges()
        XCTAssertFalse(store.dirty)
        XCTAssertFalse(store.hasUnsavedChanges)
        XCTAssertTrue(store.dirtyTabs.isEmpty)
        XCTAssertEqual(store.draft.globals["limits.max_tokens"], .text("1000"))
        XCTAssertTrue(store.draft.workspaces.isEmpty)
    }

    // MARK: - 21. Settings: duplicate models, ratio/KB validation, inline invalidMessage & restart banner

    func testSettingsValidationAndRestartPendingFields() async throws {
        let (api, session) = try makeMockAPI()
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:7680"))
        let cfgJSON = #"""
        {
          "path": "/tmp/config.yaml",
          "exists": true,
          "revision": "rev-1",
          "config": {
            "providers": [
              {"name": "deepseek", "type": "openai", "base_url": "https://api.deepseek.com", "models": [{"name": "chat"}]}
            ]
          }
        }
        """#
        let putReply = #"""
        {"revision":"rev-2","applied":{"immediate":["default"],"restart":["sandbox.network"]}}
        """#
        ReviewFixesURLProtocol.reset { request in
            if request.httpMethod == "PUT" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(putReply.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(cfgJSON.utf8))
        }
        defer { ReviewFixesURLProtocol.reset() }

        let store = SettingsStore(api: api)
        await store.load()

        // 1) Duplicate model name inside same provider is caught before PUT.
        let prov = try XCTUnwrap(store.draft.providers.first)
        store.addModel(prov)
        let addedModel = try XCTUnwrap(store.draft.providers[0].models.last)
        store.patchModel(prov.id, modelId: addedModel.id, key: "name", .text("chat"))
        await store.save()
        XCTAssertEqual(store.invalid, "\(addedModel.id.uuidString):name")
        XCTAssertTrue(store.invalidMessage?.contains("重复") == true)
        store.deleteModel(prov, modelId: addedModel.id)

        // 2) compact_target_ratio >= compact_trigger_ratio is caught before PUT.
        store.setGlobal("context.compact_trigger_ratio", .text("0.70"))
        store.setGlobal("context.compact_target_ratio", .text("0.80"))
        XCTAssertEqual(store.firstInvalid()?.fieldId, "context.compact_target_ratio")
        store.setGlobal("context.compact_target_ratio", .text("0.50"))

        // 3) Explicitly enabling knowledge_base requires base_url and collections.
        store.setGlobal("knowledge_base.enabled", .text("true"))
        XCTAssertEqual(store.firstInvalid()?.fieldId, "knowledge_base.base_url")
        store.setGlobal("knowledge_base.base_url", .text("http://127.0.0.1:8200"))
        XCTAssertEqual(store.firstInvalid()?.fieldId, "knowledge_base.collections")
        store.setGlobal("knowledge_base.enabled", .text(""))
        store.setGlobal("knowledge_base.base_url", .text(""))

        // 4) Successful save records restartPendingFields and supports dismissal.
        store.setGlobal("sandbox.network", .text("proxy"))
        await store.save()
        XCTAssertFalse(store.dirty)
        XCTAssertEqual(store.restartPendingFields, ["sandbox.network"])
        store.dismissRestartBanner()
        XCTAssertTrue(store.restartPendingFields.isEmpty)
    }

    // MARK: - 22. Settings: cross-tab search index & card jump

    func testSettingsCrossTabSearchAndJump() throws {
        let (api, session) = try makeMockAPI()
        defer { session.invalidateAndCancel() }
        let store = SettingsStore(api: api)
        let prov = ProviderDraft(
            fields: ["name": .text("deepseek"), "type": .text("openai"), "base_url": .text("https://api.deepseek.com")],
            models: [CardDraft(fields: ["name": .text("deepseek-reasoner")])],
        )
        let mcp = McpDraft(name: "github-mcp", transport: .stdio, stdio: ["command": .text("npx")])
        store.draft.providers = [prov]
        store.draft.mcpServers = [mcp]

        // Matches by config key, Chinese label, client appearance, and dynamic cards.
        let cdpHits = SettingsStore.searchItems(query: "cdp_url", draft: store.draft)
        XCTAssertEqual(cdpHits.first?.tabId, "system")
        XCTAssertEqual(cdpHits.first?.fieldId, "browser.cdp_url")

        let themeHits = SettingsStore.searchItems(query: "深色", draft: store.draft)
        XCTAssertTrue(themeHits.contains { $0.fieldId == "client.appearance" })

        let modelHit = try XCTUnwrap(SettingsStore.searchItems(query: "reasoner", draft: store.draft).first)
        XCTAssertEqual(modelHit.providerCardId, prov.id)
        XCTAssertEqual(modelHit.modelCardId, prov.models[0].id)

        store.jumpToSearchItem(modelHit)
        XCTAssertEqual(store.activeTab, "providers")
        XCTAssertEqual(store.openProviderId, prov.id)
        XCTAssertEqual(store.openModelId, prov.models[0].id)
        XCTAssertEqual(store.searchHighlightFieldId, modelHit.fieldId)

        let mcpHit = try XCTUnwrap(SettingsStore.searchItems(query: "github-mcp", draft: store.draft).first)
        store.jumpToSearchItem(mcpHit)
        XCTAssertEqual(store.activeTab, "mcp")
        XCTAssertEqual(store.openMcpId, mcp.id)
    }

    // MARK: - 23. Settings: end-to-end SwiftUI hosting layout for upgraded controls

    func testSettingsUpgradedViewsHostCleanly() throws {
        let (api, session) = try makeMockAPI()
        defer { session.invalidateAndCancel() }
        let store = SettingsStore(api: api)
        let view = VStack(spacing: 12) {
            SettingsView(store: store, onClose: {})
            SystemAppearanceSection(highlighted: true)
            FieldRow(
                spec: defaultModelField,
                value: .text("deepseek/chat"),
                invalid: true,
                errorMessage: "模型配置无效",
                highlighted: true,
                suggestions: ["deepseek/chat", "claude/sonnet"],
                pathPicker: .directory,
                onChange: { _ in },
            )
        }
        .frame(width: 960, height: 760)

        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        XCTAssertGreaterThan(host.fittingSize.height, 400)
    }

    // MARK: - 24. Settings: provider presets, duplicate & reorder helpers

    func testSettingsProviderPresetsDuplicateAndReorder() throws {
        let (api, session) = try makeMockAPI()
        defer { session.invalidateAndCancel() }
        let store = SettingsStore(api: api)

        store.addProvider(preset: .deepseek)
        store.addProvider(preset: .deepseek)
        store.addProvider(preset: .anthropic)
        XCTAssertEqual(store.draft.providers.map { $0.fields["name"]?.textValue }, ["deepseek", "deepseek-2", "anthropic"])
        XCTAssertEqual(store.draft.providers[2].fields["type"], .text("anthropic"))
        XCTAssertEqual(store.draft.providers[0].models.map { $0.fields["name"]?.textValue }, ["deepseek-chat", "deepseek-reasoner"])

        // Reorder providers.
        let anthropicId = store.draft.providers[2].id
        store.moveProvider(anthropicId, by: -1)
        XCTAssertEqual(store.draft.providers.map { $0.fields["name"]?.textValue }, ["deepseek", "anthropic", "deepseek-2"])

        // Duplicate provider produces unique suffix and new model UUIDs.
        let first = store.draft.providers[0]
        store.duplicateProvider(first)
        XCTAssertEqual(store.draft.providers[1].fields["name"], .text("deepseek-copy"))
        XCTAssertNotEqual(store.draft.providers[0].models[0].id, store.draft.providers[1].models[0].id)

        // Duplicate & reorder models within a provider.
        let firstModelId = store.draft.providers[0].models[0].id
        store.duplicateModel(store.draft.providers[0], modelId: firstModelId)
        XCTAssertEqual(
            store.draft.providers[0].models.map { $0.fields["name"]?.textValue },
            ["deepseek-chat", "deepseek-chat-copy", "deepseek-reasoner"],
        )
        store.moveModel(store.draft.providers[0], modelId: firstModelId, by: 1)
        XCTAssertEqual(
            store.draft.providers[0].models.map { $0.fields["name"]?.textValue },
            ["deepseek-chat-copy", "deepseek-chat", "deepseek-reasoner"],
        )
    }

    // MARK: - 25. Settings: Go duration validation, notice_levels ordering, KB collections & MCP disabled_tools

    func testSettingsDurationNoticeLevelsKBCollectionsAndMcpHelpers() async throws {
        XCTAssertTrue(isValidGoDuration(""))
        XCTAssertTrue(isValidGoDuration("0"))
        XCTAssertTrue(isValidGoDuration("15m"))
        XCTAssertTrue(isValidGoDuration("1h30m"))
        XCTAssertTrue(isValidGoDuration("500ms"))
        XCTAssertFalse(isValidGoDuration("15"))
        XCTAssertFalse(isValidGoDuration("abc"))
        XCTAssertFalse(isValidGoDuration("10days"))

        let (api, session) = try makeMockAPI()
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:7680"))
        let cfgJSON = #"""
        {
          "path": "/tmp/config.yaml",
          "exists": true,
          "revision": "rev-1",
          "config": {
            "providers": [
              {"name": "deepseek", "type": "openai", "base_url": "https://api.deepseek.com", "models": [{"name": "chat"}]}
            ],
            "mcp_servers": {
              "fs": {"command": "mcp-fs"}
            }
          }
        }
        """#
        ReviewFixesURLProtocol.reset { _ in
            (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(cfgJSON.utf8))
        }
        defer { ReviewFixesURLProtocol.reset() }

        let store = SettingsStore(api: api)
        await store.load()

        // Invalid Go duration caught before PUT.
        store.setGlobal("runaway.stall_timeout", .text("15mins"))
        XCTAssertEqual(store.firstInvalid()?.fieldId, "runaway.stall_timeout")
        store.setGlobal("runaway.stall_timeout", .text("15m"))

        // Non-increasing or above-trigger notice_levels caught before PUT.
        store.setGlobal("context.notice_levels", .text("0.75, 0.60"))
        XCTAssertEqual(store.firstInvalid()?.fieldId, "context.notice_levels")
        store.setGlobal("context.notice_levels", .text("0.60, 0.85"))
        XCTAssertEqual(store.firstInvalid()?.fieldId, "context.notice_levels")
        store.setGlobal("context.notice_levels", .text("0.60, 0.75"))
        XCTAssertNil(store.firstInvalid())

        // KB collection parsing for default_collection dropdown & preview pills.
        store.setGlobal("knowledge_base.collections", .text("docs: Project docs\nrfc: Design RFCs\ndocs: dup"))
        XCTAssertEqual(store.draftKBCollectionNames, ["docs", "rfc"])

        // MCP saved-status & disabled_tools toggle helpers.
        let mcp = try XCTUnwrap(store.draft.mcpServers.first)
        XCTAssertTrue(store.isMcpServerSaved("fs"))
        XCTAssertFalse(store.isMcpServerSaved("new-srv"))
        XCTAssertFalse(store.mcpServerConfigChangedFromSaved(mcp))

        store.setMcpToolDisabled(mcp.id, tool: "delete_file", disabled: true)
        XCTAssertTrue(store.mcpServerConfigChangedFromSaved(store.draft.mcpServers[0]))
        XCTAssertEqual(store.draft.mcpServers[0].common["disabled_tools"]?.textValue, "delete_file")
        store.setMcpToolDisabled(mcp.id, tool: "delete_file", disabled: false)
        XCTAssertEqual(store.draft.mcpServers[0].common["disabled_tools"]?.textValue, "")
    }

    // MARK: - 26. Settings: end-to-end SwiftUI hosting across all 8 settings tabs

    func testAllEightSettingsTabsHostCleanly() async throws {
        let (api, session) = try makeMockAPI()
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:7680"))
        let cfgJSON = #"""
        {
          "path": "/tmp/config.yaml",
          "exists": true,
          "revision": "rev-1",
          "config": {
            "default": "deepseek/deepseek-chat",
            "providers": [
              {"name": "deepseek", "type": "openai", "base_url": "https://api.deepseek.com/v1", "models": [{"name": "deepseek-chat"}]}
            ],
            "workspaces": [{"name": "demo", "root": "/tmp"}],
            "mcp_servers": {"fs": {"command": "mcp-fs"}}
          }
        }
        """#
        ReviewFixesURLProtocol.reset { request in
            if request.url?.path.hasSuffix("/config") == true {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(cfgJSON.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }
        defer { ReviewFixesURLProtocol.reset() }

        let store = SettingsStore(api: api)
        await store.load()

        for tab in settingsTabs {
            store.activeTab = tab.id
            let host = NSHostingView(rootView: SettingsView(store: store, onClose: {}).frame(width: 960, height: 680))
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.width, 0, "Tab \(tab.id) failed to lay out")
            XCTAssertGreaterThan(host.fittingSize.height, 0, "Tab \(tab.id) failed to lay out")
        }
    }

    // MARK: - 27. Scheme A: ProcessSummary semantic breakdown, ToolGroup targetPreview & ToolRenderModel tiers

    func testSchemeASemanticProcessSummaryAndToolTiers() {
        let empty = ProcessSummary(tools: [], durationMs: 2500)
        XCTAssertEqual(empty.summaryHeadline, LoomCopy.executionProcess)
        XCTAssertTrue(empty.actionCounts.isEmpty)

        let summary = ProcessSummary(tools: [
            .init(id: "1", name: "read_file", target: "a/SettingsStore.swift", status: .success),
            .init(id: "2", name: "grep", target: "dirty", status: .success),
            .init(id: "3", name: "read_file", target: "b/SettingsView.swift", status: .success),
            .init(id: "4", name: "edit", target: "a/SettingsStore.swift", status: .success),
            .init(id: "5", name: "run_cmd", target: "bazel test", status: .success),
        ], durationMs: 12400)
        XCTAssertEqual(summary.summaryHeadline, "共 5 步 · 读取 2、搜索 1、编辑 1、命令 1")
        XCTAssertEqual(summary.actionCounts.map(\.label), ["读取", "搜索", "编辑", "命令"])

        var readTool = ToolRenderModel(live: ToolCallState(id: "r1", name: "read_file", target: "./swift/pl/loom/views/ChatView.swift", status: .success))
        readTool.output = "line 1"
        XCTAssertTrue(readTool.isCompactReadOnly)
        XCTAssertTrue(readTool.isFileReadTool)
        XCTAssertFalse(readTool.isCommandTool)
        XCTAssertEqual(readTool.workspaceRelativePath, "swift/pl/loom/views/ChatView.swift")

        let outsideTool = ToolRenderModel(live: ToolCallState(id: "r2", name: "read_file", target: "/etc/hosts", status: .success))
        XCTAssertNil(outsideTool.workspaceRelativePath)
        let truncatedTool = ToolRenderModel(live: ToolCallState(id: "r3", name: "read_file", target: "a/b/very_long…", status: .success))
        XCTAssertNil(truncatedTool.workspaceRelativePath)

        var cmdTool = ToolRenderModel(live: ToolCallState(id: "c1", name: "run_cmd", target: "bazel test", status: .success))
        cmdTool.commandExitCode = 0
        XCTAssertTrue(cmdTool.isCommandTool)
        XCTAssertFalse(cmdTool.isCompactReadOnly)

        var editTool = ToolRenderModel(live: ToolCallState(id: "e1", name: "edit", target: "ChatView.swift", status: .success))
        editTool.diff = "@@ -1,2 +1,3 @@\n keep\n-old\n+new1\n+new2\n"
        XCTAssertTrue(editTool.isFileEditTool)
        XCTAssertFalse(editTool.isCompactReadOnly)
        XCTAssertEqual(editTool.diffLineCounts?.added, 2)
        XCTAssertEqual(editTool.diffLineCounts?.removed, 1)

        // ToolGroupModel builds compact deduplicated basename preview.
        let group = ToolGroupModel(tools: [
            ToolRenderModel(item: .init(
                call: ContentPart.ToolCall(id: "g1", name: "read_file", arguments: .object(["path": .string("a/SettingsStore.swift")])),
                result: ContentPart.ToolResult(callId: "g1", status: "success", content: [.text("ok")], error: nil, startedAt: nil, finishedAt: nil),
            )),
            ToolRenderModel(item: .init(
                call: ContentPart.ToolCall(id: "g2", name: "read_file", arguments: .object(["path": .string("b/SettingsView.swift")])),
                result: ContentPart.ToolResult(callId: "g2", status: "success", content: [.text("ok")], error: nil, startedAt: nil, finishedAt: nil),
            )),
        ])
        XCTAssertEqual(group.targetPreview, "SettingsStore.swift、SettingsView.swift")
    }

    // MARK: - 28. Scheme A: End-to-end SwiftUI hosting for timeline rail, live reasoning & tiered tools

    func testSchemeATimelineAndTieredToolViewsHostCleanly() {
        let summary = ProcessSummary(tools: [
            .init(id: "1", name: "read_file", target: "SettingsStore.swift", status: .success),
            .init(id: "2", name: "edit", target: "SettingsStore.swift", status: .success),
            .init(id: "3", name: "run_cmd", target: "bazel test", status: .success),
        ], durationMs: 8200)

        var readTool = ToolRenderModel(live: ToolCallState(id: "r1", name: "read_file", target: "swift/pl/loom/store/SettingsStore.swift", status: .success))
        readTool.output = "var hasUnsavedChanges: Bool"
        readTool.durationMs = 18

        var editTool = ToolRenderModel(live: ToolCallState(id: "e1", name: "edit", target: "swift/pl/loom/store/SettingsStore.swift", status: .success))
        editTool.diff = "@@ -1,1 +1,2 @@\n-old\n+new\n+more\n"
        editTool.durationMs = 42

        var cmdTool = ToolRenderModel(live: ToolCallState(id: "c1", name: "run_cmd", target: "bazel test //swift/pl/loom/ut:loom_tests", status: .success))
        cmdTool.commandExitCode = 0
        cmdTool.output = "PASSED in 91.0s"
        cmdTool.durationMs = 91000

        let view = VStack(alignment: .leading, spacing: 10) {
            ProcessDisclosure(expanded: true, summary: summary, toggle: {}, onLocate: { _ in })
            ProcessTimelineItem(nodeColor: Theme.primary, pulsing: true, dotTopOffset: 9) {
                ReasoningBlock(text: "Line 1\nLine 2\nLine 3 live thought preview", durationMs: nil, live: true)
            }
            ProcessTimelineItem(nodeColor: Theme.muted, dotTopOffset: 9) {
                ReasoningBlock(text: "Finished reasoning", durationMs: 2600, live: false)
            }
            ProcessTimelineItem(nodeColor: toolTimelineNodeColor(readTool), dotTopOffset: 9) {
                ToolBlock(model: readTool, onOpenWorkspaceFile: { _ in })
            }
            ProcessTimelineItem(nodeColor: toolTimelineNodeColor(editTool), dotTopOffset: 13) {
                ToolBlock(model: editTool, onOpenFileDiff: { _ in })
            }
            ProcessTimelineItem(nodeColor: toolTimelineNodeColor(cmdTool), dotTopOffset: 13) {
                ToolBlock(model: cmdTool)
            }
        }
        .frame(width: 720)

        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        XCTAssertGreaterThan(host.fittingSize.height, 260)
    }

    // MARK: - 29. Sidebar: compact session dates & SessionRow hosting

    func testSidebarCompactSessionDateFormattingAndRowLayout() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int, _ s: Int = 0) throws -> Date {
            try XCTUnwrap(calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min, second: s)))
        }

        let now = try date(2026, 12, 27, 18, 40, 0)
        XCTAssertNil(compactSessionDate(nil, now: now, calendar: calendar))
        XCTAssertEqual(try compactSessionDate(date(2026, 12, 27, 18, 39, 30), now: now, calendar: calendar), "刚刚")
        XCTAssertEqual(try compactSessionDate(date(2026, 12, 27, 18, 40, 15), now: now, calendar: calendar), "刚刚")
        XCTAssertEqual(try compactSessionDate(date(2026, 12, 27, 9, 5, 0), now: now, calendar: calendar), "09:05")
        XCTAssertEqual(try compactSessionDate(date(2026, 12, 26, 23, 55, 0), now: now, calendar: calendar), "昨天")
        XCTAssertEqual(try compactSessionDate(date(2026, 3, 8, 14, 0, 0), now: now, calendar: calendar), "03/08")
        XCTAssertEqual(try compactSessionDate(date(2025, 11, 19, 9, 42, 0), now: now, calendar: calendar), "25/11")
        XCTAssertEqual(try fullSessionTimestamp(date(2026, 12, 27, 9, 5, 0), calendar: calendar), "2026-12-27 09:05")

        // Verify SessionRow hosts cleanly with timestamps across active/inactive/child states.
        let s1 = try LoomJSON.decoder.decode(
            SessionSummary.self,
            from: Data(#"{"id":"s1","title":"Active session","updated_at":"2026-12-27T10:30:00Z","created_at":"2026-12-26T08:00:00Z"}"#.utf8),
        )
        let s2 = try LoomJSON.decoder.decode(
            SessionSummary.self,
            from: Data(#"{"id":"s2","title":"Yesterday session","updated_at":"2026-12-26T10:30:00Z"}"#.utf8),
        )
        let view = VStack(spacing: 2) {
            SessionRow(session: s1, isActive: true, onArchive: {}, onDelete: {}, onToggleMark: {}, onSelect: {}, now: now)
            SessionRow(session: s2, isActive: false, isChild: true, onArchive: {}, onDelete: {}, onToggleMark: {}, onSelect: {}, now: now)
        }
        .frame(width: 256)

        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        XCTAssertGreaterThan(host.fittingSize.height, 50)
    }

    // MARK: - 30. Brand: Woven Diamond LoomMark & LoomWelcomeHeading rendering

    func testWovenDiamondLoomMarkRendersAcrossSizesAndThemes() {
        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let markHost = NSHostingView(
                rootView: HStack(spacing: 12) {
                    LoomMark(size: 24)
                    LoomMark(size: 30)
                    LoomMark(size: 64)
                }
                .environment(\.colorScheme, scheme),
            )
            markHost.layoutSubtreeIfNeeded()
            XCTAssertEqual(markHost.fittingSize.width, 24 + 30 + 64 + 24, accuracy: 1)
            XCTAssertEqual(markHost.fittingSize.height, 64, accuracy: 1)

            let welcomeHost = NSHostingView(
                rootView: LoomWelcomeHeading(title: "你好", message: "开始新对话")
                    .frame(width: 480)
                    .environment(\.colorScheme, scheme),
            )
            welcomeHost.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(welcomeHost.fittingSize.height, 80)
        }
    }
}
