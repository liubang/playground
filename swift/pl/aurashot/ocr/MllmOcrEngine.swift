import AppKit
import Foundation

enum OcrError: LocalizedError {
    case cliMissing(String)
    case modelMissing(String)
    case processFailed(String)
    case emptyResult

    var errorDescription: String? {
        switch self {
        case let .cliMissing(detail):
            "找不到 OCR 引擎程序（mllm_server / mllm_cli）。\(detail)"
        case let .modelMissing(detail):
            "找不到 PaddleOCR-VL 模型文件。\(detail)"
        case let .processFailed(detail):
            "识别失败：\(detail)"
        case .emptyResult:
            "没有识别出文字"
        }
    }
}

/// Supervised mllm_server (cpp/pl/mllm/server) child process + HTTP client.
///
/// The server keeps the model warm across requests: the one-shot CLI pays
/// a multi-second model load on every recognition, the server pays it once
/// at boot. The child is spawned on demand, reused for the app's lifetime,
/// and terminated when the app quits. If a healthy server is already
/// listening on the port (e.g. started by hand), it is used as-is.
///
/// Shared singleton: MllmOcrEngine instances come and go with capture
/// sessions, and the settings window shows/controls the same server.
final class MllmServerClient: @unchecked Sendable {
    static let shared = MllmServerClient()

    /// Snapshot for the settings UI (lock-protected reads).
    struct Status {
        enum Phase {
            case stopped // never booted, or terminated
            case booting
            case running
            case failed
        }

        var phase: Phase = .stopped
        /// A healthy server answers on the port but isn't our child
        /// (started by hand / another app). The restart button only
        /// controls our own child.
        var healthyExternal = false
        /// Binary we booted (or are booting) from.
        var binary: String?
        /// Failure detail / informational note.
        var detail = ""
    }

    private let lock = NSLock()
    private var process: Process?
    /// In-flight boot, joined by every concurrent start() caller: the
    /// OCR pre-warm (fired the moment an ⌘⇧O session begins) and the
    /// recognize() a few seconds later must share ONE boot — otherwise
    /// the late caller would give up on booting and fall through to
    /// the CLI, paying a SECOND cold model load next to the first.
    /// Cleared when the boot settles, so a start() after a failure
    /// retries fresh (transient causes like a briefly-occupied port
    /// must not lock the app onto the slow CLI path).
    private var bootTask: Task<Bool, Never>?
    private var _status = Status()

    var status: Status {
        lock.lock()
        defer { lock.unlock() }
        return _status
    }

    private func setStatus(_ mutate: (inout Status) -> Void) {
        lock.lock()
        mutate(&_status)
        lock.unlock()
    }

