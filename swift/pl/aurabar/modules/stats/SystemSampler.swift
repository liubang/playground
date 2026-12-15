import CoreWLAN
import Darwin
import Foundation
import SystemConfiguration

/// Pure sampling functions over Mach/Darwin kernel interfaces — no
/// third-party dependencies, no IOKit. Each call is a self-contained
/// snapshot; rates and percentages are derived by diffing consecutive
/// snapshots in SystemStatsStore.
enum SystemSampler {
    /// Reuse one Mach send right for the process lifetime.
    private static let hostPort = mach_host_self()

    // MARK: - CPU

    /// Cumulative jiffies of one core, from PROCESSOR_CPU_LOAD_INFO.
    struct CPUTicks {
        var user: UInt32 = 0
        var system: UInt32 = 0
        var idle: UInt32 = 0
        var nice: UInt32 = 0

        func delta(since previous: Self) -> (busy: UInt64, total: UInt64)? {
            // Subtract each counter before widening so a 32-bit wrap is harmless.
            let busy = UInt64(user &- previous.user) + UInt64(system &- previous.system)
                + UInt64(nice &- previous.nice)
            let total = busy + UInt64(idle &- previous.idle)
            // A backwards/reset counter can look like a wrap with billions of ticks.
            guard total <= UInt64(Int32.max) else { return nil }
            return (busy, total)
        }
    }

    static func cpuUsage(
        from previous: [CPUTicks],
        to current: [CPUTicks],
    ) -> (overall: Double, perCore: [Double])? {
        guard previous.count == current.count else { return nil }
        var busy: UInt64 = 0
        var total: UInt64 = 0
        var perCore: [Double] = []
        perCore.reserveCapacity(current.count)
        for (old, new) in zip(previous, current) {
            guard let delta = new.delta(since: old) else { return nil }
            busy += delta.busy
            total += delta.total
            perCore.append(delta.total > 0 ? Double(delta.busy) / Double(delta.total) : 0)
        }
        guard total > 0 else { return nil }
        return (Double(busy) / Double(total), perCore)
    }

