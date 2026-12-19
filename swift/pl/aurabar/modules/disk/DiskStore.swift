import Foundation

/// Disk throughput, boot volume capacity and on-demand process rankings.
@MainActor
final class DiskStore: ObservableObject {
    @Published private(set) var transfer = TransferReadings()
    @Published private(set) var capacity = MetricSnapshot<DiskSampler.VolumeInfo>()
    @Published private(set) var topProcesses: DiskProcessRanking = .sampling

    private let capacityQueue = DispatchQueue(label: "AuraBar.disk-capacity", qos: .utility)
    private var capacityReadings = DiskCapacityReadings()
    private var capacityDeadline: Task<Void, Never>?
    private var processSampleTask: Task<Void, Never>?
    private var demand: PanelDemand = .none
    private lazy var sampler = SamplingController(
        interval: StatsTrend.sampleInterval,
        onStart: { [weak self] in self?.restartSampling() },
        onTick: { [weak self] in self?.sample() },
    )
    private lazy var capacitySampler = SamplingController(
        interval: DiskCapacityReadings.refreshSeconds,
        tolerance: 10,
        onStart: { [weak self] in self?.refreshCapacity(reusingFreshReading: true) },
        onTick: { [weak self] in self?.refreshCapacity() },
        firstTickDelay: { [weak self] in self?.capacityReadings.nextRefreshDelay(at: .now) },
    )

    deinit {
        capacityDeadline?.cancel()
        processSampleTask?.cancel()
    }

    func statusItemVisibilityChanged(_ visible: Bool) {
        sampler.statusItemVisibilityChanged(visible)
    }

    func panelDemandChanged(_ next: PanelDemand) {
        guard demand != next else { return }
        demand = next
        sampler.popoverVisibilityChanged(next.isVisible)
        capacitySampler.popoverVisibilityChanged(next.isVisible)
        if next.needsDetails, sampler.isActive {
            startProcessSampling()
        } else {
            stopProcessSampling()
        }
    }

    func systemWillSleep() {
        sampler.systemWillSleep()
        capacitySampler.systemWillSleep()
        stopProcessSampling()
    }

    func systemDidWake() {
        // A new timer starts with a fresh device baseline, never the last
        // cumulative counters from before sleep.
        sampler.systemDidWake()
        capacitySampler.systemDidWake()
        stopProcessSampling()
        if demand.needsDetails {
            startProcessSampling()
        }
    }

    private func restartSampling() {
        transfer.resetBaseline(at: .now)
        sample()
    }

    private func sample() {
        let counters = DiskSampler.deviceBytes()
        transfer.sample(counters, at: .now)
    }

    private func refreshCapacity(reusingFreshReading: Bool = false) {
        let shouldStart = capacityReadings.begin(at: .now, reusingFreshReading: reusingFreshReading)
        publishCapacity()
        guard shouldStart else { return }
        capacityDeadline = Task { [weak self] in
            do {
                try await Task.sleep(for: DiskCapacityReadings.timeout)
            } catch {
                return
            }
            guard let self else { return }
            capacityReadings.expireIfNeeded(at: .now)
            publishCapacity()
        }
        // A blocked Foundation query must not occupy the main actor or the
        // cooperative executor. Keep its single slot until it actually returns.
        capacityQueue.async { [weak self] in
            let volume = DiskSampler.bootVolume()
            Task { @MainActor [weak self] in self?.finishCapacity(volume) }
        }
    }

    private func finishCapacity(_ volume: DiskSampler.VolumeInfo?) {
        capacityDeadline?.cancel()
        capacityDeadline = nil
        capacityReadings.finish(volume, at: .now)
        publishCapacity()
    }

    private func publishCapacity() {
        let next = capacityReadings.snapshot
        if capacity != next {
            capacity = next
        }
    }

    private func stopProcessSampling() {
        processSampleTask?.cancel()
        processSampleTask = nil
        if topProcesses != .sampling {
            topProcesses = .sampling
        }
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
        guard !Task.isCancelled, sampler.isActive, demand.needsDetails, topProcesses != ranking else { return }
        topProcesses = ranking
    }
}

/// One capacity query at a time, even across panel closes and timeouts.
struct DiskCapacityReadings {
    static let refreshSeconds: TimeInterval = 60
    static let timeout: Duration = .seconds(5)
    private static let staleAfter: Duration = .seconds(90)
    private static let keepFor: Duration = .seconds(300)

    private(set) var snapshot = MetricSnapshot<DiskSampler.VolumeInfo>()
    private var startedAt: ContinuousClock.Instant?

    /// Reopening a page reuses its last good reading without postponing
    /// the next refresh by another full interval.
    func nextRefreshDelay(at time: ContinuousClock.Instant) -> TimeInterval? {
        guard startedAt == nil, snapshot.state == .live, let sampledAt = snapshot.sampledAt else { return nil }
        return max(0, Self.refreshSeconds - sampledAt.duration(to: time) / .seconds(1))
    }

    mutating func begin(at time: ContinuousClock.Instant, reusingFreshReading: Bool = false) -> Bool {
        expireIfNeeded(at: time)
        guard startedAt == nil else { return false }
        if reusingFreshReading, (nextRefreshDelay(at: time) ?? 0) > 0 {
            return false
        }
        let age = snapshot.sampledAt?.duration(to: time) ?? .zero
        if snapshot.state != .live || age >= Self.staleAfter {
            snapshot.invalidate(.collecting, at: time, keepFor: Self.keepFor)
        }
        startedAt = time
        return true
    }

    mutating func expireIfNeeded(at time: ContinuousClock.Instant) {
        guard let startedAt, startedAt.duration(to: time) >= Self.timeout else { return }
        snapshot.invalidate(.unavailable, at: time, keepFor: Self.keepFor)
    }

    mutating func finish(_ volume: DiskSampler.VolumeInfo?, at time: ContinuousClock.Instant) {
        guard let startedAt else { return }
        self.startedAt = nil
        if let volume, startedAt.duration(to: time) < Self.timeout {
            snapshot.record(volume, at: time)
        } else {
            snapshot.invalidate(.unavailable, at: time, keepFor: Self.keepFor)
        }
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
