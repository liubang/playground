import Foundation
import IOKit

/// GPU snapshot: display name, live device utilization and — when the
/// driver reports it — GPU-allocated memory.
struct GPUInfo: Identifiable, Equatable, Sendable {
    let id: UInt64
    /// Display title ("Apple M4 Pro", "AMD Radeon Pro 5500M"…).
    var name: String
    /// 0...1, device utilization in the driver sense.
    var utilization: Double
    /// In-use GPU memory in bytes. On Apple silicon this is unified memory,
    /// not dedicated VRAM or the driver's larger allocation counter.
    var memoryUsed: UInt64?
}

/// Reads GPUs with usable metrics through IOKit's IOAccelerator class.
/// The "PerformanceStatistics" dictionary's keys vary by vendor:
/// - Apple (AGXAccelerator*): "Device Utilization %",
///   "In use system memory" (bytes, unified memory)
/// - Intel: "Utilization %"
/// - AMD: "GPU Activity(%)"
///
/// Properties are fetched one at a time (CreateCFProperty): the full
/// property set of an AGX accelerator includes the driver's
/// IOReportLegend — a several-hundred-kilobyte histogram schema that
/// copying every sample would brand the menu bar its own benchmark.
enum GPUSampler {
    static func devices() -> [GPUInfo] {
        var devices: [GPUInfo] = []
        guard visitAccelerators({ service in
            guard let id = registryID(of: service),
                  let stats = property("PerformanceStatistics", of: service) as? [String: Any],
                  let utilization = utilization(from: stats)
            else { return }
            devices.append(GPUInfo(
                id: id,
                name: name(for: service),
                utilization: min(utilization / 100, 1),
                memoryUsed: memory(from: stats),
            ))
        }) else { return [] }
        return devices.sorted { $0.id < $1.id }
    }

    struct APIUsage: Equatable {
        var queueCount = 0
        var nanoseconds: UInt64 = 0
    }

    struct ProcessUsage {
        let identity: ProcessIdentity
        let creatorName: String
        let usageByAPI: [String: APIUsage]
    }

    /// AGX reports cumulative GPU execution time (ns) per queue. Its user
    /// clients aren't registered services; enumerate them under the accelerator.
    /// nil means no driver exposes this accounting. An empty snapshot can be idle.
    static func processUsage() -> [UInt64: ProcessUsage]? {
        var counters: [UInt64: ProcessUsage] = [:]
        var supported = false
        var valid = true
        var startTimes: [pid_t: UInt64?] = [:]
        guard visitAccelerators({ service in
            var iterator: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(service, kIOServicePlane, &iterator) == KERN_SUCCESS else {
                valid = false
                return
            }
            defer { IOObjectRelease(iterator) }
            while case let client = IOIteratorNext(iterator), client != 0 {
                defer { IOObjectRelease(client) }
                guard !Task.isCancelled else { return }
                guard IOObjectConformsTo(client, "IOGPUDeviceUserClient") != 0,
                      let usage = property("AppUsage", of: client) else { continue }
                guard let usageByAPI = accumulatedUsage(usage) else {
                    valid = false
                    continue
                }
                supported = true
                guard !usageByAPI.isEmpty, let id = registryID(of: client),
                      let creator = creator(property("IOUserClientCreator", of: client))
                else { continue }
                let startedAt: UInt64?
                if let cached = startTimes[creator.pid] {
                    startedAt = cached
                } else {
                    startedAt = SystemSampler.processStartTime(creator.pid)
                    startTimes.updateValue(startedAt, forKey: creator.pid)
                }
                guard let startedAt else { continue }
                counters[id] = ProcessUsage(
                    identity: .init(pid: creator.pid, startedAt: startedAt),
                    creatorName: creator.name,
                    usageByAPI: usageByAPI,
                )
            }
            valid = valid && IOIteratorIsValid(iterator) != 0
        }), supported, valid else { return nil }
        return counters
    }

