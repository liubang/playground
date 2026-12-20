import CoreWLAN
import Darwin
import Foundation
import SystemConfiguration

/// A PID can be reused; the kernel's start timestamp distinguishes instances.
struct ProcessIdentity: Hashable, Sendable {
    let pid: Int32
    let startedAt: UInt64
}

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
    struct MemoryBreakdown: Equatable {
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

    /// A point-in-time PID list; individual reads can still fail if a process exits.
    static func processIDs() -> ArraySlice<pid_t> {
        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return [] }
        // Leave room for processes that start between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(estimatedCount) + 32)
        let filled = pids.withUnsafeMutableBufferPointer { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count * MemoryLayout<pid_t>.stride))
        }
        guard filled > 0 else { return [] }
        return pids.prefix(Int(filled))
    }

    /// CPU time and footprint for each readable PID. Call off the main thread.
    static func processInfos() -> [ProcessInfo] {
        let pids = processIDs()
        var infos: [ProcessInfo] = []
        infos.reserveCapacity(pids.count)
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

    /// Start time in microseconds since the epoch, also available for
    /// system-owned GPU clients whose proc_pid_rusage can be denied.
    static func processStartTime(_ pid: pid_t) -> UInt64? {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var process = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &process, &size, nil, 0) == 0,
              size == MemoryLayout<kinfo_proc>.stride, process.kp_proc.p_pid == pid
        else { return nil }
        let start = process.kp_proc.p_un.__p_starttime
        guard start.tv_sec > 0, (0 ..< 1_000_000).contains(start.tv_usec) else { return nil }
        return UInt64(start.tv_sec) * 1_000_000 + UInt64(start.tv_usec)
    }

    /// Executable basename via proc_pidpath, falling back to the short
    /// kernel comm name.
    static func processName(_ pid: Int32) -> String {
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

    /// Wi-Fi and wired (en*) interfaces with a live IPv4 address,
    /// ordered with the default-route one first.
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

    private static let primaryIPv4Key = "State:/Network/Global/IPv4"
    private static let primaryIPv6Key = "State:/Network/Global/IPv6"
    private static let primaryDNSKey = "State:/Network/Global/DNS"
    private static let primaryProxiesKey = "State:/Network/Global/Proxies"

    /// The BSD name (e.g. "en5") of the interface carrying the default
    /// IPv4 route, from the SystemConfiguration dynamic store. nil when
    /// offline.
    private static func primaryInterfaceName() -> String? {
        let store = SCDynamicStoreCreate(nil, "AuraBar" as CFString, nil, nil)
        guard let store,
              let global = SCDynamicStoreCopyValue(store, primaryIPv4Key as CFString)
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

    /// Use the same interface scope as throughput, but require a live IPv4 address.
    private static func ipv4Addresses() -> [String: String]? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0 else { return nil }
        defer { freeifaddrs(addrs) }

        var result: [String: String] = [:]
        var ptr = addrs
        while let iface = ptr?.pointee {
            defer { ptr = iface.ifa_next }
            let name = String(cString: iface.ifa_name)
            guard isNetworkPort(name),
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

    // MARK: - Connection diagnostics

    struct WiFiLink: Equatable, Sendable {
        let interface: String?
        let bandGHz: Double?
        let channel: Int?
        let channelWidthMHz: Int?
        let transmitMbps: Double?
    }

    struct PrimaryNetworkConfiguration: Equatable, Sendable {
        struct Gateway: Equatable, Sendable {
            let address: String
            let interface: String?
        }

        let ipv4Gateway: Gateway?
        let ipv6Gateway: Gateway?
        let dnsServers: [String]
    }

    enum ProxyMode: String, Sendable {
        case http = "HTTP"
        case https = "HTTPS"
        case socks = "SOCKS"
        case pac = "自动配置（PAC）"
        case discovery = "自动发现（WPAD）"
        case ftp = "FTP"
        case rtsp = "RTSP"
        case gopher = "Gopher"
    }

    struct NetworkDiagnostics: Equatable, Sendable {
        let wifi: WiFiLink?
        let primary: PrimaryNetworkConfiguration?
        // nil is an unavailable source; [] is a read with no matching entries.
        let tunnelCandidates: [String]?
        let proxyModes: [ProxyMode]?
    }

    /// Local, synchronous snapshots only. VPN status may block in a separate
    /// system service and is read independently of these link/config values.
    static func networkDiagnostics(shouldContinue: () -> Bool) -> NetworkDiagnostics? {
        let wifi = wifiLink()
        guard shouldContinue() else { return nil }
        let keys = [primaryIPv4Key, primaryIPv6Key, primaryDNSKey, primaryProxiesKey]
        let store = SCDynamicStoreCreate(nil, "AuraBar" as CFString, nil, nil)
        guard shouldContinue() else { return nil }
        let state = store.flatMap { SCDynamicStoreCopyMultiple($0, keys as CFArray, nil) as? [String: Any] }
        guard shouldContinue() else { return nil }
        return NetworkDiagnostics(
            wifi: wifi,
            primary: state.map {
                primaryNetworkConfiguration(
                    ipv4: $0[primaryIPv4Key] as? [String: Any],
                    ipv6: $0[primaryIPv6Key] as? [String: Any],
                    dns: $0[primaryDNSKey] as? [String: Any],
                )
            },
            tunnelCandidates: activeTunnelCandidates(),
            proxyModes: state.map { enabledProxyModes(in: $0[primaryProxiesKey] as? [String: Any] ?? [:]) },
        )
    }

    private static func wifiLink() -> WiFiLink? {
        // Association is independent of SSID visibility and of having an IPv4 address.
        guard let wifi = CWWiFiClient.shared().interface() else { return nil }
        let mode = wifi.interfaceMode()
        guard mode == .station || mode == .IBSS else { return nil }
        let rate = wifi.transmitRate()
        let transmitMbps = rate.isFinite && rate > 0 ? rate : nil
        let channel = wifi.wlanChannel()
        let band: Double? = switch channel?.channelBand {
        case .band2GHz?: 2.4
        case .band5GHz?: 5
        case .band6GHz?: 6
        default: nil
        }
        let width: Int? = switch channel?.channelWidth {
        case .width20MHz?: 20
        case .width40MHz?: 40
        case .width80MHz?: 80
        case .width160MHz?: 160
        default: nil
        }
        return WiFiLink(
            interface: wifi.interfaceName,
            bandGHz: band,
            channel: channel.flatMap { $0.channelNumber > 0 ? $0.channelNumber : nil },
            channelWidthMHz: width,
            transmitMbps: transmitMbps,
        )
    }

    static func primaryNetworkConfiguration(
        ipv4: [String: Any]?,
        ipv6: [String: Any]?,
        dns: [String: Any]?,
    ) -> PrimaryNetworkConfiguration {
        func gateway(in state: [String: Any]?, routerKey: String) -> PrimaryNetworkConfiguration.Gateway? {
            guard let address = state?[routerKey] as? String, !address.isEmpty else { return nil }
            let interface = state?[kSCDynamicStorePropNetPrimaryInterface as String] as? String
            return .init(address: address, interface: interface)
        }
        let servers = dns?[kSCPropNetDNSServerAddresses as String] as? [String] ?? []
        var seen: Set<String> = []
        return .init(
            ipv4Gateway: gateway(in: ipv4, routerKey: kSCPropNetIPv4Router as String),
            ipv6Gateway: gateway(in: ipv6, routerKey: kSCPropNetIPv6Router as String),
            dnsServers: servers.filter { !$0.isEmpty && seen.insert($0).inserted },
        )
    }

    static func enabledProxyModes(in settings: [String: Any]) -> [ProxyMode] {
        let flags: [(CFString, ProxyMode)] = [
            (kSCPropNetProxiesHTTPEnable, .http),
            (kSCPropNetProxiesHTTPSEnable, .https),
            (kSCPropNetProxiesSOCKSEnable, .socks),
            (kSCPropNetProxiesProxyAutoConfigEnable, .pac),
            (kSCPropNetProxiesProxyAutoDiscoveryEnable, .discovery),
            (kSCPropNetProxiesFTPEnable, .ftp),
            (kSCPropNetProxiesRTSPEnable, .rtsp),
            (kSCPropNetProxiesGopherEnable, .gopher),
        ]
        return flags.compactMap { key, mode in
            (settings[key as String] as? NSNumber)?.doubleValue == 1 ? mode : nil
        }
    }

    static func connectedSystemVPNServices(shouldContinue: () -> Bool) -> [String]? {
        guard let preferences = SCPreferencesCreate(nil, "AuraBar" as CFString, nil), shouldContinue(),
              let services = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService]
        else { return nil }
        var connected: [String] = []
        var hasUnreadableStatus = false
        for service in services {
            guard shouldContinue() else { return nil }
            guard SCNetworkServiceGetEnabled(service), isVPNServiceInterface(SCNetworkServiceGetInterface(service))
            else { continue }
            guard let id = SCNetworkServiceGetServiceID(service),
                  let connection = SCNetworkConnectionCreateWithServiceID(nil, id, nil, nil)
            else {
                hasUnreadableStatus = true
                continue
            }
            guard shouldContinue() else { return nil }
            let status = SCNetworkConnectionGetStatus(connection)
            if status == .invalid {
                hasUnreadableStatus = true
            } else if status == .connected {
                let name = (SCNetworkServiceGetName(service) as String?)?.trimmingCharacters(in: .whitespacesAndNewlines)
                connected.append(name.flatMap { $0.isEmpty ? nil : $0 } ?? "未命名服务")
            }
        }
        return hasUnreadableStatus && connected.isEmpty ? nil : connected.sorted()
    }

    private static func isVPNServiceInterface(_ interface: SCNetworkInterface?) -> Bool {
        var layer = interface
        while let current = layer {
            let type = SCNetworkInterfaceGetInterfaceType(current) as String?
            // PPP by itself can be PPPoE; look for a VPN layer rather than counting PPP as VPN.
            if type == "VPN" || type == kSCNetworkInterfaceTypeIPSec as String
                || type == kSCNetworkInterfaceTypeL2TP as String
            {
                return true
            }
            layer = SCNetworkInterfaceGetInterface(current)
        }
        return false
    }

    /// An interface-level hint, not evidence of an active VPN or of traffic using the interface.
    /// address contains the 4 or 16 network-order bytes of its assigned address.
    static func isActiveTunnelCandidate(name: String, flags: UInt32, address: [UInt8]) -> Bool {
        let required = UInt32(IFF_UP | IFF_RUNNING | IFF_POINTOPOINT)
        guard flags & required == required, flags & UInt32(IFF_LOOPBACK) == 0,
              ["utun", "ipsec", "tun"].contains(where: { prefix in
                  guard name.hasPrefix(prefix) else { return false }
                  let suffix = name.utf8.dropFirst(prefix.utf8.count)
                  return !suffix.isEmpty && suffix.allSatisfy { (48 ... 57).contains($0) }
              }) else { return false }
        switch address.count {
        case 4:
            // Exclude unspecified, loopback, link-local, multicast and reserved space.
            return (1 ..< 224).contains(address[0]) && address[0] != 127
                && !(address[0] == 169 && address[1] == 254)
        case 16:
            // Accept only global unicast (2000::/3) or unique local (fc00::/7).
            return address[0] & 0xE0 == 0x20 || address[0] & 0xFE == 0xFC
        default:
            return false
        }
    }

    private static func activeTunnelCandidates() -> [String]? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0 else { return nil }
        defer { freeifaddrs(addrs) }
        var seen: Set<String> = []
        var ptr = addrs
        while let iface = ptr?.pointee {
            defer { ptr = iface.ifa_next }
            guard let addr = iface.ifa_addr else { continue }
            let raw = UnsafeRawPointer(addr)
            let address: [UInt8]
            switch Int32(addr.pointee.sa_family) {
            case AF_INET:
                guard Int(addr.pointee.sa_len) >= MemoryLayout<sockaddr_in>.size else { continue }
                address = withUnsafeBytes(of: raw.loadUnaligned(as: sockaddr_in.self).sin_addr) { Array($0) }
            case AF_INET6:
                guard Int(addr.pointee.sa_len) >= MemoryLayout<sockaddr_in6>.size else { continue }
                address = withUnsafeBytes(of: raw.loadUnaligned(as: sockaddr_in6.self).sin6_addr) { Array($0) }
            default:
                continue
            }
            let name = String(cString: iface.ifa_name)
            if isActiveTunnelCandidate(name: name, flags: iface.ifa_flags, address: address) {
                seen.insert(name)
            }
        }
        return seen.sorted()
    }

    // MARK: - Network

    /// macOS assigns en* BSD names to Wi-Fi and Ethernet ports (including
    /// USB Ethernet). Don't count the same traffic again on a VPN tunnel,
    /// software bridge, or peer-to-peer virtual interface.
    private static func isNetworkPort(_ name: String) -> Bool {
        name.hasPrefix("en") && name.utf8.count > 2 && name.utf8.dropFirst(2).allSatisfy { (48 ... 57).contains($0) }
    }

    /// IFMIB exposes the full counters. NET_RT_IFLIST2 has 64-bit fields,
    /// but macOS quantizes and truncates them for non-platform binaries.
    static func networkBytes() -> TransferCounters? {
        var mib: [Int32] = [CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFALLDATA, 0, IFDATA_GENERAL]
        let count = UInt32(mib.count)
        let stride = MemoryLayout<ifmibdata>.stride
        for _ in 0 ..< 2 {
            var length = 0
            guard sysctl(&mib, count, nil, &length, nil, 0) == 0, length > 0, length.isMultiple(of: stride)
            else { return nil }
            var interfaces = [ifmibdata](repeating: ifmibdata(), count: length / stride)
            let result = interfaces.withUnsafeMutableBytes { bytes in
                sysctl(&mib, count, bytes.baseAddress, &length, nil, 0)
            }
            if result != 0 {
                // An interface may have appeared between the sizing and data calls.
                if errno == ENOMEM {
                    continue
                }
                return nil
            }
            guard length > 0, length.isMultiple(of: stride), length / stride <= interfaces.count else { return nil }
            return networkCounters(in: interfaces.prefix(length / stride))
        }
        return nil
    }

    static func networkCounters(
        in interfaces: ArraySlice<ifmibdata>,
        indexForName: (String) -> UInt32 = { if_nametoindex($0) },
    ) -> TransferCounters? {
        var sources: [UInt64: TransferCounters.Bytes] = [:]
        for interface in interfaces where interface.ifmd_flags & UInt32(IFF_LOOPBACK) == 0 {
            let name = withUnsafeBytes(of: interface.ifmd_name) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            guard isNetworkPort(name) else { continue }
            let id = UInt64(indexForName(name))
            guard id > 0, sources[id] == nil else { return nil }
            sources[id] = .init(incoming: interface.ifmd_data.ifi_ibytes, outgoing: interface.ifmd_data.ifi_obytes)
        }
        return TransferCounters(sources: sources)
    }
}

