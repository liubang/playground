import Foundation

struct GPUReadings {
    private(set) var devices: [GPUInfo] = []
    private(set) var state: MetricState = .collecting
    private var histories: [UInt64: StatsHistory<Double>] = [:]

    var busiest: GPUInfo? {
        devices.max { lhs, rhs in
            lhs.utilization == rhs.utilization ? lhs.id > rhs.id : lhs.utilization < rhs.utilization
        }
    }

    func history(for id: UInt64) -> StatsHistory<Double> {
        histories[id] ?? StatsHistory()
    }

    mutating func sample(_ devices: [GPUInfo], at time: ContinuousClock.Instant, resuming: Bool = false) {
        var next: [UInt64: StatsHistory<Double>] = [:]
        for device in devices {
            var history = history(for: device.id)
            if resuming {
                history.markGap(at: time)
            }
            history.append(device.utilization, at: time)
            next[device.id] = history
        }
        self.devices = devices
        state = devices.isEmpty ? .unavailable : .live
        histories = next
    }
}

/// GPU snapshots are fed by IOKit only while the item or popover is visible.
@MainActor
final class GPUStore: ObservableObject {
    @Published private(set) var readings = GPUReadings()
    @Published private(set) var topProcesses: ProcessRateReading = .sampling

    private var processSampleTask: Task<Void, Never>?
    private var demand: PanelDemand = .none
    private lazy var sampler = SamplingController(
        interval: StatsTrend.sampleInterval,
        onStart: { [weak self] in self?.sample(resuming: true) },
        onTick: { [weak self] in self?.sample() },
    )

    deinit {
        processSampleTask?.cancel()
    }

    func statusItemVisibilityChanged(_ visible: Bool) {
        sampler.statusItemVisibilityChanged(visible)
    }

    func panelDemandChanged(_ next: PanelDemand) {
        guard demand != next else { return }
        demand = next
        sampler.popoverVisibilityChanged(next.isVisible)
        if next.needsDetails, sampler.isActive {
            startProcessSampling()
        } else {
            stopProcessSampling()
        }
    }

    func systemWillSleep() {
        sampler.systemWillSleep()
        stopProcessSampling()
    }

    func systemDidWake() {
        stopProcessSampling()
        sampler.systemDidWake()
        if demand.needsDetails {
            startProcessSampling()
        }
    }

    private func stopProcessSampling() {
        processSampleTask?.cancel()
        processSampleTask = nil
        if topProcesses != .sampling {
            topProcesses = .sampling
        }
    }

    private func sample(resuming: Bool = false) {
        let devices = GPUSampler.devices()
        readings.sample(devices, at: .now, resuming: resuming)
    }

    private func startProcessSampling() {
        processSampleTask = Task.detached(priority: .utility) { [weak self] in
            var readings = GPUProcessReadings()
            var delay: Duration = .seconds(1)
            while !Task.isCancelled {
                let now = ContinuousClock.now
                let counters = GPUSampler.processUsage()
                guard !Task.isCancelled else { return }
                let ranking = readings.sample(counters, at: now)
                await self?.ingestProcesses(ranking)
                do {
                    try await Task.sleep(for: delay, tolerance: .milliseconds(250))
                } catch {
                    return
                }
                delay = .seconds(StatsTrend.sampleInterval)
            }
        }
    }

    private func ingestProcesses(_ ranking: ProcessRateReading) {
        guard !Task.isCancelled, sampler.isActive, demand.needsDetails, topProcesses != ranking else { return }
        topProcesses = ranking
    }
}

struct GPUProcessReadings {
    private var baseline: (at: ContinuousClock.Instant, counters: [UInt64: GPUSampler.ProcessUsage])?

    /// The displayed unit is milliseconds of GPU execution per wall-clock second.
    mutating func sample(
        _ counters: [UInt64: GPUSampler.ProcessUsage]?,
        at time: ContinuousClock.Instant,
        nameForProcess: (ProcessIdentity) -> String = Self.processName,
    ) -> ProcessRateReading {
        guard let counters else {
            baseline = nil
            return .unavailable
        }
        let previous = baseline
        baseline = (time, counters)
        guard let previous else { return .sampling }
        let elapsed = previous.at.duration(to: time)
        guard elapsed > .zero, elapsed <= StatsTrend.maximumGap else { return .sampling }

        var measured = counters.isEmpty && previous.counters.isEmpty
        var deltas: [ProcessIdentity: (nanoseconds: Double, name: String)] = [:]
        for (id, current) in counters {
            guard let old = previous.counters[id], current.identity == old.identity,
                  let delta = Self.delta(current.usageByAPI, since: old.usageByAPI)
            else { continue }
            measured = true
            guard delta > 0 else { continue }
            let prior = deltas[current.identity]
            let fallback = max(prior?.name ?? "", current.creatorName)
            deltas[current.identity] = (delta + (prior?.nanoseconds ?? 0), fallback)
        }
        guard measured else { return .sampling }

        let seconds = elapsed / .seconds(1)
        let ordered = deltas.sorted {
            $0.value.nanoseconds == $1.value.nanoseconds
                ? $0.key.pid < $1.key.pid
                : $0.value.nanoseconds > $1.value.nanoseconds
        }
        return .ready(ordered.prefix(ProcessRateReading.limit).map { process, value in
            let name = nameForProcess(process)
            return ProcessRateSample(
                pid: process.pid,
                name: !name.isEmpty ? name : (value.name.isEmpty ? "进程 \(process.pid)" : value.name),
                rate: value.nanoseconds / 1_000_000 / seconds,
            )
        })
    }

    private static func delta(_ current: [String: GPUSampler.APIUsage], since old: [String: GPUSampler.APIUsage]) -> Double? {
        // Without queue IDs, only the net counter growth is observable.
        // Don't match queues by array position or count a new API as activity.
        guard current.count == old.count else { return nil }
        var total = 0.0
        for (api, usage) in current {
            guard let previous = old[api], usage.queueCount == previous.queueCount,
                  usage.nanoseconds >= previous.nanoseconds else { return nil }
            total += Double(usage.nanoseconds - previous.nanoseconds)
        }
        return total
    }

    static func processName(_ process: ProcessIdentity) -> String {
        let name = SystemSampler.processName(process.pid)
        return SystemSampler.processStartTime(process.pid) == process.startedAt ? name : ""
    }
}
