import AppKit
import Combine
import Foundation
import os

/// Disk throughput and capacity, with external volumes and process rankings on demand.
@MainActor
final class DiskStore: ObservableObject {
    @Published private(set) var transfer = TransferReadings()
    @Published private(set) var capacity = MetricSnapshot<DiskSampler.VolumeInfo>()
    @Published private(set) var externalVolumes: DiskExternalVolumeReading = .collecting
    @Published private(set) var topProcesses: DiskProcessRanking = .sampling

    private let capacityQueue = DispatchQueue(label: "AuraBar.disk-capacity", qos: .utility)
    private var capacityReadings = DiskCapacityReadings()
    private var capacityDeadline: Task<Void, Never>?
    private let externalVolumeQueue = DispatchQueue(label: "AuraBar.external-volumes", qos: .utility)
    private var externalVolumeReadings = DiskExternalVolumeReadings()
    private var externalVolumeCancellation: OSAllocatedUnfairLock<Bool>?
    private var externalVolumeDeadline: Task<Void, Never>?
    private var externalVolumeChanges: AnyCancellable?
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
        onTick: { [weak self] in
            self?.refreshCapacity()
            self?.refreshExternalVolumes()
        },
        firstTickDelay: { [weak self] in self?.capacityReadings.nextRefreshDelay(at: .now) },
    )

    deinit {
        capacityDeadline?.cancel()
        externalVolumeDeadline?.cancel()
        externalVolumeCancellation?.withLock { $0 = true }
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
            startExternalVolumeSampling()
        } else {
            stopProcessSampling()
            stopExternalVolumeSampling()
        }
    }

    func systemWillSleep() {
        sampler.systemWillSleep()
        capacitySampler.systemWillSleep()
        stopProcessSampling()
        stopExternalVolumeSampling()
    }

    func systemDidWake() {
        // A new timer starts with a fresh device baseline, never the last
        // cumulative counters from before sleep.
        sampler.systemDidWake()
        capacitySampler.systemDidWake()
        stopProcessSampling()
        stopExternalVolumeSampling()
        if demand.needsDetails {
            startProcessSampling()
            startExternalVolumeSampling()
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

    private func startExternalVolumeSampling() {
        if externalVolumeChanges == nil {
            let center = NSWorkspace.shared.notificationCenter
            externalVolumeChanges = Publishers.Merge3(
                center.publisher(for: NSWorkspace.didMountNotification),
                center.publisher(for: NSWorkspace.didUnmountNotification),
                center.publisher(for: NSWorkspace.didRenameVolumeNotification),
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshExternalVolumes(invalidating: true) }
            }
        }
        refreshExternalVolumes(invalidating: true)
    }

    private func stopExternalVolumeSampling() {
        externalVolumeChanges?.cancel()
        externalVolumeChanges = nil
        externalVolumeReadings.stop()
        advanceExternalVolumeSampling(at: .now)
    }

    private func refreshExternalVolumes(invalidating: Bool = false) {
        guard demand.needsDetails, sampler.isActive else { return }
        let time = ContinuousClock.now
        externalVolumeReadings.requestRefresh(at: time, invalidating: invalidating)
        advanceExternalVolumeSampling(at: time)
    }

    private func advanceExternalVolumeSampling(at time: ContinuousClock.Instant) {
        if externalVolumeReadings.shouldCancelRead {
            externalVolumeCancellation?.withLock { $0 = true }
        }
        if externalVolumeReadings.beginIfNeeded(at: time) {
            // Capacity calls can block on a disk that disappears. Keep a single
            // worker slot, separate from the boot-volume query, until it returns.
            let cancelled = OSAllocatedUnfairLock(initialState: false)
            externalVolumeCancellation = cancelled
            externalVolumeQueue.async { [weak self] in
                // Submit progress and completion to the main queue in order.
                DiskSampler.scanExternalVolumes(shouldContinue: { !cancelled.withLock { $0 } }) { [weak self] progress in
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        let time = ContinuousClock.now
                        externalVolumeReadings.ingest(progress, at: time)
                        advanceExternalVolumeSampling(at: time)
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    externalVolumeCancellation = nil
                    let time = ContinuousClock.now
                    externalVolumeReadings.finish(at: time)
                    advanceExternalVolumeSampling(at: time)
                }
            }
        }
        externalVolumeDeadline?.cancel()
        externalVolumeDeadline = externalVolumeReadings.deadline.map { deadline in
            Task { [weak self] in
                do {
                    try await Task.sleep(until: deadline, clock: .continuous)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                let time = ContinuousClock.now
                externalVolumeReadings.expireIfNeeded(at: time)
                advanceExternalVolumeSampling(at: time)
            }
        }
        if externalVolumes != externalVolumeReadings.reading {
            externalVolumes = externalVolumeReadings.reading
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

enum DiskExternalVolumeReading: Equatable, Sendable {
    case collecting
    case unavailable
    case ready(DiskSampler.ExternalVolumeScan)
}

/// One worker per store, even across timeouts, mount changes and detail sessions.
/// Invalidating a read drops its result immediately but must not free its slot.
struct DiskExternalVolumeReadings {
    static let timeout: Duration = .seconds(5)
    private enum Worker { case idle, reading, obsolete }

    private(set) var reading: DiskExternalVolumeReading = .collecting
    private(set) var deadline: ContinuousClock.Instant?
    private var worker: Worker = .idle
    private var hasCurrentListing = false
    /// Coalesce changes while the old worker unwinds. A pending refresh
    /// may show unavailable before it gets a slot, but is not dropped.
    private var refreshPending = false

    var shouldCancelRead: Bool {
        worker == .obsolete
    }

    mutating func requestRefresh(at time: ContinuousClock.Instant, invalidating: Bool = false) {
        expireIfNeeded(at: time)
        if invalidating {
            if worker == .reading {
                worker = .obsolete
            }
            if !refreshPending {
                reading = .collecting
            }
        }
        guard worker != .reading, !refreshPending else { return }
        refreshPending = true
        deadline = time + Self.timeout
    }

    mutating func beginIfNeeded(at time: ContinuousClock.Instant) -> Bool {
        guard refreshPending, worker == .idle else { return false }
        refreshPending = false
        worker = .reading
        hasCurrentListing = false
        deadline = time + Self.timeout
        return true
    }

    mutating func stop() {
        if worker == .reading {
            worker = .obsolete
        }
        refreshPending = false
        deadline = nil
        reading = .collecting
    }

    mutating func expireIfNeeded(at time: ContinuousClock.Instant) {
        guard let deadline, time >= deadline else { return }
        self.deadline = nil
        if worker == .reading {
            worker = .obsolete
        }
        if case var .ready(scan) = reading {
            scan.refreshTimedOut = true
            reading = .ready(scan)
        } else {
            reading = .unavailable
        }
    }

    mutating func ingest(_ progress: DiskSampler.ExternalVolumeProgress, at time: ContinuousClock.Instant) {
        expireIfNeeded(at: time)
        guard worker == .reading else { return }
        switch progress {
        case let .listing(scan):
            hasCurrentListing = true
            reading = .ready(scan)
        case let .capacity(index, capacity):
            guard hasCurrentListing, case var .ready(scan) = reading, scan.volumes.indices.contains(index) else { return }
            scan.volumes[index].capacity = capacity
            reading = .ready(scan)
        }
    }

    mutating func finish(at time: ContinuousClock.Instant) {
        expireIfNeeded(at: time)
        if worker == .reading {
            if !hasCurrentListing {
                reading = .unavailable
            }
            deadline = nil
        }
        worker = .idle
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