/// nettop's first delta frame contains lifetime counters. Subsequent frames
/// contain interval bytes, including flows that closed since the preceding frame.
struct NetworkProcessFrames {
    static let interval = 2
    private static let minimumGap: Duration = .seconds(1)
    private static let maximumGap: Duration = .seconds(4)

    private struct Row {
        let pid: Int32
        let name: String
        let incoming: UInt64
        let outgoing: UInt64
    }

    private struct Frame {
        let at: ContinuousClock.Instant
        let elapsed: Duration?
        let previousTimestamp: Double?
        let incomingFirst: Bool
        var timestamp: Double?
        var rows: [Int32: Row] = [:]
        var isValid = true

        func ranking(completedAt time: ContinuousClock.Instant) -> NetworkProcessRanking {
            guard isValid else { return .unavailable }
            guard let elapsed, NetworkProcessFrames.isSamplingInterval(elapsed),
                  NetworkProcessFrames.isSamplingInterval(at.duration(to: time)) else { return .sampling }
            let deliverySeconds = elapsed / .seconds(1)
            let seconds: Double
            if let timestamp, let previousTimestamp {
                let delta = timestamp - previousTimestamp
                let sourceSeconds = delta < 0 ? delta + 86400 : delta
                // Validate the producer's interval against the monotonic clock,
                // then prefer source time to avoid including PTY delivery jitter.
                guard sourceSeconds > 0, abs(sourceSeconds - deliverySeconds) <= 0.25 else { return .sampling }
                seconds = sourceSeconds
            } else {
                // An empty frame has a header but no source timestamp.
                seconds = deliverySeconds
            }
            func top(_ key: KeyPath<Row, UInt64>) -> [ProcessRateSample] {
                rows.values.filter { $0[keyPath: key] > 0 }.sorted {
                    let lhs = $0[keyPath: key]
                    let rhs = $1[keyPath: key]
                    return lhs == rhs ? $0.pid < $1.pid : lhs > rhs
                }.prefix(ProcessRateReading.limit).map {
                    ProcessRateSample(pid: $0.pid, name: $0.name, rate: Double($0[keyPath: key]) / seconds)
                }
            }
            return .ready(incoming: top(\.incoming), outgoing: top(\.outgoing))
        }
    }