    private let baseURL = URL(string: "http://127.0.0.1:8310")!
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 300
        return URLSession(configuration: config)
    }()

    init() {
        // Don't orphan the daemon when the app quits.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil,
        ) { [weak self] _ in
            self?.terminate()
        }
    }

    func terminate() {
        lock.lock()
        let proc = process
        process = nil
        let boot = bootTask
        bootTask = nil
        _status.phase = .stopped
        _status.detail = ""
        // The cached health answer must die with the child: trusting it
        // for its remaining 5s would send the next request to a dead
        // port (and skip the boot/CLI fallback entirely).
        lastHealthyAt = nil
        lock.unlock()
        // Cancel an in-flight boot so it doesn't resurrect the status
        // or keep waiting on the process we're killing.
        boot?.cancel()
        proc?.terminate()
    }

    /// Healthy-probe result cache: recognize() probes on every call,
    /// and a hung server would otherwise cost the full 1.5s timeout
    /// each time. A positive answer stays trusted for a few seconds.
    private var lastHealthyAt: Date?

    /// Cheap probe: is a healthy mllm server answering on the port?
    func isHealthy() async -> Bool {
        lock.lock()
        if let last = lastHealthyAt, Date().timeIntervalSince(last) < 5 {
            lock.unlock()
            return true
        }
        lock.unlock()

        var request = URLRequest(url: baseURL.appendingPathComponent("healthz"))
        request.timeoutInterval = 1.5
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              String(data: data, encoding: .utf8)?.contains("\"ok\"") ?? false
        else {
            lock.lock()
            lastHealthyAt = nil
            lock.unlock()
            return false
        }
        lock.lock()
        lastHealthyAt = Date()
        lock.unlock()
        return true
    }

    /// Passive refresh for the settings UI: notices a crashed child and
    /// probes for an external server, without touching the boot state
    /// machine.
    func refresh() async {
        lock.lock()
        if let proc = process, !proc.isRunning {
            process = nil
            if _status.phase == .running || _status.phase == .booting {
                _status.phase = .stopped
                _status.detail = "进程已退出"
            }
        }
        lock.unlock()
        let healthy = await isHealthy()
        setStatus { $0.healthyExternal = healthy && self.process == nil }
    }

    /// Drops the cached health answer, e.g. after a transport-level
    /// request failure — the server died between probe and request.
    func noteTransportFailure() {
        lock.lock()
        lastHealthyAt = nil
        lock.unlock()
    }

    /// Boots mllm_server as a child and waits for /healthz, JOINING any
    /// boot already in flight (see bootTask). Returns false when the
    /// boot failed or timed out — the caller then falls back to the
    /// one-shot CLI.
    private final class BootWait: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Error>?
        private var cancelled = false

        func install(_ continuation: CheckedContinuation<Bool, Error>) {
            lock.lock()
            if cancelled {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func complete(_ result: Bool) {
            lock.lock()
            let continuation = continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: result)
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let continuation = continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(throwing: CancellationError())
        }
    }

    func start(binary: String, model: String, mmproj: String) async -> Bool {
        await sharedBootTask(binary: binary, model: model, mmproj: mmproj).value
    }

    /// Waits for the shared boot without retaining the recognition image after
    /// its caller cancels. The boot itself continues for the next OCR request.
    func startCancellable(binary: String, model: String, mmproj: String) async throws -> Bool {
        let task = sharedBootTask(binary: binary, model: model, mmproj: mmproj)
        let wait = BootWait()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                wait.install(continuation)
                Task {
                    await wait.complete(task.value)
                }
            }
        } onCancel: {
            wait.cancel()
        }
    }

    private func sharedBootTask(binary: String, model: String, mmproj: String) -> Task<Bool, Never> {
        lock.lock()
        if let bootTask {
            lock.unlock()
            return bootTask
        }
        _status = Status(phase: .booting, binary: binary)
        // The boot-wait loop polls isHealthy(); a stale cached answer
        // (restart() runs terminate()→start() back to back) would
        // declare the server ready before it ever opened the port.
        lastHealthyAt = nil
        let task = Task { [weak self] in
            // Cleanup must run on EVERY exit path: an early return with
            // bootTask still set would make every future start() join
            // a settled (and failed) boot forever.
            defer {
                if let self {
                    self.lock.lock()
                    self.bootTask = nil
                    self.lock.unlock()
                }
            }
            guard let self else { return false }
            return await boot(binary: binary, model: model, mmproj: mmproj)
        }
        bootTask = task
        lock.unlock()
        return task
    }

    /// The actual spawn + readiness wait. Cold model load can take tens
    /// of seconds, hence the generous deadline.
    private func boot(binary: String, model: String, mmproj: String) async -> Bool {
        let fail: (String) -> Bool = { detail in
            self.setStatus { $0.phase = .failed; $0.detail = detail }
            return false
        }

        // Logging: the server self-manages a rotating log file
        // (--log_file, generation-rotated at 10 MB x 3). stderr is
        // redirected to a SEPARATE file for stray non-sink writes (abort
        // messages and such) — sharing one path from two independent
        // writers without O_APPEND would corrupt the log.
        let logURL = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/AuraShot/mllm_server.log")
        let errURL = logURL.deletingLastPathComponent()
            .appendingPathComponent("mllm_server.err.log")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = [
            "--model", model,
            "--mmproj", mmproj,
            "--backend", "metal",
            "--ctx", "8192",
            "--listen", "127.0.0.1",
            "--port", "8310",
            "--log_file", logURL.path,
        ]
        FileManager.default.createFile(atPath: errURL.path, contents: nil)
        if let errHandle = try? FileHandle(forWritingTo: errURL) {
            errHandle.seekToEndOfFile()
            proc.standardOutput = errHandle
            proc.standardError = errHandle
        }

        do {
            try proc.run()
        } catch {
            return fail("进程启动失败：\(error.localizedDescription)")
        }
        lock.lock()
        process = proc
        lock.unlock()

        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            // terminate()/restart() cancels the boot task. Leave the
            // status alone — the canceller owns it from here.
            if Task.isCancelled {
                return false
            }
            if !proc.isRunning {
                lock.lock()
                if process === proc {
                    process = nil
                }
                lock.unlock()
                return fail("进程提前退出（日志见 ~/Library/Application Support/AuraShot/mllm_server.log）")
            }
            if await isHealthy() {
                setStatus { $0.phase = .running; $0.detail = "" }
                return true
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        proc.terminate()
        lock.lock()
        if process === proc {
            process = nil
        }
        lock.unlock()
        return fail("等待就绪超时（180s，日志见 ~/Library/Application Support/AuraShot/mllm_server.log）")
    }

    /// Manual restart from the settings UI: kills our child (if any) and
    /// boots again. A healthy EXTERNAL server on the port is left alone
    /// (and would make the boot fail on the bind).
    func restart(binary: String, model: String, mmproj: String) async -> Bool {
        terminate()
        return await start(binary: binary, model: model, mmproj: mmproj)
    }

    /// POST /v1/ocr with a base64 PNG; returns the raw recognized text.
    func ocr(png: Data, maxTokens: Int) async throws -> String {
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/ocr"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "image": png.base64EncodedString(),
            "max_tokens": maxTokens,
        ])

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            // Transport errors (connection refused, dropped, timed out)
            // keep their type so recognizeText can tell "server died"
            // apart from "model rejected the request" and fall back to
            // boot/CLI for the former only.
            throw error
        } catch {
            throw OcrError.processFailed("OCR server 请求失败：\(error.localizedDescription)")
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard status == 200, let text = object?["text"] as? String else {
            let message = (object?["error"] as? [String: Any])?["message"] as? String
                ?? "HTTP \(status)"
            throw OcrError.processFailed("OCR server：\(message)")
        }
        return text
    }
}

