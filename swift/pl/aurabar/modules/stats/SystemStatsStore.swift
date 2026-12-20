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
    enum Metric: CaseIterable, Hashable {
        case cpu, memory, network
    }

    struct Readers {
        var cpu: () -> [SystemSampler.CPUTicks]? = SystemSampler.cpuTicks
        var memory: () -> SystemSampler.MemoryBreakdown? = SystemSampler.memory
        var network: () -> TransferCounters? = SystemSampler.networkBytes
        var memoryPressure: () -> SystemSampler.MemoryPressure? = SystemSampler.memoryPressure
    }

    // MARK: - CPU

    @Published private(set) var cpu = CPUReadings()

    // MARK: - Memory

    @Published private(set) var memory = MetricSnapshot<SystemSampler.MemoryBreakdown>()
    @Published private(set) var memoryPressure: MemoryPressureReading = .sampling

    // MARK: - Network

    @Published private(set) var networkTransfer = TransferReadings()
    /// Default-route interface first, refreshed only while the network popover is open.
    @Published private(set) var interfaces: NetworkInterfaceReading = .sampling
    @Published private(set) var publicIP: String?
    @Published private(set) var topNetwork: NetworkProcessRanking = .sampling
    @Published private(set) var showsNetworkDiagnostics = false
    @Published private(set) var networkDiagnostics = MetricSnapshot<SystemSampler.NetworkDiagnostics>()
    @Published private(set) var vpnStatus = MetricSnapshot<[String]>()

    // MARK: - Processes

    @Published private(set) var topCPU: ProcessRanking = .sampling
    @Published private(set) var topMemory: ProcessRanking = .sampling

    private struct NetworkRoute: Equatable {
        let interface: String
        let address: String
        let name: String
    }

    private let readers: Readers
    private var visibleItems: Set<Metric> = []
    private var overviewOpen = false
    private var detail: Metric?
    private var processSampleTask: Task<Void, Never>?

    private var activeMetrics: Set<Metric> {
        if overviewOpen {
            return Set(Metric.allCases)
        }
        if let detail {
            return visibleItems.union([detail])
        }
        return visibleItems
    }

    private var needsProcessSampling: Bool {
        detail == .cpu || detail == .memory
    }

    private var needsMemoryPressure: Bool {
        overviewOpen || detail == .memory
    }

    private var networkPopoverOpen: Bool {
        detail == .network
    }

    private var needsNetworkDiagnostics: Bool {
        networkPopoverOpen && showsNetworkDiagnostics && sampler.isActive
    }

    private static let networkDetailInterval: Duration = .seconds(10)
    private let networkProcessMonitor = NetworkProcessMonitor()
    private var networkProcessSession: UUID?
    private var interfaceTask: Task<Void, Never>?
    private var lastInterfaceRefresh: ContinuousClock.Instant?
    private let networkDiagnosticsRead = BoundedDetailRead<SystemSampler.NetworkDiagnostics>(
        label: "AuraBar.network-diagnostics", timeout: .seconds(4),
        read: { SystemSampler.networkDiagnostics(shouldContinue: $0) },
    )
    private let vpnStatusRead = BoundedDetailRead<[String]>(
        label: "AuraBar.vpn-status", timeout: .seconds(4),
        read: { SystemSampler.connectedSystemVPNServices(shouldContinue: $0) },
    )
    private var lastNetworkDiagnosticsRefresh: ContinuousClock.Instant?
    private var publicIPTask: Task<Void, Never>?
    private var lastPublicIPLookup: ContinuousClock.Instant?
    private var publicIPRoute: NetworkRoute?

    /// Share the cadence, not the read demand: each metric has its own consumers.
    private lazy var sampler = SamplingController(
        interval: StatsTrend.sampleInterval,
        onStart: { [weak self] in
            guard let self else { return }
            sample(activeMetrics, resetBaselines: true)
        },
        onTick: { [weak self] in self?.tick() },
    )

    init(readers: Readers = Readers()) {
        self.readers = readers
    }

    deinit {
        processSampleTask?.cancel()
        networkProcessMonitor.stop()
        interfaceTask?.cancel()
        publicIPTask?.cancel()
    }

    /// Apply both consumers together so moving a visible reading into a
    /// group or opening its detail page does not restart its baseline.
    func setDemand(menuBar: Set<Metric>, overviewOpen: Bool = false, detail: Metric? = nil) {
        guard visibleItems != menuBar || self.overviewOpen != overviewOpen || self.detail != detail else { return }
        let previous = activeMetrics
        let hadProcessPopover = needsProcessSampling
        let hadNetworkPopover = networkPopoverOpen
        let hadMemoryPressure = needsMemoryPressure
        visibleItems = menuBar
        self.overviewOpen = overviewOpen
        self.detail = detail
        updateSampling(previous: previous)

        if hadMemoryPressure != needsMemoryPressure {
            if needsMemoryPressure, sampler.isActive {
                sampleMemoryPressure()
            } else if memoryPressure != .sampling {
                memoryPressure = .sampling
            }
        }
        if hadProcessPopover != needsProcessSampling {
            if needsProcessSampling, sampler.isActive {
                startProcessSampling()
            } else {
                stopProcessSampling()
            }
        }
        if hadNetworkPopover != networkPopoverOpen {
            if networkPopoverOpen, sampler.isActive {
                startNetworkDetails()
            } else {
                stopNetworkDetails()
            }
        }
    }

    func setNetworkDiagnosticsExpanded(_ expanded: Bool) {
        guard showsNetworkDiagnostics != expanded, !expanded || (networkPopoverOpen && sampler.isActive) else { return }
        showsNetworkDiagnostics = expanded
        if expanded {
            refreshNetworkDiagnosticsIfNeeded()
        } else {
            stopNetworkDiagnostics()
        }
    }

    func systemWillSleep() {
        sampler.systemWillSleep()
        stopProcessSampling()
        stopNetworkDetails()
    }

    func systemDidWake() {
        // Also reset if the corresponding sleep notification was missed.
        stopProcessSampling()
        stopNetworkDetails()
        if interfaces != .sampling {
            interfaces = .sampling
        }
        if publicIP != nil {
            publicIP = nil
        }
        publicIPRoute = nil
        lastPublicIPLookup = nil
        sampler.systemDidWake()
        if needsMemoryPressure {
            sampleMemoryPressure()
        }
        if needsProcessSampling {
            startProcessSampling()
        }
        if networkPopoverOpen {
            startNetworkDetails()
        }
    }

    func stopNetworkMonitorForTermination() {
        setNetworkDiagnosticsExpanded(false)
        networkProcessSession = nil
        networkProcessMonitor.shutdown()
    }

    private func updateSampling(previous: Set<Metric>) {
        let current = activeMetrics
        let removed = previous.subtracting(current)
        let now = ContinuousClock.now
        if removed.contains(.cpu) {
            cpu.resetBaseline(at: now)
        }
        if removed.contains(.network) {
            networkTransfer.resetBaseline(at: now)
        }
        if removed.contains(.memory) {
            memory.invalidate(.collecting, at: now, keepFor: StatsTrend.keepLastRate)
        }

        sampler.statusItemVisibilityChanged(!current.isEmpty)
        // onStart already primes all metrics on the first consumer; adding a
        // consumer while running must only prime the newly needed ones.
        if !previous.isEmpty, sampler.isActive {
            sample(current.subtracting(previous), resetBaselines: true)
        }
    }

    // MARK: - Sampling

    private func sample(_ metrics: Set<Metric>, resetBaselines: Bool = false) {
        if metrics.contains(.cpu) {
            let ticks = readers.cpu()
            let now = ContinuousClock.now
            var next = cpu
            if resetBaselines {
                next.resetBaseline(at: now)
            }
            next.sample(ticks, at: now)
            cpu = next
        }
        if metrics.contains(.memory) {
            let value = readers.memory()
            let now = ContinuousClock.now
            var next = memory
            if let value {
                next.record(value, at: now)
            } else {
                next.invalidate(.unavailable, at: now, keepFor: StatsTrend.keepLastRate)
            }
            if memory != next {
                memory = next
            }
        }
        if metrics.contains(.network) {
            let counters = readers.network()
            let now = ContinuousClock.now
            var next = networkTransfer
            if resetBaselines {
                next.resetBaseline(at: now)
            }
            next.sample(counters, at: now)
            networkTransfer = next
        }
    }

    private func sampleMemoryPressure() {
        let reading = readers.memoryPressure().map(MemoryPressureReading.level) ?? .unavailable
        if memoryPressure != reading {
            memoryPressure = reading
        }
    }

    private func tick() {
        sample(activeMetrics)
        if needsMemoryPressure {
            sampleMemoryPressure()
        }
        let interval = Self.networkDetailInterval
        if networkPopoverOpen, (lastInterfaceRefresh?.duration(to: .now) ?? interval) >= interval {
            refreshInterfaces()
        }
        refreshNetworkDiagnosticsIfNeeded()
    }

    private func startNetworkDetails() {
        refreshInterfaces()
        refreshNetworkDiagnosticsIfNeeded()
        let session = UUID()
        networkProcessSession = session
        networkProcessMonitor.start { [weak self] ranking in
            DispatchQueue.main.async {
                guard let self, self.networkProcessSession == session, self.topNetwork != ranking else { return }
                self.topNetwork = ranking
            }
        }
    }

    private func stopNetworkDetails() {
        if networkProcessSession != nil {
            networkProcessSession = nil
            networkProcessMonitor.stop()
        }
        if topNetwork != .sampling {
            topNetwork = .sampling
        }
        interfaceTask?.cancel()
        interfaceTask = nil
        if !networkPopoverOpen, showsNetworkDiagnostics {
            showsNetworkDiagnostics = false
        }
        stopNetworkDiagnostics()
        if let publicIPTask {
            publicIPTask.cancel()
            self.publicIPTask = nil
            lastPublicIPLookup = nil
        }
    }

    private func refreshNetworkDiagnosticsIfNeeded() {
        guard needsNetworkDiagnostics else { return }
        let now = ContinuousClock.now
        if let lastNetworkDiagnosticsRefresh,
           lastNetworkDiagnosticsRefresh.duration(to: now) < Self.networkDetailInterval
        {
            return
        }
        lastNetworkDiagnosticsRefresh = now
        networkDiagnosticsRead.request { [weak self] reading in
            guard let self, needsNetworkDiagnostics else { return }
            let next = MetricSnapshot(result: reading)
            if networkDiagnostics != next {
                networkDiagnostics = next
            }
        }
        vpnStatusRead.request { [weak self] services in
            guard let self, needsNetworkDiagnostics else { return }
            let next = MetricSnapshot(result: services)
            if vpnStatus != next {
                vpnStatus = next
            }
        }
    }

    private func stopNetworkDiagnostics() {
        networkDiagnosticsRead.cancel()
        vpnStatusRead.cancel()
        lastNetworkDiagnosticsRefresh = nil
        if networkDiagnostics.state != .collecting {
            networkDiagnostics = MetricSnapshot()
        }
        if vpnStatus.state != .collecting {
            vpnStatus = MetricSnapshot()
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
        guard !Task.isCancelled else { return }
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
            if needsNetworkDiagnostics {
                stopNetworkDiagnostics()
                refreshNetworkDiagnosticsIfNeeded()
            }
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

    private func stopProcessSampling() {
        processSampleTask?.cancel()
        processSampleTask = nil
        if topCPU != .sampling {
            topCPU = .sampling
        }
        if topMemory != .sampling {
            topMemory = .sampling
        }
    }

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
        guard !Task.isCancelled, sampler.isActive, needsProcessSampling else { return }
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
    static let minimumInterval: Duration = .milliseconds(500)
    static let maximumGap: Duration = .seconds(sampleInterval * 3)
    static let keepLastRate: Duration = .seconds(sampleInterval * 5)

    struct Point: Equatable {
        /// Relative position in the window, with 1 being the current sample attempt.
        let position: Double
        let value: Double
        var startsSegment = false
    }

    static func nearestPoint(to position: Double, in points: [Point]) -> Point? {
        let index = points.firstIndex { $0.position >= position } ?? points.endIndex
        let before = index > points.startIndex ? points[index - 1] : nil
        let after = index < points.endIndex ? points[index] : nil
        let closest: Point
        switch (before, after) {
        case let (left?, right?):
            closest = position - left.position < right.position - position ? left : right
            if !right.startsSegment {
                return closest
            }
        case let (point?, nil), let (nil, point?):
            closest = point
        case (nil, nil):
            return nil
        }
        // Let the user hit a lone dot without snapping across empty history.
        return abs(closest.position - position) <= .seconds(1) / window ? closest : nil
    }
}

/// A rolling, monotonic window. Only measured samples are appended. A
/// failed attempt still moves the right edge forward and breaks the line.
struct StatsHistory<Value> {
    private var samples: [(at: ContinuousClock.Instant, value: Value, startsSegment: Bool)] = []
    private var windowEnd: ContinuousClock.Instant?
    private var hasGap = false

    var latestTime: ContinuousClock.Instant? {
        samples.last?.at
    }

    mutating func append(_ value: Value, at time: ContinuousClock.Instant) {
        let startsSegment = hasGap || (latestTime.map { $0.duration(to: time) > StatsTrend.maximumGap } ?? false)
        advance(to: time)
        samples.append((time, value, startsSegment))
        hasGap = false
    }

    mutating func markGap(at time: ContinuousClock.Instant) {
        advance(to: time)
        hasGap = true
    }

    private mutating func advance(to time: ContinuousClock.Instant) {
        let cutoff = time - StatsTrend.window
        samples.removeAll { $0.at < cutoff }
        windowEnd = time
    }

    func peak(_ measurement: KeyPath<Value, Double>) -> Double? {
        samples.lazy.map { $0.value[keyPath: measurement] }.max()
    }

    func trend(_ measurement: KeyPath<Value, Double>) -> [StatsTrend.Point] {
        guard let windowEnd else { return [] }
        return samples.enumerated().map { index, sample in
            StatsTrend.Point(
                position: 1 - sample.at.duration(to: windowEnd) / StatsTrend.window,
                value: sample.value[keyPath: measurement],
                startsSegment: index > 0 && sample.startsSegment,
            )
        }
    }
}

struct CPUReadings {
    private var history = StatsHistory<Double>()
    private var baseline: (at: ContinuousClock.Instant, cores: [SystemSampler.CPUTicks])?
    private(set) var snapshot = MetricSnapshot<Double>()
    private(set) var perCore: [Double] = []

    var peak: Double? {
        history.peak(\.self)
    }

    var trend: [StatsTrend.Point] {
        history.trend(\.self)
    }

    mutating func sample(_ cores: [SystemSampler.CPUTicks]?, at time: ContinuousClock.Instant) {
        guard let cores else {
            baseline = nil
            markGap(.unavailable, at: time)
            return
        }
        let previous = baseline
        if let previous, previous.at.duration(to: time) < StatsTrend.minimumInterval {
            return
        }
        baseline = (time, cores)
        guard let previous, previous.at.duration(to: time) <= StatsTrend.maximumGap,
              let usage = SystemSampler.cpuUsage(from: previous.cores, to: cores)
        else {
            markGap(.collecting, at: time)
            return
        }
        append(overall: usage.overall, perCore: usage.perCore, at: time)
    }

    mutating func resetBaseline(at time: ContinuousClock.Instant) {
        baseline = nil
        markGap(.collecting, at: time)
    }

    mutating func append(overall fraction: Double, perCore: [Double], at time: ContinuousClock.Instant) {
        snapshot.record(fraction, at: time)
        history.append(fraction, at: time)
        self.perCore = perCore
    }

    private mutating func markGap(_ state: MetricState, at time: ContinuousClock.Instant) {
        snapshot.invalidate(state, at: time, keepFor: StatsTrend.keepLastRate)
        history.markGap(at: time)
        if snapshot.value == nil {
            perCore = []
        }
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
    private(set) var snapshot = MetricSnapshot<Rates>()
    private(set) var sessionBytes: TransferCounters.Bytes?
    private(set) var maxY = 1024.0
    private var baseline: (at: ContinuousClock.Instant, counters: TransferCounters)?

    var rates: Rates? {
        snapshot.liveValue
    }

    var counters: TransferCounters? {
        baseline?.counters
    }

    mutating func resetBaseline(at time: ContinuousClock.Instant) {
        baseline = nil
        markGap(.collecting, at: time)
    }

    mutating func sample(_ counters: TransferCounters?, at time: ContinuousClock.Instant) {
        guard let counters else {
            baseline = nil
            markGap(.unavailable, at: time)
            return
        }
        guard let baseline else {
            baseline = (time, counters)
            markGap(.collecting, at: time)
            return
        }
        let elapsed = baseline.at.duration(to: time)
        guard elapsed >= .zero else { return }
        guard elapsed <= StatsTrend.maximumGap, counters.canDiff(from: baseline.counters) else {
            self.baseline = (time, counters)
            markGap(.collecting, at: time)
            return
        }
        // Ignore clustered reads without losing their bytes from the next interval.
        guard elapsed >= StatsTrend.minimumInterval else { return }
        self.baseline = (time, counters)

        let seconds = elapsed / .seconds(1)
        let incoming = counters.incoming - baseline.counters.incoming
        let outgoing = counters.outgoing - baseline.counters.outgoing
        let rates = Rates(incoming: Double(incoming) / seconds, outgoing: Double(outgoing) / seconds)
        snapshot.record(rates, at: time)
        history.append(rates, at: time)
        sessionBytes = .init(
            incoming: Self.saturatingAdd(sessionBytes?.incoming ?? 0, incoming),
            outgoing: Self.saturatingAdd(sessionBytes?.outgoing ?? 0, outgoing),
        )
        updateScale()
    }

    private mutating func markGap(_ state: MetricState, at time: ContinuousClock.Instant) {
        snapshot.invalidate(state, at: time, keepFor: StatsTrend.keepLastRate)
        history.markGap(at: time)
        updateScale()
    }

    private mutating func updateScale() {
        // Share a power-of-two scale between both series. The extra headroom
        // before shrinking prevents the axis from chasing a fading burst.
        let peak = max(history.peak(\.incoming) ?? 0, history.peak(\.outgoing) ?? 0, 1024)
        if peak > maxY || peak <= maxY / 4 || history.latestTime == nil {
            maxY = pow(2, ceil(log2(peak)))
        }
    }

    private static func saturatingAdd(_ prior: UInt64, _ delta: UInt64) -> UInt64 {
        let (sum, overflow) = prior.addingReportingOverflow(delta)
        return overflow ? .max : sum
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
        let units = ["B", "K", "M", "G", "T", "P", "E"]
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