    /// Per-core ticks, in core order.
    static func cpuTicks() -> [CPUTicks]? {
        var numCPUs: natural_t = 0
        var info: processor_info_array_t?
        var count = mach_msg_type_number_t(0)
        let kr = host_processor_info(
            hostPort,
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUs,
            &info,
            &count,
        )
        guard kr == KERN_SUCCESS, let info else { return nil }
        defer {
            let size = vm_size_t(count) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), size)
        }

        let stride = Int(CPU_STATE_MAX)
        guard numCPUs > 0, Int(count) == Int(numCPUs) * stride else { return nil }
        return (0 ..< Int(numCPUs)).map { cpu in
            let base = cpu * stride
            return CPUTicks(
                user: UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]),
                system: UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]),
                idle: UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]),
                nice: UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]),
            )
        }
    }

    // MARK: - Memory

    /// The kernel exposes the same levels as Dispatch memory-pressure events.
    enum MemoryPressure: UInt32 {
        case normal = 1
        case warning = 2
        case critical = 4
    }

    /// Read the current level even if AuraBar hasn't seen a pressure transition yet.
    static func memoryPressure() -> MemoryPressure? {
        var level: UInt32 = 0
        var size = MemoryLayout<UInt32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0,
              size == MemoryLayout<UInt32>.size
        else { return nil }
        return MemoryPressure(rawValue: level)
    }

    /// Estimate of Activity Monitor's Memory Used, excluding reclaimable file cache.
    struct MemoryBreakdown {
        let app: UInt64
        let wired: UInt64
        let compressed: UInt64
        let total: UInt64

        var used: UInt64 {
            app + wired + compressed
        }

        var fraction: Double {
            Double(used) / Double(total)
        }

        init?(stats: vm_statistics64, pageSize: UInt64, total: UInt64) {
            guard pageSize > 0, total > 0, stats.internal_page_count >= stats.purgeable_count
            else { return nil }
            let appPages = UInt64(stats.internal_page_count - stats.purgeable_count)
            let wiredPages = UInt64(stats.wire_count)
            let compressedPages = UInt64(stats.compressor_page_count)
            // The kernel counters are not read as one atomic snapshot. Discard
            // inconsistent counts rather than publishing an impossible fraction.
            guard appPages + wiredPages + compressedPages <= total / pageSize else { return nil }
            app = appPages * pageSize
            wired = wiredPages * pageSize
            compressed = compressedPages * pageSize
            self.total = total
        }
    }

    static func memory() -> MemoryBreakdown? {
        var stats = vm_statistics64()
        let wordSize = MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / wordSize)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS,
              let offset = MemoryLayout<vm_statistics64>.offset(of: \.internal_page_count),
              Int(count) * wordSize >= offset + MemoryLayout.size(ofValue: stats.internal_page_count)
        else { return nil }

        var pageSize: vm_size_t = 0
        guard host_page_size(hostPort, &pageSize) == KERN_SUCCESS else { return nil }
        var total: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        guard sysctlbyname("hw.memsize", &total, &size, nil, 0) == 0,
              size == MemoryLayout<UInt64>.size
        else { return nil }
        return MemoryBreakdown(stats: stats, pageSize: UInt64(pageSize), total: total)
    }

    // MARK: - Processes

    /// Cumulative user + system time and the sampling instant, both in Mach ticks.
    struct ProcessCPUTime {
        let ticks: UInt64
        let sampledAt: UInt64
        let startedAt: UInt64

        func percent(since previous: Self) -> Double? {
            // The PID may have been reused between the two snapshots.
            guard startedAt == previous.startedAt, sampledAt > previous.sampledAt, ticks >= previous.ticks
            else { return nil }
            // The timebase cancels out; 100% represents one fully busy core.
            return Double(ticks - previous.ticks) / Double(sampledAt - previous.sampledAt) * 100
        }
    }

    /// Per-process snapshot for the top-N lists.
    struct ProcessInfo {
        var pid: Int32
        var name: String
        var cpu: ProcessCPUTime
        /// Physical footprint in bytes, as reported by Activity Monitor.
        var memory: UInt64
    }

    /// CPU time and footprint for each readable PID. Call off the main thread.
    static func processInfos() -> [ProcessInfo] {
        let byteSize = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard byteSize > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(byteSize) / MemoryLayout<pid_t>.stride)
        let filled = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, byteSize)
        guard filled > 0 else { return [] }

        var infos: [ProcessInfo] = []
        infos.reserveCapacity(Int(filled) / MemoryLayout<pid_t>.stride)
        for pid in pids where pid > 0 {
            if Task.isCancelled {
                return []
            }
            var usage = rusage_info_v0()
            // libproc takes an opaque pointer to storage for the chosen revision.
            let result = withUnsafeMutablePointer(to: &usage) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
                }
            }
            guard result == 0 else { continue }
            let cpu = ProcessCPUTime(
                ticks: usage.ri_user_time + usage.ri_system_time,
                sampledAt: mach_absolute_time(),
                startedAt: usage.ri_proc_start_abstime,
            )
            infos.append(ProcessInfo(
                pid: pid,
                name: processName(pid),
                cpu: cpu,
                memory: usage.ri_phys_footprint,
            ))
        }
        return infos
    }

    /// Executable basename via proc_pidpath, falling back to the short
    /// kernel comm name.
    private static func processName(_ pid: Int32) -> String {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if proc_pidpath(pid, &path, UInt32(MAXPATHLEN)) > 0 {
            let full = String(cString: path)
            if !full.isEmpty {
                return (full as NSString).lastPathComponent
            }
        }
        var short = [CChar](repeating: 0, count: 64)
        proc_name(pid, &short, 64)
        return String(cString: short)
    }

    // MARK: - Interface info

    /// Snapshot of one active network interface for the connection card.
    struct InterfaceInfo: Identifiable, Equatable, Sendable {
        enum Kind {
            case wifi
            case ethernet
        }

        /// BSD interface name, stable when IPs or the default route change.
        var id: String
        var kind: Kind
        /// SSID on Wi-Fi (nil without location permission — macOS 14
        /// treats SSID as location privacy), or the localized interface
        /// display name ("USB 10/100/1000 LAN", "以太网").
        var title: String
        /// dBm, Wi-Fi only.
        var rssi: Int?
        /// IPv4 of this interface.
        var localIP: String
        /// True when this interface carries the default IPv4 route —
        /// on a Mac with both Wi-Fi and ethernet up, service order
        /// decides, and it isn't necessarily Wi-Fi.
        var isPrimary: Bool
    }

    /// All interfaces with a live IPv4 address, ordered with the
    /// default-route one first. Virtual interfaces (utun, bridge,
    /// awdl/llw, Thunderbolt bridge members) are excluded.
    static func activeInterfaces() -> [InterfaceInfo]? {
        guard let ipv4 = ipv4Addresses() else { return nil }
        let primary = primaryInterfaceName()
        let wifi = CWWiFiClient.shared().interface()
        var result: [InterfaceInfo] = []

        for (name, ip) in ipv4.sorted(by: { $0.key < $1.key }) {
            if let wifi, name == wifi.interfaceName {
                // ssid() returns nil when the app lacks location permission.
                result.append(InterfaceInfo(
                    id: name,
                    kind: .wifi,
                    title: wifi.ssid() ?? "Wi-Fi",
                    rssi: wifi.rssiValue(),
                    localIP: ip,
                    isPrimary: name == primary,
                ))
            } else {
                result.append(InterfaceInfo(
                    id: name,
                    kind: .ethernet,
                    title: interfaceDisplayName(for: name) ?? "以太网",
                    rssi: nil,
                    localIP: ip,
                    isPrimary: name == primary,
                ))
            }
        }
        // Default-route interface first; Swift's sort is unstable, so
        // partition explicitly to keep the name order of the rest.
        return result.filter(\.isPrimary) + result.filter { !$0.isPrimary }
    }

    /// The BSD name (e.g. "en5") of the interface carrying the default
    /// IPv4 route, from the SystemConfiguration dynamic store. nil when
    /// offline.
    private static func primaryInterfaceName() -> String? {
        let store = SCDynamicStoreCreate(nil, "AuraBar" as CFString, nil, nil)
        guard let store,
              let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString)
              as? [String: Any]
        else { return nil }
        return global[kSCDynamicStorePropNetPrimaryInterface as String] as? String
    }

    /// Localized hardware-port name ("USB 10/100/1000 LAN", "Ethernet")
    /// for a BSD interface name, from SystemConfiguration's interface
    /// table — the same names Network settings shows. nil if unknown.
    private static func interfaceDisplayName(for bsdName: String) -> String? {
        guard let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return nil }
        for interface in all where SCNetworkInterfaceGetBSDName(interface) as String? == bsdName {
            if let name = SCNetworkInterfaceGetLocalizedDisplayName(interface) as String? {
                return name
            }
        }
        return nil
    }

    /// BSD name → IPv4 for every up-and-running non-loopback interface.
    /// Virtual interfaces that don't count as a "connection" are
    /// filtered out by name prefix.
    private static func ipv4Addresses() -> [String: String]? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0 else { return nil }
        defer { freeifaddrs(addrs) }

        let virtualPrefixes = ["lo", "utun", "bridge", "awdl", "llw", "anpi", "vmnet"]
        var result: [String: String] = [:]
        var ptr = addrs
        while let iface = ptr?.pointee {
            defer { ptr = iface.ifa_next }
            let name = String(cString: iface.ifa_name)
            guard !virtualPrefixes.contains(where: { name.hasPrefix($0) }),
                  result[name] == nil,
                  Int32(iface.ifa_flags) & IFF_UP != 0,
                  Int32(iface.ifa_flags) & IFF_RUNNING != 0,
                  let addr = iface.ifa_addr,
                  Int32(addr.pointee.sa_family) == AF_INET else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let rc = getnameinfo(
                addr,
                socklen_t(MemoryLayout<sockaddr_in>.stride),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST,
            )
            guard rc == 0 else { continue }
            result[name] = String(cString: host)
        }
        return result
    }

    // MARK: - Network

    /// NET_RT_IFLIST2 provides 64-bit byte counters. The 32-bit fields in
    /// getifaddrs roll over every 4 GiB, even during ordinary downloads.
    static func networkBytes() -> TransferCounters? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        let count = UInt32(mib.count)
        for _ in 0 ..< 2 {
            var length = 0
            guard sysctl(&mib, count, nil, &length, nil, 0) == 0, length > 0 else { return nil }
            var buffer = Data(count: length)
            let result = buffer.withUnsafeMutableBytes { bytes in
                sysctl(&mib, count, bytes.baseAddress, &length, nil, 0)
            }
            if result != 0 {
                // An interface may have appeared between the sizing and data calls.
                if errno == ENOMEM {
                    continue
                }
                return nil
            }
            return buffer.withUnsafeBytes { bytes in
                networkCounters(in: UnsafeRawBufferPointer(rebasing: bytes.prefix(length)))
            }
        }
        return nil
    }

    static func networkCounters(in bytes: UnsafeRawBufferPointer) -> TransferCounters? {
        var offset = 0
        var rx: UInt64 = 0
        var tx: UInt64 = 0
        var sources = Set<UInt16>()
        while offset < bytes.count {
            // All routing messages start with native UInt16 length, version and type.
            guard bytes.count - offset >= 4 else { return nil }
            let length = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            guard length >= 4, length <= bytes.count - offset else { return nil }
            defer { offset += length }
            guard bytes[offset + 2] == RTM_VERSION, bytes[offset + 3] == RTM_IFINFO2 else { continue }
            guard length >= MemoryLayout<if_msghdr2>.size else { return nil }
            let interface = bytes.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
            guard interface.ifm_flags & IFF_LOOPBACK == 0,
                  sources.insert(interface.ifm_index).inserted
            else { continue }
            let (nextRX, rxOverflow) = rx.addingReportingOverflow(interface.ifm_data.ifi_ibytes)
            let (nextTX, txOverflow) = tx.addingReportingOverflow(interface.ifm_data.ifi_obytes)
            guard !rxOverflow, !txOverflow else { return nil }
            rx = nextRX
            tx = nextTX
        }
        guard !sources.isEmpty else { return nil }
        return TransferCounters(incoming: rx, outgoing: tx, sourceIDs: sources)
    }
}