    private var pending = Data()
    private var frame: Frame?
    private(set) var headerCount = 0

    mutating func consume(_ data: Data, at time: ContinuousClock.Instant) -> [NetworkProcessRanking] {
        pending.append(data)
        var readings: [NetworkProcessRanking] = []
        var start = pending.startIndex
        while let end = pending[start...].firstIndex(of: 0x0A) {
            var line = pending[start ..< end]
            if line.last == 0x0D {
                line = line.dropLast()
            }
            if let ranking = consumeLine(String(decoding: line, as: UTF8.self), at: time) {
                readings.append(ranking)
            }
            start = end + 1
        }
        if start > pending.startIndex {
            pending.removeSubrange(pending.startIndex ..< start)
        }
        // A broken producer must not grow an unterminated line indefinitely.
        if pending.count > 4096 {
            self = Self()
            readings.append(.unavailable)
        }
        return readings
    }

    private mutating func consumeLine(_ line: String, at time: ContinuousClock.Instant) -> NetworkProcessRanking? {
        if line.hasPrefix("time,") {
            var columns = line.split(separator: ",", omittingEmptySubsequences: false)
            if columns.last == "" {
                columns.removeLast()
            }
            guard columns.count == 4, columns[1].isEmpty,
                  (columns[2] == "bytes_in" && columns[3] == "bytes_out")
                  || (columns[2] == "bytes_out" && columns[3] == "bytes_in")
            else {
                frame = nil
                return .unavailable
            }
            headerCount += 1
            let previous = frame
            frame = Frame(
                at: time,
                elapsed: previous?.at.duration(to: time),
                previousTimestamp: previous?.timestamp,
                incomingFirst: columns[2] == "bytes_in",
            )
            // Only the next header proves the preceding frame is complete.
            return previous?.ranking(completedAt: time) ?? .sampling
        }
        guard frame?.isValid == true, !line.isEmpty else { return nil }
        guard let first = line.firstIndex(of: ",") else {
            frame?.isValid = false
            return nil
        }
        if frame?.timestamp == nil {
            guard let timestamp = Self.secondsSinceMidnight(line[..<first]) else {
                frame?.isValid = false
                return nil
            }
            frame?.timestamp = timestamp
        }
        var payload = line[line.index(after: first)...]
        if payload.last == "," {
            payload = payload.dropLast()
        }
        // Read the two numeric columns from the right; process names may contain commas.
        guard let last = payload.lastIndex(of: ","),
              let split = payload[..<last].lastIndex(of: ","),
              let left = UInt64(payload[payload.index(after: split) ..< last]),
              let right = UInt64(payload[payload.index(after: last)...])
        else {
            frame?.isValid = false
            return nil
        }
        var label = String(payload[..<split])
        if label.first == "\"", label.last == "\"", label.count >= 2 {
            label = label.dropFirst().dropLast().replacingOccurrences(of: "\"\"", with: "\"")
        }
        // System/anonymous lines cannot be attributed to a positive PID.
        guard let dot = label.lastIndex(of: "."), let pid = Int32(label[label.index(after: dot)...]), pid > 0
        else { return nil }
        // Do not combine identities if a PID appears twice in a window. No
        // cross-frame PID baseline or live name lookup is used for this source.
        guard frame?.rows[pid] == nil, let incomingFirst = frame?.incomingFirst else {
            frame?.isValid = false
            return nil
        }
        let name = String(label[..<dot])
        frame?.rows[pid] = Row(
            pid: pid, name: name.isEmpty ? "进程 \(pid)" : name,
            incoming: incomingFirst ? left : right, outgoing: incomingFirst ? right : left,
        )
        return nil
    }