/// OCR via the mllm server (preferred) or the mllm CLI as a one-shot
/// fallback.
///
/// Why a process and not a library link: the inference code is C++20
/// with a Metal backend, and this repo builds C++ debug+ASan by
/// default — embedding it would drag all of that into the app. The
/// server is bundled into Contents/Resources as a release build (see
/// opt_binary in BUILD.bazel) and spawned per OCR session; external
/// installs (custom path / well-known location) take precedence when
/// present, and the one-shot CLI remains as the last resort.
final class MllmOcrEngine: OcrEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private let server = MllmServerClient.shared

    /// Starts the server boot in the background the moment an OCR
    /// capture session begins (design §5's cold-start problem: the
    /// first recognition pays a tens-of-seconds model load). The user
    /// spends the next several seconds dragging a selection — that
    /// head start hides most of the load, and recognize() JOINS the
    /// in-flight boot instead of booting twice (see bootTask). No-op
    /// when a server is already healthy or the binary/models are
    /// missing (recognize() will surface the same error it does today).
    func prewarm() {
        Task.detached { [server] in
            guard await !server.isHealthy() else { return }
            guard let binary = Self.resolveServer(),
                  let (model, mmproj) = try? Self.resolveModels() else { return }
            _ = await server.start(binary: binary, model: model, mmproj: mmproj)
        }
    }

    func recognize(_ image: CGImage) async throws -> [OcrBlock] {
        lock.lock()
        if busy {
            lock.unlock()
            throw OcrError.processFailed("上一次识别还在进行中")
        }
        busy = true
        lock.unlock()
        defer {
            lock.lock()
            busy = false
            lock.unlock()
        }

        // Vision supplies stable reading-order geometry while the model
        // produces higher-quality text. Both requests run concurrently.
        async let visionBlocks = VisionOcrEngine().recognize(image)
        let text = try await recognizeText(image)
        let trimmed = Self.cleanRecognizedText(text)
        guard !trimmed.isEmpty else { throw OcrError.emptyResult }

        let geometry = try? await visionBlocks
        try Task.checkCancellation()
        return Self.align(visionBlocks: geometry ?? [], refinedText: trimmed, image: image)
    }

    /// Converts model control tokens to user-visible plain text. In addition
    /// to SentencePiece word markers, PaddleOCR-VL can emit structural cell
    /// markers and <nl>; 1.8 uses these more often on full-page OCR.
    static func cleanRecognizedText(_ text: String) -> String {
        var cleaned = text.replacingOccurrences(of: "<nl>", with: "\n")
        for marker in ["<ecel>", "<fcel>", "<xcel>", "<lcel>", "<ucel>"] {
            cleaned = cleaned.replacingOccurrences(of: marker, with: "")
        }
        return cleaned
            .replacingOccurrences(of: "▁", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Attaches model text to Vision boxes. Equal line counts take an exact
    /// fast path; merged/split lines use the same UTF-16 diff mapping as the
    /// interactive editor, preserving usable image/text linkage.
    static func align(visionBlocks: [OcrBlock], refinedText: String, image: CGImage) -> [OcrBlock] {
        guard !visionBlocks.isEmpty else {
            return [OcrBlock(
                rect: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                text: refinedText,
                kind: .text,
                confidence: 1.0,
            )]
        }
        let layout = OcrTextMapper.layout(for: visionBlocks)
        let mapped = OcrTextMapper.remap(
            blocks: visionBlocks,
            ranges: layout.ranges,
            oldText: layout.text,
            newText: refinedText,
        )
        if mapped.blocks.isEmpty {
            var fallback = visionBlocks[0]
            fallback.rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            fallback.text = refinedText
            return [fallback]
        }
        return mapped.blocks
    }

    /// Server first (warm model), CLI one-shot as the fallback.
    private func recognizeText(_ image: CGImage) async throws -> String {
        try Task.checkCancellation()
        // 1. A healthy server is already up (spawned by us earlier, or by
        //    the user by hand).
        if await server.isHealthy() {
            do {
                return try await server.ocr(png: Self.encodePNG(image), maxTokens: 2048)
            } catch let error as URLError {
                if error.code == .cancelled || Task.isCancelled {
                    throw CancellationError()
                }
                // Transport-level failure: the server died between the
                // health probe and the request (or the cached answer
                // went stale). Drop the cache and fall through to
                // boot/CLI instead of failing the user's OCR outright.
                // APPLICATION errors (model rejected the image, bad
                // request) rethrow — retrying those via the CLI would
                // just pay a cold model load to fail again.
                NSLog("AuraShot: OCR server unreachable mid-request (\(error.localizedDescription)) — falling back")
                server.noteTransportFailure()
            }
        }
        // 2. Boot our own server when the binary is available.
        try Task.checkCancellation()
        if let serverBinary = Self.resolveServer() {
            let (model, mmproj) = try Self.resolveModels()
            if try await server.startCancellable(binary: serverBinary, model: model, mmproj: mmproj) {
                try Task.checkCancellation()
                return try await server.ocr(png: Self.encodePNG(image), maxTokens: 2048)
            }
        }
        // 3. One-shot CLI fallback (pays a cold model load per call).
        try Task.checkCancellation()
        let cli = try Self.resolveCLI()
        let (model, mmproj) = try Self.resolveModels()
        let imageURL = try Self.writeTempPNG(image)
        defer { try? FileManager.default.removeItem(at: imageURL) }
        return try await Self.runCLI(cli: cli, model: model, mmproj: mmproj, image: imageURL)
    }

    // MARK: - Discovery

    /// mllm_server binary: 1. explicit engine path from Settings,
    /// 2. sibling of the legacy CLI path, 3. well-known install location,
    /// 4. bundled inside AuraShot.app. External installs win so a newer
    /// engine can be tried without rebuilding the app. nil when absent
    /// (CLI fallback).
    static func resolveServer() -> String? {
        let engine = Settings.shared.ocrEnginePath
        if !engine.isEmpty, FileManager.default.isExecutableFile(atPath: engine) {
            return engine
        }
        let legacyCli = Settings.shared.ocrCliPath
        if !legacyCli.isEmpty {
            let sibling = (legacyCli as NSString).deletingLastPathComponent + "/mllm_server"
            if FileManager.default.isExecutableFile(atPath: sibling) {
                return sibling
            }
        }
        let defaultLocation = NSHomeDirectory()
            + "/Library/Application Support/AuraShot/mllm_server"
        if FileManager.default.isExecutableFile(atPath: defaultLocation) {
            return defaultLocation
        }
        if let bundled = Bundle.main.path(forResource: "mllm_server", ofType: nil),
           FileManager.default.isExecutableFile(atPath: bundled)
        {
            return bundled
        }
        return nil
    }

    /// One-shot CLI fallback: 1. legacy CLI path from Settings,
    /// 2. sibling of the engine path, 3. well-known install location.
    static func resolveCLI() throws -> String {
        let legacyCli = Settings.shared.ocrCliPath
        if !legacyCli.isEmpty {
            guard FileManager.default.isExecutableFile(atPath: legacyCli) else {
                throw OcrError.cliMissing("设置里配置的路径不可执行：\(legacyCli)")
            }
            return legacyCli
        }
        let engine = Settings.shared.ocrEnginePath
        if !engine.isEmpty {
            let sibling = (engine as NSString).deletingLastPathComponent + "/mllm_cli"
            if FileManager.default.isExecutableFile(atPath: sibling) {
                return sibling
            }
        }
        let defaultLocation = NSHomeDirectory()
            + "/Library/Application Support/AuraShot/mllm_cli"
        if FileManager.default.isExecutableFile(atPath: defaultLocation) {
            return defaultLocation
        }
        throw OcrError.cliMissing("""
        应用 bundle 内未找到 mllm_server（正常安装应自带）。
        可手动安装 server（模型常驻、识别更快）：
          bazel build //cpp/pl/mllm/server:mllm_server --config=release
          mkdir -p ~/Library/Application\\ Support/AuraShot
          cp bazel-bin/cpp/pl/mllm/server/mllm_server ~/Library/Application\\ Support/AuraShot/
        或一次性 CLI：
          bazel build //cpp/pl/mllm/cli:mllm_cli --config=release
          cp bazel-bin/cpp/pl/mllm/cli/mllm_cli ~/Library/Application\\ Support/AuraShot/
        或在 偏好设置 里指定引擎路径。
        """)
    }

    /// Resolves 1.8 by default, while accepting an explicitly configured
    /// 1.6 pair and probing the previous default locations during upgrades.
    static func resolveModels() throws -> (model: String, mmproj: String) {
        var dirs = [Settings.shared.ocrModelDir.path]
        if !Settings.shared.isModelDirCustomized {
            dirs.append(Settings.legacyModelDir.path)
            dirs.append(contentsOf: Settings.previousModelDirs.map(\.path))
        }
        return try resolveModels(in: dirs)
    }

    /// Separated from Settings so discovery order can be tested with empty
    /// fixture files rather than multi-GB checkpoints. A pure Q8_0 LM halves
    /// decode bandwidth; the BF16 LM remains the fallback when Q8_0 is absent.
    static func resolveModels(in dirs: [String]) throws -> (model: String, mmproj: String) {
        for version in ["1.8", "1.6"] {
            for dir in dirs {
                let stem = dir + "/PaddleOCR-VL-\(version)-GGUF"
                let mmproj = stem + "-mmproj.gguf"
                for model in [stem + "-Q8_0.gguf", stem + ".gguf"] {
                    if FileManager.default.fileExists(atPath: model),
                       FileManager.default.fileExists(atPath: mmproj)
                    {
                        return (model, mmproj)
                    }
                }
            }
        }
        let location = dirs.first ?? "未配置模型目录"
        throw OcrError.modelMissing("目录 \(location) 下缺少 PaddleOCR-VL-1.8-GGUF{,-mmproj}.gguf")
    }

    // MARK: - Process

    private static func encodePNG(_ image: CGImage) throws -> Data {
        guard let png = NSBitmapImageRep(cgImage: image)
            .representation(using: .png, properties: [:])
        else {
            throw OcrError.processFailed("PNG 编码失败")
        }
        return png
    }

    private static func writeTempPNG(_ image: CGImage) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurashot-ocr-\(UUID().uuidString).png")
        try encodePNG(image).write(to: url)
        return url
    }

    /// PaddleOCR-VL was trained behind this exact chat template (see the
    /// GGUF's tokenizer.chat_template: "<|begin_of_sentence|>User: ...\n"
    /// "Assistant:\n"). Sending the bare task prefix "OCR:" puts the model
    /// off-distribution: it never emits EOS and hallucinates page after page
    /// of garbage until the token cap — that was both the slowness and the
    /// garbled output. With the full template it stops right after the real
    /// text (~3x faster and clean output, verified on doc + screenshot
    /// samples).
    private static let ocrPrompt =
        "<|begin_of_sentence|>User: <|IMAGE_START|><|IMAGE_PLACEHOLDER|><|IMAGE_END|>"
            + "OCR:\nAssistant:\n"

    private final class CLIExecutionState: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    private static func runCLI(cli: String, model: String, mmproj: String, image: URL) async throws -> String {
        let process = Process()
        let cancellation = CLIExecutionState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.executableURL = URL(fileURLWithPath: cli)
                process.arguments = [
                    "-m", model,
                    "--mmproj", mmproj,
                    "-p", ocrPrompt,
                    "--image", image.path,
                    "-n", "2048",
                    "--backend", "metal",
                    "--ctx", "8192",
                ]
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                var stdoutData = Data()
                var stderrData = Data()
                let lock = NSLock()
                var resumed = false
                let finish: (Result<String, Error>) -> Void = { result in
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(with: result)
                }

                stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                    lock.lock()
                    stdoutData.append(handle.availableData)
                    lock.unlock()
                }
                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    lock.lock()
                    stderrData.append(handle.availableData)
                    lock.unlock()
                }

                // Generous timeout: cold model load on a big image can be slow.
                let watchdog = DispatchWorkItem {
                    process.terminate()
                    finish(.failure(OcrError.processFailed("超时（120s）")))
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: watchdog)

                process.terminationHandler = { proc in
                    watchdog.cancel()
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    // Process exit does NOT imply the pipe was drained by
                    // the handlers — whatever is still buffered would be
                    // lost, truncating the tail of the output. The process
                    // is dead, so these reads hit EOF immediately.
                    let outTail = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    let errTail = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    lock.lock()
                    stdoutData.append(outTail)
                    stderrData.append(errTail)
                    let out = stdoutData
                    let err = stderrData
                    lock.unlock()
                    if cancellation.isCancelled {
                        finish(.failure(CancellationError()))
                        return
                    }
                    guard proc.terminationStatus == 0 else {
                        let detail = String(data: err, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "exit \(proc.terminationStatus)"
                        finish(.failure(OcrError.processFailed(detail)))
                        return
                    }
                    finish(.success(String(data: out, encoding: .utf8) ?? ""))
                }

                guard !Task.isCancelled else {
                    cancellation.cancel()
                    watchdog.cancel()
                    finish(.failure(CancellationError()))
                    return
                }
                do {
                    try process.run()
                    // Covers cancellation between the guard above and run().
                    if Task.isCancelled {
                        cancellation.cancel()
                        process.terminate()
                    }
                } catch {
                    watchdog.cancel()
                    if Task.isCancelled || cancellation.isCancelled {
                        finish(.failure(CancellationError()))
                    } else {
                        finish(.failure(OcrError.processFailed(error.localizedDescription)))
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
            if process.isRunning {
                process.terminate()
            }
        }
    }
}
