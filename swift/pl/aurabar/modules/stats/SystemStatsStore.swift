import AppKit
import Foundation

/// Owns the stats state shared by the three status items (CPU / memory /
/// network): readings, short history windows for the sparklines, and the
/// per-core and memory breakdowns shown in the popovers.
///
/// Sampling cadence: a 2-second repeating timer with a wide tolerance so
/// it coalesces with other system work. Process enumeration runs separately
/// off the main actor.
@MainActor
final class SystemStatsStore: ObservableObject {
    // MARK: - CPU

    @Published private(set) var cpu = CPUReadings()

    // MARK: - Memory

    @Published private(set) var memory: SystemSampler.MemoryBreakdown?
    @Published private(set) var memoryPressure: MemoryPressureReading = .sampling

    // MARK: - Network

    @Published private(set) var networkTransfer = TransferReadings()
    /// Default-route interface first, refreshed only while the network popover is open.
    @Published private(set) var interfaces: NetworkInterfaceReading = .sampling
    @Published private(set) var publicIP: String?
    @Published private(set) var topNetwork: NetworkProcessRanking = .sampling

    // MARK: - Processes

    @Published private(set) var topCPU: ProcessRanking = .sampling
    @Published private(set) var topMemory: ProcessRanking = .sampling

    private struct NetworkRoute: Equatable {
        let interface: String
        let address: String
        let name: String
    }

    private var lastCPU: (cores: [SystemSampler.CPUTicks], at: ContinuousClock.Instant)?
    private var processSampleTask: Task<Void, Never>?
    private var processPopovers = 0
    private var networkPopoverOpen = false
    private let networkProcessMonitor = NetworkProcessMonitor()
    private var networkProcessSession: UUID?
    private var interfaceTask: Task<Void, Never>?
    private var lastInterfaceRefresh: ContinuousClock.Instant?
    private var publicIPTask: Task<Void, Never>?
    private var lastPublicIPLookup: ContinuousClock.Instant?
    private var publicIPRoute: NetworkRoute?

    /// Drives the 2s cadence. Three status items (CPU/memory/network)
    /// and three popovers share this one store, hence the controller's
    /// counted visibility: sampling stops only when *none* of them is
    /// visible — a hidden module has no label to refresh.
    private lazy var sampler = SamplingController(
        interval: StatsTrend.sampleInterval,
        onStart: { [weak self] in self?.restartSampling() },
        onTick: { [weak self] in self?.sample() },
    )

    deinit {
        processSampleTask?.cancel()
        networkProcessMonitor.stop()
        interfaceTask?.cancel()
        publicIPTask?.cancel()
    }

    func statusItemVisibilityChanged(_ visible: Bool) {
        sampler.statusItemVisibilityChanged(visible)
    }

    /// The CPU and memory popovers share one process scan, even while switching between them.
    func popoverVisibilityChanged(_ open: Bool) {
        let hadProcessPopover = processPopovers > 0
        processPopovers = max(0, processPopovers + (open ? 1 : -1))
        sampler.popoverVisibilityChanged(open)
        if !hadProcessPopover, processPopovers > 0 {
            // Prime the details, not the shared rate baselines.
            sampleMemoryPressure()
            startProcessSampling()
        } else if hadProcessPopover, processPopovers == 0 {
            processSampleTask?.cancel()
            processSampleTask = nil
            topCPU = .sampling
            topMemory = .sampling
            memoryPressure = .sampling
        }
    }

    func networkPopoverVisibilityChanged(_ open: Bool) {
        guard networkPopoverOpen != open else { return }
        networkPopoverOpen = open
        if open {
            refreshInterfaces()
            let session = UUID()
            networkProcessSession = session
            networkProcessMonitor.start { [weak self] ranking in
                DispatchQueue.main.async {
                    guard let self, self.networkProcessSession == session, self.topNetwork != ranking else { return }
                    self.topNetwork = ranking
                }
            }
        } else {
            networkProcessSession = nil
            networkProcessMonitor.stop()
            topNetwork = .sampling
        }
        sampler.popoverVisibilityChanged(open)
    }

    func stopNetworkMonitorForTermination() {
        networkProcessSession = nil
        networkProcessMonitor.shutdown()
    }

    private func restartSampling() {
        // Do not use a pre-pause CPU sample as a live baseline.
        lastCPU = nil
        cpu = CPUReadings()
        networkTransfer = TransferReadings()
        sample()
    }

