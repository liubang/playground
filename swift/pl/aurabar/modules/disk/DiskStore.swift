import Foundation

/// Disk throughput, boot volume capacity and on-demand process rankings.
@MainActor
final class DiskStore: ObservableObject {
    @Published private(set) var transfer = TransferReadings()
    @Published private(set) var volume: DiskSampler.VolumeInfo?
    @Published private(set) var topProcesses: DiskProcessRanking = .sampling

    private var processSampleTask: Task<Void, Never>?
    private lazy var sampler = SamplingController(
        interval: StatsTrend.sampleInterval,
        onStart: { [weak self] in self?.restartSampling() },
        onTick: { [weak self] in self?.sample() },
    )

    deinit {
        processSampleTask?.cancel()
    }

    func statusItemVisibilityChanged(_ visible: Bool) {
        sampler.statusItemVisibilityChanged(visible)
    }

    func popoverVisibilityChanged(_ open: Bool) {
        guard sampler.popoverOpen != open else { return }
        sampler.popoverVisibilityChanged(open)
        if open {
            startProcessSampling()
        } else {
            processSampleTask?.cancel()
            processSampleTask = nil
            if topProcesses != .sampling {
                topProcesses = .sampling
            }
        }
    }

    private func restartSampling() {
        transfer = TransferReadings()
        sample()
    }

    private func sample() {
        let next = DiskSampler.bootVolume()
        if volume != next {
            volume = next
        }
        let counters = DiskSampler.deviceBytes()
        transfer.sample(counters, at: .now)
    }

    /// Keep process scans off the main actor and independent of the status item's timer.
    private func startProcessSampling() {
        processSampleTask = Task.detached(priority: .utility) { [weak self] in
            var readings = DiskProcessReadings()
            var isFirstScan = true
            while !Task.isCancelled {
                let time = ContinuousClock.now
                let counters = DiskSampler.processBytes()
                guard !Task.isCancelled else { return }
                let ranking = readings.sample(counters, at: time)
                await self?.ingestProcesses(ranking)

                // Prime the first visible rate quickly; keep a low cadence even when reads fail.
                let delay: Duration = .seconds(isFirstScan && ranking == .sampling ? 1 : DiskProcessReadings.refreshSeconds)
                isFirstScan = false
                do {
                    try await Task.sleep(for: delay, tolerance: .milliseconds(250))
                } catch {
                    return
                }
            }
        }
    }

    private func ingestProcesses(_ ranking: DiskProcessRanking) {
        guard !Task.isCancelled, sampler.popoverOpen, topProcesses != ranking else { return }
        topProcesses = ranking
    }
}

struct DiskProcessSample: Identifiable, Equatable, Sendable {
    let id: ProcessIdentity
    let name: String
    let bytesPerSecond: Double
}

enum DiskProcessRanking: Equatable, Sendable {
    case sampling
    case unavailable
    case ready(read: [DiskProcessSample], write: [DiskProcessSample])
}

/// One baseline per open panel. Never treat cumulative counters on first sight as activity.
struct DiskProcessReadings {
    static let refreshSeconds = 4
    static let limit = 5

    private var baseline: (at: ContinuousClock.Instant, bytes: [ProcessIdentity: DiskSampler.ProcessBytes])?

    mutating func sample(
        _ counters: [ProcessIdentity: DiskSampler.ProcessBytes],
        at time: ContinuousClock.Instant,
        nameForProcess: (ProcessIdentity) -> String = DiskSampler.processName,
    ) -> DiskProcessRanking {
        guard !counters.isEmpty else {
            baseline = nil
            return .unavailable
        }
        let previous = baseline
        baseline = (time, counters)
        guard let previous else { return .sampling }
        let elapsed = previous.at.duration(to: time)
        // Don't average across sleep or a stalled sampler.
        guard elapsed > .zero, elapsed <= .seconds(Self.refreshSeconds * 3) else { return .sampling }

        typealias Delta = (id: ProcessIdentity, bytes: UInt64)
        var reads: [Delta] = []
        var writes: [Delta] = []
        var measured = false
        for (id, current) in counters {
            guard let old = previous.bytes[id], current.read >= old.read, current.written >= old.written
            else { continue }
            measured = true
            let read = current.read - old.read
            let written = current.written - old.written
            if read > 0 {
                reads.append((id, read))
            }
            if written > 0 {
                writes.append((id, written))
            }
        }
        guard measured else { return .sampling }

        let seconds = elapsed / .seconds(1)
        var names: [ProcessIdentity: String] = [:]
        func top(_ deltas: [Delta]) -> [DiskProcessSample] {
            let sorted = deltas.sorted {
                $0.bytes == $1.bytes ? $0.id.pid < $1.id.pid : $0.bytes > $1.bytes
            }
            return sorted.prefix(Self.limit).map { delta in
                // A process on both lists is resolved only once per scan.
                let pid = delta.id.pid
                let name = names[delta.id] ?? nameForProcess(delta.id)
                let displayName = name.isEmpty ? "进程 \(pid)" : name
                names[delta.id] = displayName
                return DiskProcessSample(id: delta.id, name: displayName, bytesPerSecond: Double(delta.bytes) / seconds)
            }
        }
        return .ready(read: top(reads), write: top(writes))
    }
}
