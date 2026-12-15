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

    /// 0...1, across all cores; nil until there are two samples.
    @Published private(set) var cpuUsage: Double?
    /// 0...1 per core, in core order.
    @Published private(set) var perCoreUsage: [Double] = []

    // MARK: - Memory

    @Published private(set) var memory: SystemSampler.MemoryBreakdown?

    // MARK: - Network

    /// Bytes per second.
    @Published private(set) var upRate = 0.0
    /// Bytes per second.
    @Published private(set) var downRate = 0.0
    /// Cumulative bytes since boot.
    @Published private(set) var upTotal: UInt64 = 0
    /// Cumulative bytes since boot.
    @Published private(set) var downTotal: UInt64 = 0

    /// Active interfaces (Wi-Fi, ethernet…) ordered with the default-
    /// route one first, refreshed every ~10s while any stats popover is
    /// visible.
    @Published private(set) var interfaces: [SystemSampler.InterfaceInfo] = []
    /// Best-effort public IP, refreshed every ~10 minutes.
    @Published private(set) var publicIP: String?

    /// Smoothed Y domain for the network chart: jumps up instantly when
    /// traffic spikes, decays slowly afterwards, so the axis doesn't
    /// flicker between samples.
    @Published private(set) var networkYMax: Double = 4096

    // MARK: - Processes

    /// Top 10 by current CPU% (can exceed 100%); nil while building a baseline.
    @Published private(set) var topCPU: [ProcessSample]?
    /// Top 10 by physical memory footprint.
    @Published private(set) var topMemory: [ProcessSample] = []

    // MARK: - Histories (last 60 samples ≈ 2 minutes)

    @Published private(set) var cpuHistory: [Double] = []
    @Published private(set) var upHistory: [Double] = []
    @Published private(set) var downHistory: [Double] = []

    private static let historyCapacity = 60
    private static let sampleInterval: TimeInterval = 2

    private var lastCPU: [SystemSampler.CPUTicks]?
    private var lastNet: (rx: UInt64, tx: UInt64, at: Date)?
    private var lastProcessCPU: [Int32: SystemSampler.ProcessCPUTime] = [:]
    private var processSampleTask: Task<Void, Never>?
    private var processTick = 0
    private var netInfoTick = 0
    private var publicIPTick = 0

    /// Drives the 2s cadence. Three status items (CPU/memory/network)
    /// and three popovers share this one store, hence the controller's
    /// counted visibility: sampling stops only when *none* of them is
    /// visible — a hidden module has no label to refresh.
    private lazy var sampler = SamplingController(
        interval: Self.sampleInterval,
        onStart: { [weak self] in self?.restartSampling() },
        onTick: { [weak self] in self?.sample() },
    )

    /// Process enumeration and connection details only run while a stats popover is open.
    private var anyPopoverOpen: Bool {
        sampler.popoverOpen
    }

    func statusItemVisibilityChanged(_ visible: Bool) {
        sampler.statusItemVisibilityChanged(visible)
    }

    func popoverVisibilityChanged(_ open: Bool) {
        let wasOpen = anyPopoverOpen
        sampler.popoverVisibilityChanged(open)
        if !wasOpen, anyPopoverOpen {
            // Prime only the process sampler, not the shared rate baselines.
            sampleProcesses()
        } else if wasOpen, !anyPopoverOpen {
            processSampleTask?.cancel()
            processSampleTask = nil
            lastProcessCPU.removeAll(keepingCapacity: true)
            processTick = 0
            topCPU = nil
            topMemory = []
        }
    }

    private func restartSampling() {
        // Do not use a pre-pause CPU sample as a live baseline.
        lastCPU = nil
        resetCPUUsage()
        sample()
        upHistory = Array(repeating: upRate, count: Self.historyCapacity)
        downHistory = Array(repeating: downRate, count: Self.historyCapacity)
        updateNetworkYMax()
        if publicIP == nil {
            fetchPublicIP()
        }
    }

    // MARK: - Sampling

    private func resetCPUUsage() {
        cpuUsage = nil
        perCoreUsage = []
        cpuHistory.removeAll(keepingCapacity: true)
    }

    private func sampleCPU() {
        let cores = SystemSampler.cpuTicks()
        defer { lastCPU = cores }
        guard let cores, let lastCPU else { return }
        guard lastCPU.count == cores.count else {
            resetCPUUsage()
            return
        }
        guard let usage = SystemSampler.cpuUsage(from: lastCPU, to: cores) else { return }
        cpuUsage = usage.overall
        perCoreUsage = usage.perCore
        cpuHistory.append(usage.overall)
        if cpuHistory.count > Self.historyCapacity {
            cpuHistory.removeFirst()
        }
    }

    private func sample() {
        let detailed = anyPopoverOpen
        sampleCPU()
        if let snapshot = SystemSampler.memory() {
            memory = snapshot
        }

        let net = SystemSampler.networkBytes()
        let now = Date()
        if detailed {
            downTotal = net.rx
            upTotal = net.tx
        }
        if let last = lastNet {
            let dt = now.timeIntervalSince(last.at)
            // A decreasing counter means the 32-bit counter wrapped (or an
            // interface reset) — skip the sample rather than reporting a
            // huge spike. A sub-half-second window exaggerates burst
            // jitter into bogus spikes, so it gets a floor too.
            if dt >= 0.5, net.rx >= last.rx, net.tx >= last.tx {
                // EMA-smooth the instantaneous rate (α=0.4): 2s samples
                // are bursty, and smoothing turns needle spikes into
                // readable bumps — much closer to a Grafana panel.
                let instantDown = Double(net.rx - last.rx) / dt
                let instantUp = Double(net.tx - last.tx) / dt
                downRate = downRate * 0.6 + instantDown * 0.4
                upRate = upRate * 0.6 + instantUp * 0.4
            }
        }
        lastNet = (net.rx, net.tx, now)

        appendNetworkHistory()
        updateNetworkYMax()

        // Process enumeration is the only genuinely expensive sampler
        // (~1k syscalls) — run it at half cadence (~4s) and only while
        // a stats popover is visible.
        guard detailed else { return }
        processTick &+= 1
        if processTick % 2 == 0 {
            sampleProcesses()
        }
        // Interface info changes slowly — every ~10s is plenty.
        netInfoTick &+= 1
        if netInfoTick % 5 == 1 {
            Task.detached(priority: .utility) { [weak self] in
                let infos = SystemSampler.activeInterfaces()
                await self?.setInterfaces(infos)
            }
        }
        // Public IP: every ~10 minutes.
        publicIPTick &+= 1
        if publicIPTick % 300 == 1 {
            fetchPublicIP()
        }
    }

    private func setInterfaces(_ infos: [SystemSampler.InterfaceInfo]) {
        interfaces = infos
    }

    private func fetchPublicIP() {
        Task.detached(priority: .utility) { [weak self] in
            for endpoint in publicIPEndpoints {
                guard let url = URL(string: endpoint),
                      let (data, _) = try? await URLSession.shared.data(from: url),
                      let text = String(data: data, encoding: .utf8),
                      let ip = extractIPv4(from: text) else { continue }
                await self?.setPublicIP(ip)
                return
            }
        }
    }

    private func setPublicIP(_ ip: String) {
        publicIP = ip
    }

    // MARK: - Process sampling

    /// Enumerating all processes costs ~1k syscalls; run it off the main
    /// actor and hop back only to publish.
    private func sampleProcesses() {
        guard processSampleTask == nil else { return }
        processSampleTask = Task.detached(priority: .utility) { [weak self] in
            let infos = SystemSampler.processInfos()
            await self?.ingestProcesses(infos)
        }
    }

    private func ingestProcesses(_ infos: [SystemSampler.ProcessInfo]) {
        guard !Task.isCancelled else { return }
        processSampleTask = nil
        var currentCPU: [Int32: SystemSampler.ProcessCPUTime] = [:]
        currentCPU.reserveCapacity(infos.count)
        var samples: [ProcessSample] = []
        samples.reserveCapacity(infos.count)
        var hasCPUUsage = false
        for info in infos {
            currentCPU[info.pid] = info.cpu
            let cpu = lastProcessCPU[info.pid].flatMap { info.cpu.percent(since: $0) }
            hasCPUUsage = hasCPUUsage || cpu != nil
            samples.append(ProcessSample(pid: info.pid, name: info.name, cpuPercent: cpu ?? 0, memory: info.memory))
        }
        lastProcessCPU = currentCPU
        if hasCPUUsage {
            topCPU = Array(samples.filter { $0.cpuPercent > 0 }.sorted { $0.cpuPercent > $1.cpuPercent }.prefix(10))
        } else {
            topCPU = nil
        }
        topMemory = Array(samples.sorted { $0.memory > $1.memory }.prefix(10))
    }

    private func updateNetworkYMax() {
        let current = max(
            upHistory.max() ?? 0,
            downHistory.max() ?? 0,
            1024,
        )
        networkYMax = max(current, networkYMax * 0.94)
    }

    private func appendNetworkHistory() {
        upHistory.append(upRate)
        downHistory.append(downRate)
        if upHistory.count > Self.historyCapacity {
            upHistory.removeFirst()
            downHistory.removeFirst()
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

/// One row in the popovers' top-10 process lists.
struct ProcessSample: Identifiable, Equatable {
    let pid: Int32
    let name: String
    /// 0-100+ (multicore sum, like Activity Monitor).
    let cpuPercent: Double
    /// Physical memory footprint in bytes.
    let memory: UInt64

    var id: Int32 {
        pid
    }
}

/// Compact number formatting for the menu bar and the popovers.
enum Formatters {
    /// "12G" / "512M" — one decimal below 100, integer above.
    static func bytes(_ value: UInt64) -> String {
        if value == 0 {
            return "0"
        }
        let units = ["B", "K", "M", "G", "T"]
        var v = Double(value)
        var i = 0
        while v >= 1024, i < units.count - 1 {
            v /= 1024
            i += 1
        }
        return v >= 99.95
            ? "\(Int(v.rounded()))\(units[i])"
            : String(format: "%.1f%@", v, units[i])
    }

    /// "1.2M" / "35K" per second.
    static func rate(_ bytesPerSecond: Double) -> String {
        bytes(max(0, UInt64(bytesPerSecond.rounded())))
    }

    /// "37%" / "4.2%" — one decimal below 10, integer above.
    static func percent(_ value: Double) -> String {
        value >= 10
            ? "\(Int(value.rounded()))%"
            : String(format: "%.1f%%", value)
    }

    /// "23.4 / 32 GB" for the memory card; "3.6 / 4 TB" for large
    /// disks — the unit follows the total so big numbers stay readable.
    static func usagePair(_ used: UInt64, _ total: UInt64) -> String {
        let gb = 1024.0 * 1024.0 * 1024.0
        if total >= 1024 * 1024 * 1024 * 1024 {
            let tb = 1024.0 * gb
            return String(format: "%.1f / %.0f TB", Double(used) / tb, Double(total) / tb)
        }
        return String(format: "%.1f / %.0f GB", Double(used) / gb, Double(total) / gb)
    }
}