    // MARK: - Sampling

    private func sampleCPU() {
        let cores = SystemSampler.cpuTicks()
        let now = ContinuousClock.now
        let previous = lastCPU
        lastCPU = cores.map { ($0, now) }
        // Don't draw a live trend across sleep, timer stalls, or failed reads.
        guard let cores, let previous,
              previous.at.duration(to: now) <= StatsTrend.maximumGap,
              let usage = SystemSampler.cpuUsage(from: previous.cores, to: cores)
        else {
            if cpu.usage != nil {
                cpu = CPUReadings()
            }
            return
        }
        cpu.append(overall: usage.overall, perCore: usage.perCore, at: now)
    }

    private func sampleMemoryPressure() {
        let reading = SystemSampler.memoryPressure().map(MemoryPressureReading.level) ?? .unavailable
        if memoryPressure != reading {
            memoryPressure = reading
        }
    }

    private func sample() {
        sampleCPU()
        memory = SystemSampler.memory()
        if processPopovers > 0 {
            sampleMemoryPressure()
        }

        let counters = SystemSampler.networkBytes()
        let now = ContinuousClock.now
        networkTransfer.sample(counters, at: now)

        if networkPopoverOpen, (lastInterfaceRefresh?.duration(to: now) ?? .seconds(10)) >= .seconds(10) {
            refreshInterfaces()
        }
    }

    private func refreshInterfaces() {
        guard interfaceTask == nil else { return }
        lastInterfaceRefresh = .now
        interfaceTask = Task.detached(priority: .utility) { [weak self] in
            let infos = SystemSampler.activeInterfaces()
            await self?.setInterfaces(infos)
        }
    }

    private func setInterfaces(_ infos: [SystemSampler.InterfaceInfo]?) {
        interfaceTask = nil
        let reading = infos.map(NetworkInterfaceReading.ready) ?? .unavailable
        if interfaces != reading {
            interfaces = reading
        }
        guard let infos else { return }
        let route = infos.first.map { NetworkRoute(interface: $0.id, address: $0.localIP, name: $0.title) }
        if route != publicIPRoute {
            publicIPRoute = route
            publicIPTask?.cancel()
            publicIPTask = nil
            lastPublicIPLookup = nil
            publicIP = nil
        }
        if networkPopoverOpen, route != nil {
            fetchPublicIPIfNeeded()
        }
    }

    private func fetchPublicIPIfNeeded() {
        let now = ContinuousClock.now
        // Retry an initial failure sooner (for example, immediately after joining Wi-Fi).
        let interval: Duration = .seconds(publicIP == nil ? 30 : 600)
        if let lastPublicIPLookup, lastPublicIPLookup.duration(to: now) < interval {
            return
        }
        guard publicIPTask == nil else { return }
        lastPublicIPLookup = now
        publicIPTask = Task.detached(priority: .utility) { [weak self] in
            for endpoint in publicIPEndpoints {
                guard !Task.isCancelled else { return }
                guard let url = URL(string: endpoint) else { continue }
                let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
                guard let (data, response) = try? await URLSession.shared.data(for: request),
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      let text = String(data: data, encoding: .utf8),
                      let ip = extractIPv4(from: text) else { continue }
                await self?.setPublicIP(ip)
                return
            }
            await self?.setPublicIP(nil)
        }
    }

    private func setPublicIP(_ ip: String?) {
        guard !Task.isCancelled else { return }
        publicIPTask = nil
        if publicIP != ip {
            publicIP = ip
        }
    }

    // MARK: - Process sampling

    /// Publish memory immediately, then take a second scan after one second
    /// for the first CPU reading. Only open CPU/memory panels incur the scans.
    private func startProcessSampling() {
        processSampleTask = Task.detached(priority: .utility) { [weak self] in
            var baseline: [Int32: SystemSampler.ProcessCPUTime] = [:]
            var lastSampleAt: ContinuousClock.Instant?
            while !Task.isCancelled {
                let now = ContinuousClock.now
                let elapsed = lastSampleAt?.duration(to: now) ?? .zero
                let needsBaseline = baseline.isEmpty || elapsed > .seconds(12)
                if needsBaseline {
                    baseline.removeAll(keepingCapacity: true)
                }

                let infos = SystemSampler.processInfos()
                guard !Task.isCancelled else { return }
                let rankings = ProcessRankings(infos: infos, since: baseline)
                baseline = rankings.baseline
                lastSampleAt = now
                await self?.ingestProcesses(cpu: rankings.cpu, memory: rankings.memory)

                let delay: Duration = .seconds(needsBaseline && !baseline.isEmpty ? 1 : 4)
                do {
                    try await Task.sleep(for: delay, tolerance: .milliseconds(250))
                } catch {
                    return
                }
            }
        }
    }

