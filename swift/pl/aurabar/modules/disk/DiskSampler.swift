import Darwin
import DiskArbitration
import Foundation
import IOKit

/// Cumulative disk I/O counters and capacity for the boot and local external volumes.
/// DiskStore derives rates from successive snapshots.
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

    struct ExternalVolumeCapacity: Equatable, Sendable {
        let total: UInt64
        /// Filesystem-available space, not Finder's purgeable-space estimate.
        let available: UInt64
    }

    struct ExternalVolume: Identifiable, Equatable, Sendable {
        let id: String // Mount path (not the volume name, which need not be unique).
        let name: String
        let isAPFS: Bool
        var capacity: ExternalVolumeCapacity?
    }

    struct ExternalVolumeScan: Equatable, Sendable {
        var volumes: [ExternalVolume]
        let hasUnidentifiedMounts: Bool
        var refreshTimedOut = false
    }

    enum ExternalVolumeProgress: Sendable {
        case listing(ExternalVolumeScan)
        case capacity(index: Int, ExternalVolumeCapacity)
    }

    enum ExternalMedia: Equatable {
        case external, excluded, unknown
    }

    /// Read only mount metadata from the kernel's cache. MNT_WAIT here would
    /// ask every mount for fresh capacity, including unresponsive network shares.
    static func scanExternalVolumes(shouldContinue: () -> Bool, publish: (ExternalVolumeProgress) -> Void) {
        guard shouldContinue() else { return }
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
        defer { free(buffer) }
        guard count > 0, let buffer else { return }

        let session = DASessionCreate(kCFAllocatorDefault)
        var volumes: [(volume: ExternalVolume, fsid: fsid_t)] = []
        var seenPaths: Set<String> = []
        var hasUnidentifiedMounts = false
        for mount in UnsafeBufferPointer(start: buffer, count: Int(count)) {
            guard shouldContinue() else { return }
            let path = mountString(mount.f_mntonname)
            let fileSystem = mountString(mount.f_fstypename)
            guard let device = externalMountDevice(
                flags: mount.f_flags, source: mountString(mount.f_mntfromname), path: path, fileSystem: fileSystem,
            ), seenPaths.insert(path).inserted else { continue }
            guard let session,
                  let disk = device.withCString({ DADiskCreateFromBSDName(kCFAllocatorDefault, session, $0) })
            else {
                hasUnidentifiedMounts = true
                continue
            }
            switch externalBacking(of: disk) {
            case .excluded: continue
            case .unknown:
                hasUnidentifiedMounts = true
                continue
            case .external: break
            }
            guard shouldContinue() else { return }
            let description = DADiskCopyDescription(disk) as? [String: Any]
            let name = description?[kDADiskDescriptionVolumeNameKey as String] as? String
            let kind = description?[kDADiskDescriptionVolumeKindKey as String] as? String
            let volume = ExternalVolume(
                id: path,
                name: name.flatMap { $0.isEmpty ? nil : $0 } ?? URL(fileURLWithPath: path, isDirectory: true).lastPathComponent,
                isAPFS: fileSystem == "apfs" || (fileSystem == "lifs" && kind == "apfs"),
                capacity: nil,
            )
            volumes.append((volume, mount.f_fsid))
        }
        guard shouldContinue() else { return }
        volumes.sort {
            let order = $0.volume.name.localizedStandardCompare($1.volume.name)
            return order == .orderedSame ? $0.volume.id < $1.volume.id : order == .orderedAscending
        }
        // Publish mount metadata before any live capacity query. A hung volume
        // cannot hide the list or undo capacity readings that already arrived.
        publish(.listing(.init(volumes: volumes.map(\.volume), hasUnidentifiedMounts: hasUnidentifiedMounts)))
        for (index, entry) in volumes.enumerated() {
            guard shouldContinue() else { return }
            if let capacity = externalCapacity(at: entry.volume.id, for: entry.fsid) {
                publish(.capacity(index: index, capacity))
            }
        }
    }

    static func externalMountDevice(flags: UInt32, source: String, path: String, fileSystem: String) -> String? {
        guard flags & UInt32(MNT_LOCAL) != 0,
              flags & UInt32(MNT_DONTBROWSE | MNT_ROOTFS | MNT_SNAPSHOT) == 0,
              path.hasPrefix("/"), path != "/"
        else { return nil }
        let name: Substring
        if source.hasPrefix("/dev/") {
            name = source.dropFirst("/dev/".count)
        } else if fileSystem == "lifs", let separator = source.range(of: "://"), separator.lowerBound != source.startIndex {
            // Disk Arbitration also accepts local userspace mounts such as msdos://disk5s1/….
            name = source[separator.upperBound...].prefix { $0 != "/" }
        } else {
            return nil
        }
        guard name.hasPrefix("disk") else { return nil }
        let slices = name.dropFirst("disk".count).split(separator: "s", omittingEmptySubsequences: false)
        guard !slices.isEmpty, slices.allSatisfy({ slice in
            !slice.isEmpty && slice.utf8.allSatisfy { (48 ... 57).contains($0) } // ASCII '0' ... '9'
        }) else { return nil }
        return "/dev/\(name)"
    }

    /// Use the backing storage's attributes rather than those of a synthesized
    /// APFS volume. A DMG stays virtual even if its image file lives on USB.
    private static func externalBacking(of disk: DADisk) -> ExternalMedia {
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return .unknown }
        defer { IOObjectRelease(media) }

        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(
            media, kIOServicePlane,
            IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively), &iterator,
        ) == KERN_SUCCESS else { return .unknown }
        defer { IOObjectRelease(iterator) }

        // Check all provider branches, so an internal or virtual backing
        // cannot be mistaken for a fully external container.
        var result: ExternalMedia = .unknown
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard let properties = IORegistryEntryCreateCFProperty(
                entry, "Protocol Characteristics" as CFString, kCFAllocatorDefault, 0,
            )?.takeRetainedValue() as? [String: Any] else { continue }
            switch externalMedia(
                interconnect: properties["Physical Interconnect"] as? String,
                location: properties["Physical Interconnect Location"] as? String,
            ) {
            case .excluded: return .excluded
            case .external: result = .external
            case .unknown: break
            }
        }
        return IOIteratorIsValid(iterator) != 0 ? result : .unknown
    }

    static func externalMedia(interconnect: String?, location: String?) -> ExternalMedia {
        if interconnect == "Virtual Interface" || location == "File" || location == "RAM" || location == "Internal" {
            return .excluded
        }
        guard location != "Internal/External", let interconnect, !interconnect.isEmpty else { return .unknown }
        if location == "External" || ["USB", "Thunderbolt", "FireWire"].contains(interconnect) {
            return .external
        }
        return .unknown
    }

    private static func externalCapacity(at path: String, for fileSystemID: fsid_t) -> ExternalVolumeCapacity? {
        // A metadata-only descriptor does not prevent the user from unmounting.
        let fd = open(path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        // The path may now refer to another mount. Match the full filesystem
        // identity before asking the filesystem to refresh its capacity.
        guard matchesMount(fd, fileSystemID) else { return nil }
        var current = statfs()
        guard fstatfs(fd, &current) == 0, current.f_fsid.val == fileSystemID.val,
              current.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        return externalVolumeCapacity(
            blockSize: current.f_bsize, totalBlocks: current.f_blocks, availableBlocks: current.f_bavail,
        )
    }

    private static func matchesMount(_ fd: Int32, _ fileSystemID: fsid_t) -> Bool {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = UInt32(ATTR_CMN_FSID)
        // Query volume attributes rather than the directory's attributes when
        // possible. A directory ACL need not prevent reading volume metadata.
        attributes.volattr = ATTR_VOL_INFO | UInt32(ATTR_VOL_MOUNTFLAGS)
        let options = UInt32(FSOPT_RETURN_REALDEV)
        var volume = (length: UInt32(0), fsid: fsid_t(), flags: UInt32(0))
        let volumeSize = MemoryLayout.size(ofValue: volume)
        if fgetattrlist(fd, &attributes, &volume, volumeSize, options) == 0 {
            return volume.length == UInt32(volumeSize) && volume.fsid.val == fileSystemID.val && volume.flags & UInt32(MNT_LOCAL) != 0
        }
        guard errno == ENOTSUP || errno == EINVAL || errno == ENOSYS else { return false }
        attributes.volattr = 0
        var identity = (length: UInt32(0), fsid: fsid_t())
        let identitySize = MemoryLayout.size(ofValue: identity)
        return fgetattrlist(fd, &attributes, &identity, identitySize, options) == 0
            && identity.length == UInt32(identitySize) && identity.fsid.val == fileSystemID.val
    }

    static func externalVolumeCapacity(
        blockSize: UInt32, totalBlocks: UInt64, availableBlocks: UInt64,
    ) -> ExternalVolumeCapacity? {
        // Reject negative/sentinel block counts before clamping available to total.
        guard blockSize > 0, blockSize != .max, totalBlocks > 0,
              totalBlocks <= UInt64(Int64.max), availableBlocks <= UInt64(Int64.max) else { return nil }
        let size = UInt64(blockSize)
        let (total, overflow) = totalBlocks.multipliedReportingOverflow(by: size)
        guard !overflow else { return nil }
        return ExternalVolumeCapacity(total: total, available: min(availableBlocks, totalBlocks) * size)
    }

    private static func mountString(_ field: some Any) -> String {
        withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
