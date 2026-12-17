import AppKit
import Foundation

enum OcrError: LocalizedError {
    case cliMissing(String)
    case modelMissing(String)
    case processFailed(String)
    case invalidStructuredResult(String)
    case emptyResult

    var errorDescription: String? {
        switch self {
        case let .cliMissing(detail):
            "找不到 OCR 引擎程序（mllm_server / mllm_cli）。\(detail)"
        case let .modelMissing(detail):
            "找不到 PaddleOCR-VL 模型文件。\(detail)"
        case let .processFailed(detail):
            "识别失败：\(detail)"
        case let .invalidStructuredResult(detail):
            detail
        case .emptyResult:
            "没有识别出文字"
        }
    }
}

/// Lifecycle of the brpc profiling output directory (--rpc_profiling_dir).
///
/// Every /hotspots/* or /pprof/* request drops a new `<timestamp>.{cpu,heap}`
/// file plus a `<timestamp>.{cpu,heap}.cache` directory under a per-binary
/// checksum subdir, and brpc never removes them. Sweep them here: keep the
/// newest few profiles unconditionally and drop anything older than the
/// retention window, both on launch and every few hours while running.
enum ProfilingStorage {
    /// Retention window for old profiles.
    static let retention: TimeInterval = 7 * 24 * 60 * 60
    /// Newest profiles always kept regardless of age.
    static let keepNewest = 5
    /// How often the running app sweeps the directory.
    static let sweepInterval: TimeInterval = 6 * 60 * 60