    private func ingestProcesses(cpu: ProcessRanking, memory: ProcessRanking) {
        guard !Task.isCancelled else { return }
        if topCPU != cpu {
            topCPU = cpu
        }
        if topMemory != memory {
            topMemory = memory
        }
    }
}

/// Public IP providers in fallback order: some are unreachable
/// depending on the network (proxy/GFW), first valid IPv4 wins.
private let publicIPEndpoints = [
    "https://api.ipify.org",
    "https://checkip.amazonaws.com",
    "https://myip.ipip.net",
]

/// First IPv4-looking token in the response body (endpoints return
/// either a bare IP or a sentence containing one).
private func extractIPv4(from text: String) -> String? {
    for token in text.split(whereSeparator: { !$0.isNumber && $0 != "." }) {
        let parts = token.split(separator: ".")
        let isIPv4 = parts.count == 4 && parts.allSatisfy { part in
            !part.isEmpty && part.count <= 3
                && part.allSatisfy(\.isNumber)
                && (Int(part) ?? 256) <= 255
        }
        if isIPv4 {
            return String(token)
        }
    }
    return nil
}

enum NetworkInterfaceReading: Equatable {
    case sampling
    case unavailable
    case ready([SystemSampler.InterfaceInfo])
}

enum MemoryPressureReading: Equatable {
    case sampling
    case unavailable
    case level(SystemSampler.MemoryPressure)
}

enum StatsTrend {
    static let windowMinutes = 2
    static let window: Duration = .seconds(windowMinutes * 60)
    static let sampleInterval: TimeInterval = 2
    static let maximumGap: Duration = .seconds(sampleInterval * 3)

    struct Point: Equatable {
        /// Relative position in the window, with 1 being the latest sample.
        let position: Double
        let value: Double
    }
}

/// A rolling, monotonic window. Only measured samples are appended.
struct StatsHistory<Value> {
    private var samples: [(at: ContinuousClock.Instant, value: Value)] = []

    var latest: Value? {
        samples.last?.value
    }

    var latestTime: ContinuousClock.Instant? {
        samples.last?.at
    }

    mutating func append(_ value: Value, at time: ContinuousClock.Instant) {
        samples.removeAll { $0.at < time - StatsTrend.window }
        samples.append((time, value))
    }

    func peak(_ measurement: KeyPath<Value, Double>) -> Double? {
        samples.lazy.map { $0.value[keyPath: measurement] }.max()
    }

    func trend(_ measurement: KeyPath<Value, Double>) -> [StatsTrend.Point] {
        guard let latestTime else { return [] }
        return samples.map {
            StatsTrend.Point(position: 1 - $0.at.duration(to: latestTime) / StatsTrend.window, value: $0.value[keyPath: measurement])
        }
    }
}

struct CPUReadings {
    private var history = StatsHistory<Double>()
    private(set) var perCore: [Double] = []

    var usage: Double? {
        history.latest
    }

    var peak: Double? {
        history.peak(\.self)
    }

    var trend: [StatsTrend.Point] {
        history.trend(\.self)
    }

    mutating func append(overall fraction: Double, perCore: [Double], at time: ContinuousClock.Instant) {
        history.append(fraction, at: time)
        self.perCore = perCore
    }
}

struct TransferCounters: Equatable {
    struct Bytes: Equatable {
        let incoming: UInt64
        let outgoing: UInt64
    }

    let incoming: UInt64
    let outgoing: UInt64
    /// One cumulative pair per interface index or storage driver registry ID.
    private let sources: [UInt64: Bytes]

    init?(sources: [UInt64: Bytes]) {
        guard !sources.isEmpty else { return nil }
        var incoming: UInt64 = 0
        var outgoing: UInt64 = 0
        for counters in sources.values {
            let (rx, rxOverflow) = incoming.addingReportingOverflow(counters.incoming)
            let (tx, txOverflow) = outgoing.addingReportingOverflow(counters.outgoing)
            guard !rxOverflow, !txOverflow else { return nil }
            incoming = rx
            outgoing = tx
        }
        self.sources = sources
        self.incoming = incoming
        self.outgoing = outgoing
    }