    static func accumulatedUsage(_ property: Any?) -> [String: APIUsage]? {
        guard let entries = property as? [[String: Any]] else { return nil }
        var totals: [String: APIUsage] = [:]
        for entry in entries {
            guard let api = entry["API"] as? String, !api.isEmpty,
                  let ns = unsigned(entry["accumulatedGPUTime"])
            else { return nil }
            var value = totals[api, default: APIUsage()]
            let (sum, overflow) = value.nanoseconds.addingReportingOverflow(ns)
            guard !overflow else { return nil }
            value.queueCount += 1
            value.nanoseconds = sum
            totals[api] = value
        }
        return totals
    }

    static func creator(_ property: Any?) -> (pid: pid_t, name: String)? {
        guard let owner = property as? String, owner.hasPrefix("pid "),
              let separator = owner.firstIndex(of: ","),
              let pid = pid_t(owner[owner.index(owner.startIndex, offsetBy: 4) ..< separator]), pid > 0
        else { return nil }
        let name = owner[owner.index(after: separator)...].trimmingCharacters(in: .whitespaces)
        return (pid, name)
    }

    private static func unsigned(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return UInt64(number.stringValue)
    }

    private static func visitAccelerators(_ visit: (io_service_t) -> Void) -> Bool {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOAccelerator"),
            &iterator,
        ) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard !Task.isCancelled else { return false }
            visit(service)
        }
        return !Task.isCancelled && IOIteratorIsValid(iterator) != 0
    }

    private static func registryID(of entry: io_registry_entry_t) -> UInt64? {
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS ? id : nil
    }

    /// Utilization percentage under whichever vendor key the driver
    /// uses; discrete GPUs can exceed 100, clamped by the caller.
    private static func utilization(from stats: [String: Any]) -> Double? {
        for key in ["Device Utilization %", "Utilization %", "GPU Activity(%)"] {
            if let value = (stats[key] as? NSNumber)?.doubleValue, value.isFinite, value >= 0 {
                return value
            }
        }
        return nil
    }

    static func memory(from stats: [String: Any]) -> UInt64? {
        unsigned(stats["In use system memory"])
    }

    /// Display title resolution order: the accelerator's own "model"
    /// string ("Apple M4 Pro" on AGX), then the PCI parent's model
    /// ("Intel UHD Graphics 630", "AMD Radeon Pro 5500M" on discrete
    /// GPUs), then the SoC brand via sysctl, then a generic fallback.
    private static func name(for service: io_registry_entry_t) -> String {
        if let model = modelString(of: service) {
            return model
        }
        if let model = pciModelName(for: service) {
            return model
        }
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        if size > 0 {
            var buffer = [CChar](repeating: 0, count: size)
            sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0)
            let brand = String(cString: buffer)
            if !brand.isEmpty {
                return brand
            }
        }
        return "GPU"
    }

    /// The accelerator's PCI parent registry entry carries the marketed
    /// GPU name in its "model" property. nil on Apple silicon, where the
    /// AGX accelerator is not a PCI device.
    private static func pciModelName(for service: io_registry_entry_t) -> String? {
        var parent: io_registry_entry_t = 0
        // kIOPCIDevicePlane ("IOPCIDevice") isn't exposed to Swift —
        // IOKit.pci has no Swift module — use the plane name directly.
        guard IORegistryEntryGetParentEntry(
            service,
            "IOPCIDevice",
            &parent,
        ) == KERN_SUCCESS, parent != 0 else { return nil }
        defer { IOObjectRelease(parent) }
        return modelString(of: parent)
    }

    /// A registry entry's "model" string. Registry strings arrive as
    /// NUL-terminated CFData on some nodes and CFString on others.
    private static func modelString(of entry: io_registry_entry_t) -> String? {
        switch property("model", of: entry) {
        case let string as String:
            return string.isEmpty ? nil : string
        case let data as Data:
            let string = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
            return string?.isEmpty == false ? string : nil
        default:
            return nil
        }
    }

    private static func property(_ name: String, of entry: io_registry_entry_t) -> Any? {
        IORegistryEntryCreateCFProperty(entry, name as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
    }
}