    private static func isSamplingInterval(_ interval: Duration) -> Bool {
        interval >= minimumGap && interval <= maximumGap
    }

    private static func secondsSinceMidnight(_ time: Substring) -> Double? {
        let fields = time.split(separator: ":")
        guard fields.count == 3, let hour = Int(fields[0]), (0 ..< 24).contains(hour),
              let minute = Int(fields[1]), (0 ..< 60).contains(minute),
              let second = Double(fields[2]), second >= 0, second < 60
        else { return nil }
        return Double(hour * 3600 + minute * 60) + second
    }
}

/// One Apple-supplied nettop child, with all mutable state confined to a
/// utility queue. Keeping the session alive preserves closed TCP/UDP flows.
final class NetworkProcessMonitor: @unchecked Sendable {
    typealias Publish = @Sendable (NetworkProcessRanking) -> Void

    /// Give nettop a natural exit even if AuraBar crashes. Rotate only
    /// after a full batch; each new session discards its cumulative frame.
    private static let batchSize = 31
    private static let retryDelay: DispatchTimeInterval = .seconds(5)

    private final class Session {
        let id: UUID
        let process: Process
        // nettop spins on EOF if the parent closes its stdin write end.
        let input: Pipe
        let reader: DispatchSourceRead
        let watchdog: DispatchSourceTimer
        let processStart: UInt64?
        var frames = NetworkProcessFrames()
        var lastHeader: ContinuousClock.Instant = .now
        var stopping = false