    func canDiff(from previous: Self) -> Bool {
        sources.count == previous.sources.count && sources.allSatisfy { id, counters in
            guard let old = previous.sources[id] else { return false }
            return counters.incoming >= old.incoming && counters.outgoing >= old.outgoing
        }
    }
}

struct TransferReadings {
    struct Rates: Equatable {
        let incoming: Double
        let outgoing: Double
    }

    private(set) var history = StatsHistory<Rates>()
    private(set) var maxY = 1024.0
    private(set) var isUnavailable = false
    private var baseline: (at: ContinuousClock.Instant, counters: TransferCounters)?

    var rates: Rates? {
        history.latest
    }

    var counters: TransferCounters? {
        baseline?.counters
    }

    mutating func sample(_ counters: TransferCounters?, at time: ContinuousClock.Instant) {
        guard let counters else {
            self = Self()
            isUnavailable = true
            return
        }
        isUnavailable = false
        guard let baseline else {
            baseline = (time, counters)
            return
        }
        let elapsed = baseline.at.duration(to: time)
        guard elapsed >= .zero, elapsed <= StatsTrend.maximumGap, counters.canDiff(from: baseline.counters) else {
            // A sleep gap or reset needs a new baseline, not a stale point or a false spike.
            self = Self()
            self.baseline = (time, counters)
            return
        }
        // Ignore clustered reads without losing their bytes from the next interval.
        guard elapsed >= .milliseconds(500) else { return }
        self.baseline = (time, counters)

        let seconds = elapsed / .seconds(1)
        let incoming = Double(counters.incoming - baseline.counters.incoming) / seconds
        let outgoing = Double(counters.outgoing - baseline.counters.outgoing) / seconds
        history.append(Rates(incoming: incoming, outgoing: outgoing), at: time)

        // Share a power-of-two scale between both series. The extra headroom
        // before shrinking prevents the axis from chasing a fading burst.
        let peak = max(history.peak(\.incoming) ?? 0, history.peak(\.outgoing) ?? 0, 1024)
        if peak > maxY || peak <= maxY / 4 {
            maxY = pow(2, ceil(log2(peak)))
        }
    }
}

/// A frame-local process row. Sources handle attribution before presenting PID and rate.
struct ProcessRateSample: Identifiable, Equatable, Sendable {
    let pid: Int32
    let name: String
    let rate: Double

    var id: Int32 {
        pid
    }
}

enum ProcessRateReading: Equatable, Sendable {
    static let limit = 5

    case sampling
    case unavailable
    case ready([ProcessRateSample])
}

enum NetworkProcessRanking: Equatable, Sendable {
    case sampling
    case unavailable
    case ready(incoming: [ProcessRateSample], outgoing: [ProcessRateSample])

    func reading(outgoing: Bool) -> ProcessRateReading {
        switch self {
        case .sampling: .sampling
        case .unavailable: .unavailable
        case let .ready(received, sent): .ready(outgoing ? sent : received)
        }
    }
}

/// One row in the popovers' top-10 process lists.
struct ProcessSample: Identifiable, Equatable {
    let id: ProcessIdentity
    let name: String
    /// 0-100+ (multicore sum, like Activity Monitor).
    let cpuPercent: Double
    /// Physical memory footprint in bytes.
    let memory: UInt64
}

enum ProcessRanking: Equatable {
    case sampling
    case unavailable
    case ready([ProcessSample])
}

/// Rank off the main actor, with deterministic ties and distinct states for
/// the first CPU baseline, an idle window, and a failed enumeration.
struct ProcessRankings {
    let baseline: [Int32: SystemSampler.ProcessCPUTime]
    let cpu: ProcessRanking
    let memory: ProcessRanking