    static var defaultDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Caches/AuraShot/profiling")
    }

    static func startPeriodicCleanup() {
        _ = scheduler
    }

    /// Static-lazy: initialized once, thread-safe, the timer self-retains
    /// through this property for the lifetime of the process.
    private static let scheduler: DispatchSourceTimer = {
        // Immediate first sweep runs on the timer's own queue, not in init.
        sweepNow()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(
            deadline: .now() + sweepInterval,
            repeating: sweepInterval,
            leeway: .seconds(300),
        )
        timer.setEventHandler { sweepNow() }
        timer.resume()
        return timer
    }()

    static func sweepNow() {
        prune(in: defaultDirectory, retention: retention, keepNewest: keepNewest, now: Date())
    }

    /// Prunes `root`: for each immediate subdirectory (one per binary
    /// checksum), sort entries by name — brpc timestamps make the name
    /// order chronological — keep the newest `keepNewest` profiles (a
    /// profile is the `.cpu`/`.heap` file plus its `.cache` sibling), and
    /// delete anything else older than `now - retention`. Emptied
    /// checksum directories are removed too.
    static func prune(
        in root: URL,
        retention: TimeInterval = ProfilingStorage.retention,
        keepNewest: Int = ProfilingStorage.keepNewest,
        now: Date = Date(),
    ) {
        let fm = FileManager.default
        let cutoff = now.addingTimeInterval(-retention)
        guard let subdirs = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [],
        ) else {
            return
        }
        for dir in subdirs {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let entries = try? fm.contentsOfDirectory(
                      at: dir,
                      includingPropertiesForKeys: [.contentModificationDateKey],
                      options: [],
                  )
            else { continue }
            let sorted = entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
            var keptBases = Set<String>()
            for entry in sorted.reversed() {
                let name = entry.lastPathComponent
                let base = name.hasSuffix(".cache")
                    ? String(name.dropLast(".cache".count))
                    : name
                if keptBases.count < keepNewest || keptBases.contains(base) {
                    if keptBases.count < keepNewest {
                        keptBases.insert(base)
                    }
                    continue
                }
                let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast
                if modified < cutoff {
                    try? fm.removeItem(at: entry)
                }
            }
            if (try? fm.contentsOfDirectory(atPath: dir.path))?.isEmpty == true {
                try? fm.removeItem(at: dir)
            }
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
    static let translation = MllmServerClient(
        port: 8311,
        logName: "mllm_translation_server",
        contextSize: MllmTranslationEngine.serverContextSize,
    )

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
        /// Model loaded by our child; nil for external servers.
        var model: String?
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

    let baseURL: URL
    private let port: Int
    private let logName: String
    let contextSize: Int
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 300
        return URLSession(configuration: config)
    }()

    init(port: Int = 8310, logName: String = "mllm_server", contextSize: Int = 8192) {
        self.port = port
        self.logName = logName
        self.contextSize = contextSize
        baseURL = URL(string: "http://127.0.0.1:\(port)")!
        // Profiles written by /hotspots/* accumulate under
        // ~/Library/Caches/AuraShot/profiling and nothing else prunes
        // them; sweep once now and then periodically while running.
        ProfilingStorage.startPeriodicCleanup()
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
        _status.model = nil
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
        _status = Status(phase: .booting, binary: binary, model: model)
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
        let home = NSHomeDirectory()
        let supportDir = URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Application Support/AuraShot")
        let logURL = supportDir.appendingPathComponent("\(logName).log")
        let errURL = supportDir.appendingPathComponent("\(logName).err.log")
        // brpc writes collected profiles under ./rpc_data/profiling by
        // default; a LaunchServices-launched GUI app's cwd is not
        // writable, so move it under Library/Caches. NOTE: the path MUST
        // NOT contain spaces — brpc builds its pprof shell command by
        // plain string concatenation (hotspots_service.cpp:505, no
        // quoting), and "Application Support" would split the profile
        // path in half (".../Application: stat ... no such file").
        let profilingDir = ProfilingStorage.defaultDirectory
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = [
            "--model", model,
            "--mmproj", mmproj,
            "--backend", "metal",
            "--ctx", String(contextSize),
            "--listen", "127.0.0.1",
            "--port", String(port),
            "--log_file", logURL.path,
            "--rpc_profiling_dir", profilingDir.path,
        ]
        // The bundled mllm_server is built with gperftools (brpc's
        // /pprof/profile + /pprof/heap + /hotspots/*). Heap sampling is off
        // unless TCMALLOC_SAMPLE_PARAMETER is set (512 KiB, brpc's recommended
        // value); the overhead is negligible and keeps the heap profiler usable.
        var env = ProcessInfo.processInfo.environment
        if env["TCMALLOC_SAMPLE_PARAMETER"] == nil {
            env["TCMALLOC_SAMPLE_PARAMETER"] = "524288"
        }
        // On macOS brpc's /hotspots/{cpu,heap} HTML pages shell out to the
        // standalone google/pprof binary and refuse to run without
        // GOOGLE_PPROF_BINARY_PATH; the raw /pprof/* endpoints don't need it.
        // LaunchServices hands the app a minimal environment, so probe the
        // usual install locations. pprof also spawns llvm-symbolizer/addr2line
        // via PATH, which is equally minimal — widen it with the same dirs.
        let pprofPath = env["GOOGLE_PPROF_BINARY_PATH"] ?? ""
        if pprofPath.isEmpty || !FileManager.default.isExecutableFile(atPath: pprofPath) {
            let candidates = [
                "\(home)/.go/bin/pprof",
                "/opt/homebrew/bin/pprof",
                "/usr/local/bin/pprof",
            ]
            if let found = candidates.first(where: {
                FileManager.default.isExecutableFile(atPath: $0)
            }) {
                env["GOOGLE_PPROF_BINARY_PATH"] = found
            }
        }
        let extraDirs = [
            "\(home)/.go/bin",
            "/opt/homebrew/opt/llvm/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ]
        let currentPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        var seenDirs = Set<String>()
        let pathDirs = (currentPath.split(separator: ":").map(String.init) + extraDirs)
            .filter { seenDirs.insert($0).inserted }
        env["PATH"] = pathDirs.joined(separator: ":")
        proc.environment = env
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
                return fail("进程提前退出（日志见 ~/Library/Application Support/AuraShot/\(logName).log）")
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
        return fail("等待就绪超时（180s，日志见 ~/Library/Application Support/AuraShot/\(logName).log）")
    }

    /// Manual restart from the settings UI: kills our child (if any) and
    /// boots again. A healthy EXTERNAL server on the port is left alone
    /// (and would make the boot fail on the bind).
    func restart(binary: String, model: String, mmproj: String) async -> Bool {
        terminate()
        return await start(binary: binary, model: model, mmproj: mmproj)
    }

    /// POST /v1/ocr with a base64 PNG and a PaddleOCR-VL task prefix.
    func ocr(png: Data, maxTokens: Int, prompt: String) async throws -> String {
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/ocr"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "image": png.base64EncodedString(),
            "prompt": prompt,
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
        try await recognize(image, task: .text)
    }

    func recognize(_ image: CGImage, task: OcrTask) async throws -> [OcrBlock] {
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

        if task == .automatic {
            return try await Self.recognizeAutomatically(
                image,
                recognizeText: { try await self.recognizeText(image, task: $0) },
                recognizeGeometry: { try await VisionOcrEngine().recognizeGeometry(image) },
            )
        }
        if task != .text {
            let raw = try await recognizeText(image, task: task)
            let output: String
            switch task {
            case .automatic, .text:
                preconditionFailure("handled elsewhere")
            case .table:
                output = try Self.markdownTable(from: raw)
            case .formula:
                output = Self.cleanFormula(raw)
            }
            guard !output.isEmpty else { throw OcrError.emptyResult }
            try Task.checkCancellation()
            return [OcrBlock(
                rect: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                text: output,
                kind: task.blockKind,
                confidence: 1.0,
            )]
        }

        // Vision supplies stable reading-order geometry while the model
        // produces higher-quality text. Both requests run concurrently.
        async let visionBlocks = VisionOcrEngine().recognize(image)
        let text = try await recognizeText(image, task: task)
        let trimmed = Self.cleanRecognizedText(text)
        guard !trimmed.isEmpty else { throw OcrError.emptyResult }

        let geometry = try? await visionBlocks
        try Task.checkCancellation()
        return Self.align(visionBlocks: geometry ?? [], refinedText: trimmed, image: image)
    }

    /// Vision's existing text pass supplies both the table gate and the
    /// fallback text boxes. Run it alongside generic OCR, never a second time.
    static func recognizeAutomatically(
        _ image: CGImage,
        recognizeText: (OcrTask) async throws -> String,
        recognizeGeometry: @Sendable () async throws -> [OcrBlock],
    ) async throws -> [OcrBlock] {
        async let visionBlocks = try? recognizeGeometry()
        let raw = try await recognizeText(.text)
        try Task.checkCancellation()
        let fullImageRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        if let formula = automaticFormula(from: raw) {
            return [OcrBlock(rect: fullImageRect, text: formula, kind: .formula, confidence: 1.0)]
        }

        let trimmed = cleanRecognizedText(raw)
        let geometry = await visionBlocks ?? []
        try Task.checkCancellation()
        guard !trimmed.isEmpty || !geometry.isEmpty else { throw OcrError.emptyResult }
        let layout = OcrTableLayout(geometry)
        if layout.hasAlignedColumns, !looksLikeCodeOrLog(layout.rows) {
            if let markdown = automaticMarkdownTable(from: raw, visualRows: layout.rows) {
                return [OcrBlock(rect: fullImageRect, text: markdown, kind: .table, confidence: 1.0)]
            }
            // A fenced source block is not a failed table recognition.
            if !trimmed.hasPrefix("```"),
               let markdown = try await probeTable(
                   visualRows: layout.rows, plainText: trimmed.isEmpty ? nil : trimmed, recognizeText: recognizeText,
               )
            {
                return [OcrBlock(rect: fullImageRect, text: markdown, kind: .table, confidence: 1.0)]
            }
        }
        try Task.checkCancellation()
        let ordered = OcrReadingOrder.sort(geometry, imageWidth: fullImageRect.width)
        return trimmed.isEmpty ? ordered : align(visionBlocks: ordered, refinedText: trimmed, image: image)
    }

    private static func probeTable(
        visualRows: [[String]],
        plainText: String?,
        recognizeText: (OcrTask) async throws -> String,
    ) async throws -> String? {
        try Task.checkCancellation()
        do {
            // Generic OCR often reads only part of a real table. Retry once
            // when the source layout supports it, never on a plain crop.
            let raw = try await recognizeText(.table)
            try Task.checkCancellation()
            return automaticMarkdownTable(from: raw, visualRows: visualRows, plainText: plainText)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            NSLog("AuraShot: automatic table probe failed; keeping plain OCR: \(error.localizedDescription)")
            return nil
        }
    }

    private static func looksLikeCodeOrLog(_ rows: [[String]]) -> Bool {
        // Only use repeated, explicit source syntax as negative evidence.
        // Sentence length or punctuation alone would reject description tables.
        let assignment = #"^(?:(?:let|var|const)\s+[\p{L}_][\p{L}\p{N}_.]*\s*(?:[:=])|[\p{L}_][\p{L}\p{N}_.]*\s*=\s*[^=].*;\s*$)"#
        let logLine = #"^\[?(?:\d{4}-\d{2}-\d{2}[T ])?\d{2}:\d{2}:\d{2}(?:[.,]\d+)?\]?\s+\[?(?:TRACE|DEBUG|INFO|WARN(?:ING)?|ERROR|FATAL)\b"#
        return rows.allSatisfy { row in
            let line = row.joined(separator: " ")
            return line.range(of: assignment, options: .regularExpression) != nil
                || line.range(of: logLine, options: .regularExpression) != nil
        }
    }

    /// Generic OCR emits display-math delimiters or a leading TeX command for
    /// formula crops. Requiring the whole result to look mathematical avoids
    /// turning a prose document that merely quotes one formula into LaTeX.
    static func automaticFormula(from text: String) -> String? {
        let source = strippingCodeFence(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { return nil }
        let pairs = [("$$", "$$"), ("\\[", "\\]"), ("\\(", "\\)"), ("$", "$")]
        let wrapped = pairs.contains { open, close in
            source.hasPrefix(open) && source.hasSuffix(close) && source.count > open.count + close.count
        }
        let cleaned = cleanFormula(source)
        let hasCommand = cleaned.range(of: #"\\[A-Za-z]+"#, options: .regularExpression) != nil
        let hasMathSyntax = cleaned.contains { "=^_{}+-*/<>".contains($0) }
        if wrapped, hasCommand || hasMathSyntax {
            return cleaned
        }
        guard hasCommand else { return nil }
        return source.hasPrefix("\\") && hasMathSyntax ? cleaned : nil
    }

    static func automaticMarkdownTable(from text: String, visualRows: [[String]], plainText: String? = nil) -> String? {
        let source = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if source.hasPrefix("```") {
            guard source.hasSuffix("```"), let firstLine = source.split(whereSeparator: \.isNewline).first,
                  ["```", "```html", "```xml"].contains(firstLine.trimmingCharacters(in: .whitespaces).lowercased())
            else { return nil }
        }
        return OcrTableHTMLDecoder.markdown(
            from: strippingCodeFence(source),
            visualRows: visualRows,
            plainText: plainText,
        )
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

    /// Formula Recognition returns LaTeX, occasionally wrapped in a Markdown
    /// fence or display-math delimiters. Keep one canonical raw-LaTeX form so
    /// copying the result never produces nested $$ / \[ \] delimiters.
    static func cleanFormula(_ text: String) -> String {
        var cleaned = strippingCodeFence(text)
            .replacingOccurrences(of: "<nl>", with: "\n")
            .replacingOccurrences(of: "▁", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pairs = [("$$", "$$"), ("\\[", "\\]"), ("\\(", "\\)"), ("$", "$")]
        for (open, close) in pairs
            where cleaned.hasPrefix(open) && cleaned.hasSuffix(close)
            && cleaned.count > open.count + close.count
        {
            cleaned = String(cleaned.dropFirst(open.count).dropLast(close.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        return cleaned
    }

    /// Converts PaddleOCR-VL's HTML table (including row/column spans) into a
    /// portable Markdown table. XML parsing also handles nested inline tags,
    /// escaped entities, and <br> without lossy regular-expression scraping.
    static func markdownTable(from text: String) throws -> String {
        let cleaned = strippingCodeFence(text)
        guard let markdown = OcrTableHTMLDecoder.markdown(from: cleaned), !markdown.isEmpty else {
            throw OcrError.invalidStructuredResult("模型未返回可解析的表格，请框选完整表格后重试")
        }
        return markdown
    }

    private static func strippingCodeFence(_ text: String) -> String {
        var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.hasPrefix("```") else { return cleaned }
        if let newline = cleaned.firstIndex(of: "\n") {
            cleaned = String(cleaned[cleaned.index(after: newline)...])
        } else {
            cleaned = cleaned.replacingOccurrences(of: "```", with: "")
        }
        if let closing = cleaned.range(of: "```", options: .backwards) {
            cleaned = String(cleaned[..<closing.lowerBound])
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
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
    private func recognizeText(_ image: CGImage, task: OcrTask) async throws -> String {
        try Task.checkCancellation()
        // 1. A healthy server is already up (spawned by us earlier, or by
        //    the user by hand).
        if await server.isHealthy() {
            do {
                return try await server.ocr(
                    png: Self.encodePNG(image),
                    maxTokens: task.maxTokens,
                    prompt: task.prompt,
                )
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
                return try await server.ocr(
                    png: Self.encodePNG(image),
                    maxTokens: task.maxTokens,
                    prompt: task.prompt,
                )
            }
        }
        // 3. One-shot CLI fallback (pays a cold model load per call).
        try Task.checkCancellation()
        let cli = try Self.resolveCLI()
        let (model, mmproj) = try Self.resolveModels()
        let imageURL = try Self.writeTempPNG(image)
        defer { try? FileManager.default.removeItem(at: imageURL) }
        return try await Self.runCLI(
            cli: cli,
            model: model,
            mmproj: mmproj,
            image: imageURL,
            task: task,
        )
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
    private static func ocrPrompt(for task: OcrTask) -> String {
        "<|begin_of_sentence|>User: <|IMAGE_START|><|IMAGE_PLACEHOLDER|><|IMAGE_END|>"
            + "\(task.prompt)\nAssistant:\n"
    }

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

    private static func runCLI(
        cli: String,
        model: String,
        mmproj: String,
        image: URL,
        task: OcrTask,
    ) async throws -> String {
        let process = Process()
        let cancellation = CLIExecutionState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.executableURL = URL(fileURLWithPath: cli)
                process.arguments = [
                    "-m", model,
                    "--mmproj", mmproj,
                    "-p", ocrPrompt(for: task),
                    "--image", image.path,
                    "-n", String(task.maxTokens),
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

/// Verify ordered text, not just the shape of the table. A character bag
/// could approve swapped amounts or swallow a small caption in a large table.
/// Normalization and comparison take linear time and preserve punctuation.
private enum OcrTableTextEvidence {
    private struct Row {
        let cells: [String]
        let compact: String
        let numbers: [Substring]

        init(_ parts: [String]) {
            let normalized = parts.map(OcrTableTextEvidence.normalized)
            cells = normalized.map { $0.filter { !$0.isWhitespace } }
            compact = cells.joined()
            numbers = normalized.flatMap { $0.split { !$0.isNumber } }
        }
    }

    static func matches(tableRows: [[String]], visualRows: [[String]], plainText: String?) -> Bool {
        let table = tableRows.map(Row.init).filter { !$0.compact.isEmpty }
        let visual = visualRows.map(Row.init).filter { !$0.compact.isEmpty }
        let tableText = table.map(\.compact).joined()
        guard !tableText.isEmpty, !visual.isEmpty else { return false }

        let exactVisualMatch: Bool
        if table.count == visual.count {
            let pairs = zip(table, visual)
            guard pairs.allSatisfy({ tableRow, visualRow in
                guard tableRow.numbers == visualRow.numbers else { return false }
                // Compare cell boundaries when Vision saw the same number
                // of separated cells. Otherwise it may have joined a pair.
                let nonempty = tableRow.cells.filter { !$0.isEmpty }
                if nonempty.count == visualRow.cells.count {
                    return zip(nonempty, visualRow.cells).allSatisfy(resembles)
                }
                return resembles(tableRow.compact, visualRow.compact)
            }) else { return false }
            exactVisualMatch = pairs.allSatisfy { $0.compact == $1.compact }
        } else {
            // A visually wrapped row may have a different line count, but
            // its text and numeric boundaries must still be accounted for.
            guard tableText == visual.map(\.compact).joined(),
                  table.flatMap(\.numbers) == visual.flatMap(\.numbers)
            else { return false }
            exactVisualMatch = true
        }

        guard let plainText else { return true }
        let compact = normalized(plainText).filter { !$0.isWhitespace }
        if compact == tableText {
            return true
        }
        guard exactVisualMatch, !compact.isEmpty else { return false }

        // Paddle's generic prompt sometimes returns only the header of a
        // table. A prefix of complete rows is safe if Vision confirms all
        // of the specialized result, including the rows missing from OCR.
        var remaining = compact[...]
        for row in table {
            guard remaining.hasPrefix(row.compact) else { break }
            remaining = remaining.dropFirst(row.compact.count)
            if remaining.isEmpty {
                return true
            }
        }
        // Generic OCR may also read down columns. Check that exact order,
        // rather than accepting arbitrary permutations of the same values.
        let columnCount = table.map(\.cells.count).max() ?? 0
        var columns = Array(repeating: "", count: columnCount)
        for row in table {
            for (column, cell) in row.cells.enumerated() {
                columns[column].append(cell)
            }
        }
        return compact == columns.joined()
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "−", with: "-")
    }

    private static func resembles(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs {
            return true
        }
        // Allow one letter of OCR noise on a substantial row, but never
        // tolerate lost punctuation, a changed digit, or an omitted line.
        guard lhs.count >= 8, rhs.count >= 8 else { return false }
        var left = lhs[...]
        var right = rhs[...]
        while let first = left.first, first == right.first {
            left = left.dropFirst()
            right = right.dropFirst()
        }
        let leftLetter = left.first?.isLetter == true
        let rightLetter = right.first?.isLetter == true
        return leftLetter && left.dropFirst() == right
            || rightLetter && left == right.dropFirst()
            || leftLetter && rightLetter && left.dropFirst() == right.dropFirst()
    }
}

/// Decodes PaddleOCR-VL's HTML and native cell markers. Manual mode accepts
/// a table fragment; automatic mode must account for the whole capture.
private final class OcrTableHTMLDecoder: NSObject, XMLParserDelegate {
    private struct Cell {
        var text = ""
        var rowSpan = 1
        var colSpan = 1
    }

    private var rows: [[Cell]] = []
    private var currentRow: [Cell]?
    private var currentCell: Cell?
    private var hasTextOutsideCells = false

    static func markdown(from raw: String, visualRows: [[String]]? = nil, plainText: String? = nil) -> String? {
        guard let rows = parseRows(raw, wholeOutput: visualRows != nil) else { return nil }
        if let visualRows {
            // Count nonempty source cells, not column spans or Markdown padding.
            let populatedRows = rows.lazy.filter { row in
                row.lazy.filter { $0.text.contains(where: { !$0.isWhitespace }) }.prefix(2).count == 2
            }
            guard populatedRows.prefix(2).count == 2 else { return nil }
            guard OcrTableTextEvidence.matches(
                tableRows: rows.map { $0.map(\.text) },
                visualRows: visualRows,
                plainText: plainText,
            ) else { return nil }
        }
        return makeMarkdown(rows: rows, requiresExplicitColumns: visualRows != nil)
    }

    private static func parseRows(_ raw: String, wholeOutput: Bool) -> [[Cell]]? {
        guard let start = raw.range(of: "<table", options: .caseInsensitive) else {
            return rowsFromCellMarkers(raw, wholeOutput: wholeOutput)
        }
        guard let end = raw.range(
            of: "</table>",
            options: .caseInsensitive,
            range: start.upperBound ..< raw.endIndex,
        ) else { return nil }
        if wholeOutput, !raw[..<start.lowerBound].allSatisfy(\.isWhitespace)
            || !raw[end.upperBound...].allSatisfy(\.isWhitespace)
        {
            return nil
        }
        var fragment = String(raw[start.lowerBound ..< end.upperBound])
        fragment = fragment.replacingOccurrences(
            of: #"(?i)<br\s*/?>"#,
            with: "<br/>",
            options: .regularExpression,
        )
        // XML knows &amp;/&lt;/&gt;, but not HTML's named whitespace and math
        // entities. Normalize the entities commonly emitted inside table cells.
        for (entity, value) in [
            ("&nbsp;", " "), ("&ensp;", " "), ("&emsp;", " "),
            ("&times;", "×"), ("&divide;", "÷"), ("&le;", "≤"),
            ("&ge;", "≥"), ("&ne;", "≠"), ("&pm;", "±"),
        ] {
            fragment = fragment.replacingOccurrences(of: entity, with: value)
        }
        guard let data = "<root>\(fragment)</root>".data(using: .utf8) else { return nil }
        let decoder = OcrTableHTMLDecoder()
        let parser = XMLParser(data: data)
        parser.delegate = decoder
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), !decoder.rows.isEmpty, !wholeOutput || !decoder.hasTextOutsideCells else { return nil }
        return decoder.rows
    }

    /// PaddleOCR-VL 1.8 emits <fcel>cell<fcel>next<nl>... for many table
    /// crops instead of an HTML <table>. Every cell marker starts a new cell;
    /// <nl> ends the visual row. The marker variants are retained as boundaries
    /// even when the cell itself is empty.
    private static func rowsFromCellMarkers(_ raw: String, wholeOutput: Bool) -> [[Cell]]? {
        let markerPattern = #"(?i)<(?:fcel|ecel|xcel|lcel|ucel)>"#
        guard raw.range(of: markerPattern, options: .regularExpression) != nil else { return nil }
        let separator: Character = "\u{1F}"
        let delimited = raw.replacingOccurrences(of: "▁", with: " ")
            .replacingOccurrences(of: markerPattern, with: String(separator), options: .regularExpression)
        let fields = delimited.components(separatedBy: "<nl>")
            .map { $0.split(separator: separator, omittingEmptySubsequences: false) }
        var rows: [[Cell]] = []
        var implicitCell: (text: String, columnCount: Int)?
        for row in fields {
            let prefix = row.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // Some Paddle outputs omit the very first marker. A following
            // complete row must confirm the width, so an ordinary model
            // preamble is not inserted as the first cell in manual mode.
            if rows.isEmpty, row.count > 1, !prefix.isEmpty, !prefix.contains(where: \.isNewline) {
                implicitCell = (prefix, row.count)
            } else if wholeOutput, !prefix.isEmpty {
                return nil
            }
            if row.count > 1 {
                rows.append(row.dropFirst().map { Cell(text: String($0)) })
            }
        }
        guard !rows.isEmpty else { return nil }
        if let implicitCell {
            if rows.dropFirst().contains(where: { $0.count == implicitCell.columnCount }) {
                rows[0].insert(Cell(text: implicitCell.text), at: 0)
            } else if wholeOutput {
                return nil
            }
        }
        return rows
    }

    func parser(
        _: XMLParser,
        didStartElement elementName: String,
        namespaceURI _: String?,
        qualifiedName _: String?,
        attributes attributeDict: [String: String] = [:],
    ) {
        switch elementName.lowercased() {
        case "tr":
            if currentRow == nil {
                currentRow = []
            }
        case "td", "th":
            func span(_ name: String) -> Int {
                let value = attributeDict[name] ?? attributeDict.first { $0.key.lowercased() == name }?.value
                return min(100, max(1, Int(value ?? "") ?? 1))
            }
            currentCell = Cell(rowSpan: span("rowspan"), colSpan: span("colspan"))
        case "br":
            currentCell?.text.append("\n")
        default:
            break
        }
    }

    func parser(_: XMLParser, foundCharacters string: String) {
        appendText(string)
    }

    func parser(_: XMLParser, foundCDATA data: Data) {
        if let text = String(data: data, encoding: .utf8) {
            appendText(text)
        }
    }

    private func appendText(_ text: String) {
        if currentCell != nil {
            currentCell?.text.append(text)
        } else if !hasTextOutsideCells, text.contains(where: { !$0.isWhitespace }) {
            // Captions and unit annotations cannot be dropped in auto mode.
            hasTextOutsideCells = true
        }
    }

    func parser(
        _: XMLParser,
        didEndElement elementName: String,
        namespaceURI _: String?,
        qualifiedName _: String?,
    ) {
        switch elementName.lowercased() {
        case "td", "th":
            if let cell = currentCell {
                currentRow?.append(cell)
                currentCell = nil
            }
        case "tr":
            if let row = currentRow, !row.isEmpty {
                rows.append(row)
            }
            currentRow = nil
            currentCell = nil
        default:
            break
        }
    }

    private static func makeMarkdown(rows: [[Cell]], requiresExplicitColumns: Bool) -> String? {
        guard rows.count <= 256 else { return nil }
        // A carried span occupies its column in subsequent rows. Dictionary
        // presence (not text emptiness) marks occupancy, so genuinely blank
        // cells and merged-cell continuation cells retain their positions.
        var carried: [Int: Int] = [:] // column -> remaining rows
        var grid: [[Int: String]] = []
        for row in rows {
            let previous = carried
            var values = previous.mapValues { _ in "" }
            var column = 0
            for cell in row {
                placement: while true {
                    while values[column] != nil {
                        column += 1
                    }
                    guard column + cell.colSpan <= 100 else { return nil }
                    for offset in 0 ..< cell.colSpan {
                        if values[column + offset] != nil {
                            column += offset + 1
                            continue placement
                        }
                    }
                    break
                }
                values[column] = cell.text
                if cell.colSpan > 1 {
                    for offset in 1 ..< cell.colSpan {
                        values[column + offset] = ""
                    }
                }
                if cell.rowSpan > 1 {
                    for offset in 0 ..< cell.colSpan {
                        carried[column + offset] = cell.rowSpan - 1
                    }
                }
                column += cell.colSpan
            }
            for (index, remaining) in previous {
                if remaining <= 1 {
                    carried.removeValue(forKey: index)
                } else {
                    carried[index] = remaining - 1
                }
            }
            grid.append(values)
        }
        let columnCount = (grid.compactMap { $0.keys.max() }.max() ?? -1) + 1
        guard columnCount > 0 else { return nil }
        // A missing cell could be interior, not trailing. Auto mode must
        // not shift a value into the wrong column by guessing where to pad.
        guard !requiresExplicitColumns || grid.allSatisfy({ $0.count == columnCount }) else { return nil }
        let table = grid.map { values in
            (0 ..< columnCount).map { escape(values[$0] ?? "") }
        }
        var lines = [
            "| " + table[0].joined(separator: " | ") + " |",
            "| " + Array(repeating: "---", count: columnCount).joined(separator: " | ") + " |",
        ]
        lines.append(contentsOf: table.dropFirst().map { "| " + $0.joined(separator: " | ") + " |" })
        return lines.joined(separator: "\n")
    }

    private static func escape(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return normalized.components(separatedBy: "\n")
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }
            .joined(separator: "<br>")
            .replacingOccurrences(of: "|", with: "\\|")
    }
}
