import Darwin
import Foundation
import IOKit

/// Cumulative disk I/O counters for block storage and processes, plus
/// the boot volume's capacity. DiskStore derives rates from successive snapshots.
enum DiskSampler {
    /// Block-device counters since each driver was attached (not since boot
    /// for all disks). Keep the registry ID so hot-plugs can't become spikes.
    static func deviceBytes() -> TransferCounters? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOBlockStorageDriver"),
            &iterator,
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var sources: [UInt64: TransferCounters.Bytes] = [:]
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS,
                  let stats = IORegistryEntryCreateCFProperty(
                      service, "Statistics" as CFString, kCFAllocatorDefault, 0,
                  )?.takeRetainedValue() as? [String: Any],
                  let read = (stats["Bytes (Read)"] as? NSNumber).flatMap({ UInt64($0.stringValue) }),
                  let written = (stats["Bytes (Write)"] as? NSNumber).flatMap({ UInt64($0.stringValue) })
            else { continue }
            sources[id] = .init(incoming: read, outgoing: written)
        }
        guard IOIteratorIsValid(iterator) != 0 else { return nil }
        return TransferCounters(sources: sources)
    }

    struct ProcessBytes {
        let read: UInt64
        let written: UInt64
    }

    /// The kernel's cumulative disk I/O attribution for readable processes.
    /// V2 is the smallest rusage flavor with read/write bytes and start time.
    /// No path or name lookups here; only the ranked rows need those.
    static func processBytes() -> [ProcessIdentity: ProcessBytes] {
        let pids = SystemSampler.processIDs()
        var counters: [ProcessIdentity: ProcessBytes] = [:]
        counters.reserveCapacity(pids.count)
        var usage = rusage_info_v2()
        for pid in pids where pid > 0 {
            guard !Task.isCancelled else { return [:] }
            guard readUsage(pid, into: &usage), usage.ri_proc_start_abstime > 0 else { continue }
            let id = ProcessIdentity(pid: pid, startedAt: usage.ri_proc_start_abstime)
            counters[id] = ProcessBytes(read: usage.ri_diskio_bytesread, written: usage.ri_diskio_byteswritten)
        }
        return counters
    }

    static func processName(_ id: ProcessIdentity) -> String {
        guard !Task.isCancelled else { return "" }
        let name = SystemSampler.processName(id.pid)
        guard !name.isEmpty else { return "" }
        // The PID could have changed hands while looking up the name.
        var usage = rusage_info_v2()
        guard readUsage(id.pid, into: &usage), usage.ri_proc_start_abstime == id.startedAt else { return "" }
        return name
    }

    private static func readUsage(_ pid: pid_t, into usage: inout rusage_info_v2) -> Bool {
        withUnsafeMutablePointer(to: &usage) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) == 0
            }
        }
    }

    /// Boot volume capacity in the Finder sense.
    struct VolumeInfo: Equatable, Sendable {
        var name: String
        var total: UInt64
        /// Space Finder counts as free (purgeable included).
        var available: UInt64

        var used: UInt64 {
            total - min(available, total)
        }
    }

    /// The boot volume's capacity snapshot. Uses
    /// the OS estimate for important writes, which includes reclaimable
    /// space. It can differ from instantaneous free blocks (df).
    static func bootVolume() -> VolumeInfo? {
        let keys: Set<URLResourceKey> = [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ]
        guard let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity, total > 0,
              let available = values.volumeAvailableCapacityForImportantUsage, available >= 0
        else { return nil }
        return VolumeInfo(
            name: values.volumeName ?? "Macintosh HD",
            total: UInt64(total),
            available: min(UInt64(available), UInt64(total)),
        )
    }
}