    init(infos: [SystemSampler.ProcessInfo], since previous: [Int32: SystemSampler.ProcessCPUTime]) {
        var baseline: [Int32: SystemSampler.ProcessCPUTime] = [:]
        baseline.reserveCapacity(infos.count)
        var samples: [ProcessSample] = []
        samples.reserveCapacity(infos.count)
        var measuredCPU = false
        for info in infos {
            baseline[info.pid] = info.cpu
            let cpu = previous[info.pid].flatMap { info.cpu.percent(since: $0) }
            measuredCPU = measuredCPU || cpu != nil
            samples.append(ProcessSample(
                id: .init(pid: info.pid, startedAt: info.cpu.startedAt),
                name: info.name.isEmpty ? "进程 \(info.pid)" : info.name,
                cpuPercent: cpu ?? 0,
                memory: info.memory,
            ))
        }
        self.baseline = baseline
        guard !samples.isEmpty else {
            cpu = .unavailable
            memory = .unavailable
            return
        }
        let busiest = samples.filter { $0.cpuPercent > 0 }.sorted {
            $0.cpuPercent == $1.cpuPercent ? $0.id.pid < $1.id.pid : $0.cpuPercent > $1.cpuPercent
        }
        cpu = measuredCPU ? .ready(Array(busiest.prefix(10))) : .sampling
        let largest = samples.filter { $0.memory > 0 }.sorted {
            $0.memory == $1.memory ? $0.id.pid < $1.id.pid : $0.memory > $1.memory
        }
        memory = .ready(Array(largest.prefix(10)))
    }
}

/// Compact number formatting for the menu bar and the popovers.
enum Formatters {
    /// Compact binary units in the menu bar, explicit IEC units in detailed readouts.
    static func bytes(_ value: UInt64, expanded: Bool = false) -> String {
        let amount = byteAmount(value, expanded: expanded)
        return expanded ? "\(amount.number) \(amount.unit)" : amount.number + amount.unit
    }

    private static func byteAmount(_ value: UInt64, base: Double = 1024, expanded: Bool = true) -> (number: String, unit: String) {
        if value == 0 {
            return ("0", expanded ? "B" : "")
        }
        let units = ["B", "K", "M", "G", "T"]
        var v = Double(value)
        var i = 0
        while v >= base, i < units.count - 1 {
            v /= base
            i += 1
        }
        let number = v >= 99.95 || (expanded && i == 0) ? String(Int(v.rounded())) : String(format: "%.1f", v)
        let unit = expanded && i > 0 ? units[i] + (base == 1024 ? "iB" : "B") : units[i]
        return (number, unit)
    }

    /// Storage is reported in decimal units, like Finder.
    static func storageAmount(_ value: UInt64) -> (number: String, unit: String) {
        byteAmount(value, base: 1000)
    }

    private static func roundedRate(_ value: Double) -> UInt64 {
        UInt64(exactly: max(0, value.rounded())) ?? .max
    }

    /// "1.2M" for the menu bar, or "1.2 MiB/s" with an explicit unit.
    static func rate(_ value: Double, expanded: Bool = false) -> String {
        guard expanded else { return bytes(roundedRate(value)) }
        let amount = rateAmount(value)
        return "\(amount.number) \(amount.unit)"
    }

    static func rateAmount(_ value: Double) -> (number: String, unit: String) {
        if value > 0, value < 1 {
            return ("<1", "B/s")
        }
        let amount = byteAmount(roundedRate(value))
        return (amount.number, "\(amount.unit)/s")
    }

    /// Preserve the difference between a tiny measured load and zero.
    static func percent(_ value: Double) -> String {
        if value == 0 {
            return "0%"
        }
        if value > 0, value < 0.1 {
            return "<0.1%"
        }
        return value >= 10 ? "\(Int(value.rounded()))%" : String(format: "%.1f%%", value)
    }

    /// Use one IEC unit for used and total memory, chosen by the total.
    static func usagePair(_ used: UInt64, _ total: UInt64) -> String {
        let amounts = capacityAmounts(used, total)
        return "\(amounts.used) / \(amounts.total)"
    }

    static func capacityAmounts(_ used: UInt64, _ total: UInt64) -> (used: String, total: String) {
        let gb = 1024.0 * 1024.0 * 1024.0
        let useTB = total >= 1024 * 1024 * 1024 * 1024
        let divisor = useTB ? 1024 * gb : gb
        let totalAmount = Double(total) / divisor
        let totalFormat = totalAmount == totalAmount.rounded() ? "%.0f %@" : "%.1f %@"
        return (
            String(format: "%.1f", Double(used) / divisor),
            String(format: totalFormat, totalAmount, useTB ? "TiB" : "GiB"),
        )
    }
}