        init(id: UUID, process: Process, input: Pipe, reader: DispatchSourceRead, watchdog: DispatchSourceTimer) {
            self.id = id
            self.process = process
            self.input = input
            self.reader = reader
            self.watchdog = watchdog
            processStart = SystemSampler.processStartTime(process.processIdentifier)
        }
    }

    private let queue = DispatchQueue(label: "AuraBar.network-processes", qos: .utility)
    private var session: Session?
    private var publish: Publish?
    private var retryToken: UUID?

    func start(_ publish: @escaping Publish) {
        queue.async {
            self.publish = publish
            self.launchIfNeeded()
        }
    }

    func stop() {
        queue.async { self.cancel() }
    }

    func shutdown() {
        queue.sync { cancel() }
    }

    private func cancel() {
        publish = nil
        retryToken = nil
        if let session {
            stop(session)
        }
    }

    private func launchIfNeeded() {
        guard session == nil, publish != nil else { return }
        retryToken = nil
        var master: Int32 = -1
        var slave: Int32 = -1
        // nettop uses block buffering for pipes. A private PTY delivers each
        // sample promptly without running nettop in interactive display mode.
        guard openpty(&master, &slave, nil, nil, nil) == 0 else {
            scheduleRetry()
            return
        }
        let fd = master
        let output = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
        defer { try? output.close() }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) != -1, fcntl(slave, F_SETFD, FD_CLOEXEC) != -1,
              fcntl(fd, F_SETFL, O_NONBLOCK) != -1
        else {
            Darwin.close(fd)
            scheduleRetry()
            return
        }
        let id = UUID()
        let process = Process()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        process.arguments = [
            "-n", "-P", "-L", String(Self.batchSize), "-x", "-d",
            "-J", "time,bytes_in,bytes_out", "-s", String(NetworkProcessFrames.interval),
        ]
        process.environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "C"]) { _, new in new }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] _ in
            self?.queue.async { [weak self] in self?.didExit(id) }
        }
        do {
            try process.run()
        } catch {
            Darwin.close(fd)
            scheduleRetry()
            return
        }
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let watchdog = DispatchSource.makeTimerSource(queue: queue)
        session = Session(id: id, process: process, input: input, reader: reader, watchdog: watchdog)
        reader.setEventHandler { [weak self] in self?.read(fd, sessionID: id) }
        reader.setCancelHandler { Darwin.close(fd) }
        reader.activate()
        watchdog.setEventHandler { [weak self] in self?.checkStaleness(id) }
        let cadence = DispatchTimeInterval.seconds(NetworkProcessFrames.interval)
        watchdog.schedule(deadline: .now() + cadence, repeating: cadence, leeway: .milliseconds(500))
        watchdog.activate()
    }

    private func read(_ fd: Int32, sessionID: UUID) {
        guard let session, session.id == sessionID, !session.stopping else { return }
        var data = Data(count: 16384)
        let count = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if count > 0 {
            data.removeSubrange(count ..< data.count)
            ingest(data, in: session, at: .now)
        } else if count == 0 || errno == EIO {
            // PTY EOF can race Foundation's termination notification.
            // Leave reaping and rotation to didExit (or the watchdog).
            session.reader.cancel()
        } else if errno != EAGAIN, errno != EINTR {
            scheduleRetry()
            stop(session)
        }
    }

    private func ingest(_ data: Data, in session: Session, at time: ContinuousClock.Instant) {
        let headers = session.frames.headerCount
        let reading = session.frames.consume(data, at: time).last
        if session.frames.headerCount != headers {
            session.lastHeader = time
        }
        if let reading {
            publish?(reading)
        }
    }

    private func checkStaleness(_ id: UUID) {
        guard let session, session.id == id, !session.stopping,
              session.lastHeader.duration(to: .now) > StatsTrend.maximumGap else { return }
        scheduleRetry()
        stop(session)
    }

    private func scheduleRetry() {
        guard publish != nil, retryToken == nil else { return }
        publish?(.unavailable)
        let token = UUID()
        retryToken = token
        queue.asyncAfter(deadline: .now() + Self.retryDelay) { [weak self] in
            guard let self, retryToken == token else { return }
            retryToken = nil
            launchIfNeeded()
        }
    }

    private func stop(_ session: Session) {
        guard !session.stopping else { return }
        session.stopping = true
        // Signal before closing the PTY; a fast reopen waits for didExit.
        session.process.terminate()
        session.reader.cancel()
        session.watchdog.cancel()
        let id = session.id
        queue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
            guard let session = self?.session, session.id == id, session.process.isRunning,
                  let startedAt = session.processStart,
                  SystemSampler.processStartTime(session.process.processIdentifier) == startedAt else { return }
            kill(session.process.processIdentifier, SIGKILL)
        }
    }

    private func didExit(_ id: UUID) {
        guard let session, session.id == id else { return }
        session.reader.cancel()
        session.watchdog.cancel()
        self.session = nil
        guard publish != nil, retryToken == nil else { return }
        if session.stopping || (session.process.terminationStatus == 0 && session.frames.headerCount >= Self.batchSize - 1) {
            launchIfNeeded()
        } else {
            scheduleRetry()
        }
    }
}
