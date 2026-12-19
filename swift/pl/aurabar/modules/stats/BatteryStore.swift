import AppKit
import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.ps
import OSLog

/// Live charge from IOPowerSources and the cycle count from AppleSmartBattery.
struct BatteryInfo: Equatable, Sendable {
    enum PowerState {
        case charging
        case charged
        case externalPower
        case batteryPower
    }

    /// 0-100.
    var percentage: Int
    var powerState: PowerState
    /// Minutes to full when charging, to empty on battery power.
    var timeRemaining: Int?
    var cycleCount: Int?
    var isCharging: Bool {
        powerState == .charging
    }
}

enum BatteryProbe: Equatable, Sendable {
    case notPresent
    case unreadable
    case reading(BatteryInfo)
}

/// Live charge and cycle count are independent of the system health report.
enum BatterySampler {
    /// IOPowerSources can block in synchronous IPC to powerd. Call on a worker.
    static func read() -> BatteryProbe {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
        else { return .unreadable }

        let probe = classify(sources.lazy.map { source in
            IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any]
        })
        guard case var .reading(info) = probe else { return probe }

        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if service != 0 {
            defer { IOObjectRelease(service) }
            if let cycles = IORegistryEntryCreateCFProperty(service, "CycleCount" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Int, cycles >= 0
            {
                info.cycleCount = cycles
            }
        }
        return .reading(info)
    }

    static func classify(_ descriptions: some Sequence<[String: Any]?>) -> BatteryProbe {
        var unreadable = false
        for description in descriptions {
            guard let description, let type = description[kIOPSTypeKey] as? String else {
                unreadable = true
                continue
            }
            guard type == kIOPSInternalBatteryType, (description[kIOPSIsPresentKey] as? Bool) != false else { continue }
            if let info = powerSource(description) {
                return .reading(info)
            }
            unreadable = true
        }
        return unreadable ? .unreadable : .notPresent
    }

    /// Use the maximum capacity reported by macOS, not a ratio of raw
    /// driver fields (which may have different units or calibration).
    /// Call off the main actor. The report is not logged or retained.
    static func maximumCapacity() -> Int? {
        guard !Task.isCancelled else { return nil }
        let process = Process()
        let output = Pipe()
        let finished = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["SPPowerDataType", "-json", "-detailLevel", "mini", "-timeout", "3"]
        process.environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "C"]) { _, new in new }
        process.standardOutput = output
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in finished.signal() }
        guard (try? process.run()) != nil else { return nil }
        let pid = process.processIdentifier
        let startedAt = SystemSampler.processStartTime(pid)
        let file = output.fileHandleForReading
        defer {
            try? file.close()
            if process.isRunning, let startedAt, SystemSampler.processStartTime(pid) == startedAt {
                // The tool's own timeout only bounds collection of report data.
                kill(pid, SIGKILL)
            }
        }
        let deadline = DispatchTime.now() + .seconds(5)
        var pollFD = pollfd(fd: file.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard fcntl(pollFD.fd, F_SETFL, O_NONBLOCK) != -1 else { return nil }
        var report = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !Task.isCancelled, DispatchTime.now() < deadline {
            let ready = poll(&pollFD, 1, 200)
            if ready == 0 || (ready < 0 && errno == EINTR) {
                continue
            }
            guard ready > 0 else { return nil }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(pollFD.fd, $0.baseAddress, $0.count) }
            if count == 0 {
                guard finished.wait(timeout: deadline) == .success, process.terminationStatus == 0 else { return nil }
                return maximumCapacity(from: report)
            }
            if count < 0, errno == EINTR || errno == EAGAIN {
                continue
            }
            guard count > 0, report.count + count <= 65536 else { return nil }
            report.append(contentsOf: buffer.prefix(count))
        }
        return nil
    }

    static func maximumCapacity(from data: Data) -> Int? {
        guard let report = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sections = report["SPPowerDataType"] as? [[String: Any]] else { return nil }
        for section in sections {
            guard let health = section["sppower_battery_health_info"] as? [String: Any],
                  let value = health["sppower_battery_health_maximum_capacity"] as? String,
                  value.last == "%", let percent = Int(value.dropLast()), (1 ... 100).contains(percent)
            else { continue }
            return percent
        }
        return nil
    }

    static func powerSource(_ description: [String: Any]) -> BatteryInfo? {
        guard (description[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType,
              (description[kIOPSIsPresentKey] as? Bool) != false,
              let current = description[kIOPSCurrentCapacityKey] as? Int, current >= 0,
              let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0,
              let source = description[kIOPSPowerSourceStateKey] as? String,
              source == kIOPSACPowerValue || source == kIOPSBatteryPowerValue
        else { return nil }

        let percentage = Int((Double(min(current, maximum)) / Double(maximum) * 100).rounded())
        let powerState: BatteryInfo.PowerState
        let minutes: Int?
        if (description[kIOPSIsChargingKey] as? Bool) == true {
            powerState = .charging
            minutes = description[kIOPSTimeToFullChargeKey] as? Int
        } else if source == kIOPSACPowerValue {
            let charged = (description[kIOPSIsChargedKey] as? Bool) ?? (percentage == 100)
            powerState = charged ? .charged : .externalPower
            minutes = nil
        } else {
            powerState = .batteryPower
            minutes = description[kIOPSTimeToEmptyKey] as? Int
        }
        return BatteryInfo(
            percentage: percentage,
            powerState: powerState,
            timeRemaining: minutes.flatMap { $0 >= 0 ? $0 : nil },
        )
    }
}

/// Separate assertions let a locked/inactive session release display
/// sleep prevention without ever dropping the idle-system-sleep assertion.
/// Activity operations are injectable so tests never change machine power policy.
@MainActor
final class BatterySleepPrevention {
    struct SessionState: Equatable {
        var screenLocked: Bool
        var isActive: Bool

        static func current() -> Self {
            guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
                // No usable session: do not keep a login/lock screen lit.
                return Self(screenLocked: true, isActive: false)
            }
            return Self(
                // This WindowServer key and the distributed lock/unlock
                // notifications are not exposed as named SDK constants.
                screenLocked: session["CGSSessionScreenIsLocked"] as? Bool ?? false,
                isActive: session[kCGSessionOnConsoleKey as String] as? Bool ?? false,
            )
        }
    }

    private var enabled = false
    private var sessionState: SessionState
    private let beginActivity: (ProcessInfo.ActivityOptions, String) -> NSObjectProtocol
    private let endActivity: (NSObjectProtocol) -> Void
    private var systemActivity: NSObjectProtocol?
    private var displayActivity: NSObjectProtocol?

    init(
        sessionState: SessionState,
        beginActivity: @escaping (ProcessInfo.ActivityOptions, String) -> NSObjectProtocol = {
            ProcessInfo.processInfo.beginActivity(options: $0, reason: $1)
        },
        endActivity: @escaping (NSObjectProtocol) -> Void = {
            ProcessInfo.processInfo.endActivity($0)
        },
    ) {
        self.sessionState = sessionState
        self.beginActivity = beginActivity
        self.endActivity = endActivity
    }

    func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
        updateActivities()
    }

    func setScreenLocked(_ locked: Bool) {
        sessionState.screenLocked = locked
        updateActivities()
    }

    func setSessionActive(_ active: Bool) {
        sessionState.isActive = active
        updateActivities()
    }

    func updateSessionState(_ state: SessionState) {
        sessionState = state
        updateActivities()
    }

    deinit {
        if let displayActivity {
            endActivity(displayActivity)
        }
        if let systemActivity {
            endActivity(systemActivity)
        }
    }

    private func updateActivities() {
        if enabled, systemActivity == nil {
            // Plain userInitiated includes idleSystemSleepDisabled.
            // AppNapDisabler must keep using the allowing-idle-sleep variant.
            systemActivity = beginActivity(.userInitiated, "AuraBar 防止系统自动休眠")
        }

        if enabled, sessionState.isActive, !sessionState.screenLocked {
            if displayActivity == nil {
                displayActivity = beginActivity(.idleDisplaySleepDisabled, "AuraBar 未锁屏时保持常亮")
            }
        } else if let activity = displayActivity {
            endActivity(activity)
            displayActivity = nil
        }

        if !enabled, let activity = systemActivity {
            endActivity(activity)
            systemActivity = nil
        }
    }
}

/// Coalesces requests while keeping a hard limit on the actual blocking calls.
/// A deadline revokes publication rights, not the outstanding worker's slot.
struct BatteryReadGate {
    private static let limit = 2
    private var outstanding: Set<UInt64> = []
    private var sequence: UInt64 = 0
    private var pending = false
    private var timeouts = 0
    private(set) var current: UInt64?

    var timeout: Duration {
        .seconds(min(60, 2 << timeouts))
    }

    mutating func request() -> UInt64? {
        pending = true
        return takePending()
    }

    mutating func takePending() -> UInt64? {
        guard pending, current == nil, outstanding.count < Self.limit else { return nil }
        pending = false
        sequence &+= 1
        current = sequence
        outstanding.insert(sequence)
        return sequence
    }

    mutating func finish(_ token: UInt64) -> Bool {
        guard outstanding.remove(token) != nil, token == current else { return false }
        current = nil
        timeouts = 0
        return true
    }

    mutating func expire(_ token: UInt64) -> Bool {
        guard token == current else { return false }
        current = nil
        pending = true
        timeouts = min(timeouts + 1, 5)
        return true
    }

    mutating func invalidate() {
        current = nil
        pending = false
    }
}

/// Owns the battery module's state. Refreshes are event-driven via the
/// IOPowerSources run loop source (AC attach/detach, capacity ticks and
/// charging-state changes all fire it — that's how the system menu bar
/// reacts instantly), with a relaxed 30s timer as a fallback for stale
/// time-remaining estimates.
///
/// Also owns the 防休眠 toggle: power management naturally belongs to the
/// battery module (on machines with a battery; the store exists either
/// way), and the toggle prefers ProcessInfo activities over wrapping
/// `caffeinate` so no helper process is needed.
@MainActor
final class BatteryStore: ObservableObject {
    enum Presence: Equatable {
        case unknown
        case absent
        case present
    }

    @Published private(set) var presence: Presence = .unknown
    @Published private(set) var charge = MetricSnapshot<BatteryInfo>()
    @Published private(set) var health = MetricSnapshot<Int>()

    private static let logger = Logger(subsystem: "cc.liubang.aurabar", category: "battery")

    /// UserDefaults key persisting the sleep-prevention toggle.
    static let preventSleepKey = "AuraBar.battery.preventSleep"

    /// When true, idle system sleep is always prevented; display sleep is
    /// prevented only while the session is active and unlocked. Persisted
    /// across launches and (re)acquired at startup when still on.
    @Published var preventSleep: Bool {
        didSet {
            guard preventSleep != oldValue else { return }
            UserDefaults.standard.set(preventSleep, forKey: Self.preventSleepKey)
            sleepPrevention.setEnabled(preventSleep)
        }
    }

    private var powerSourceRunLoopSource: CFRunLoopSource?
    private let sleepPrevention: BatterySleepPrevention
    private var sessionObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var readQueue = DispatchQueue(label: "AuraBar.battery.read", qos: .utility)
    private var readGate = BatteryReadGate()
    private var readDeadline: Task<Void, Never>?
    private var discoveryRetry: Task<Void, Never>?
    private var healthLookup: Task<Void, Never>?
    private var healthLookupAt: ContinuousClock.Instant?
    private var demand: PanelDemand = .none
    /// Refreshes only matter while the module is visible (status item
    /// inserted or popover open). The 30s fallback timer follows this;
    /// the power-source run loop source stays registered but no-ops —
    /// the events are rare and the callback is cheap. Every visibility
    /// change while visible also refreshes immediately: the fallback
    /// timer may have been paused for a long stretch.
    private lazy var sampler = SamplingController(
        interval: 30,
        tolerance: 10,
        onTick: { [weak self] in self?.refresh() },
        onVisibilityEvent: { [weak self] in self?.refresh() },
    )

    private var needsRead: Bool {
        presence == .unknown || (presence == .present && sampler.isActive)
    }

    func statusItemVisibilityChanged(_ visible: Bool) {
        sampler.statusItemVisibilityChanged(visible)
        if !needsRead {
            invalidateRead()
        }
    }

    func panelDemandChanged(_ next: PanelDemand) {
        guard demand != next else { return }
        demand = next
        sampler.popoverVisibilityChanged(next.isVisible)
        if next.needsDetails, presence == .present {
            refreshHealthIfNeeded()
        }
        if !needsRead {
            invalidateRead()
        }
    }

    init() {
        preventSleep = UserDefaults.standard.bool(forKey: Self.preventSleepKey)
        sleepPrevention = BatterySleepPrevention(
            sessionState: .init(screenLocked: true, isActive: false),
        )
        // Subscribe before sampling so a lock during startup cannot be lost
        // between the snapshot and notification registration.
        observeSessionChanges()
        sleepPrevention.updateSessionState(.current())
        sleepPrevention.setEnabled(preventSleep)
        observePowerSourceChanges()
        // Discovery is asynchronous and independent of menu-bar visibility.
        refresh()
        // Sleep may span a power-state change whose notification never
        // replays on wake — refresh immediately so the label catches up
        // without waiting for the next timer tick.
        let wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // Power policy must update even when battery sampling is hidden.
                self.sleepPrevention.updateSessionState(.current())
                self.invalidateRead()
                self.refresh()
            }
        }
        workspaceObservers.append(wakeObserver)
    }

    deinit {
        readDeadline?.cancel()
        discoveryRetry?.cancel()
        healthLookup?.cancel()
        for observer in sessionObservers {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        if let source = powerSourceRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    /// Registers for IOKit power-source notifications. The callback fires
    /// on the main run loop whenever the power source blob changes, so AC
    /// plug/unplug is reflected immediately instead of waiting for the
    /// next timer tick.
    private func observePowerSourceChanges() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let store = Unmanaged<BatteryStore>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor [weak store] in store?.refresh() }
        }, context)?.takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        powerSourceRunLoopSource = source
    }

    private func refresh() {
        guard needsRead else { return }
        if let sampledAt = charge.sampledAt, sampledAt.duration(to: .now) > .seconds(90) {
            markCharge(.unavailable)
        }
        if let token = readGate.request() {
            startRead(token)
        }
    }

    private func startRead(_ token: UInt64) {
        let timeout = readGate.timeout
        readDeadline = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            self?.readTimedOut(token)
        }
        readQueue.async { [weak self] in
            let probe = BatterySampler.read()
            Task { @MainActor [weak self] in self?.finishRead(token, with: probe) }
        }
    }

    private func finishRead(_ token: UInt64, with probe: BatteryProbe) {
        if readGate.finish(token) {
            readDeadline?.cancel()
            readDeadline = nil
            if needsRead {
                apply(probe)
            }
        }
        startPendingRead()
    }

    private func readTimedOut(_ token: UInt64) {
        guard readGate.expire(token) else { return }
        readDeadline = nil
        replaceReadQueue()
        Self.logger.error("Battery read timed out")
        markCharge(.unavailable)
        startPendingRead()
    }

    private func invalidateRead() {
        if readGate.current != nil {
            replaceReadQueue()
        }
        readGate.invalidate()
        readDeadline?.cancel()
        readDeadline = nil
        markCharge(.collecting)
    }

    private func replaceReadQueue() {
        readQueue = DispatchQueue(label: "AuraBar.battery.read", qos: .utility)
    }

    private func startPendingRead() {
        guard needsRead, let token = readGate.takePending() else { return }
        startRead(token)
    }

    private func apply(_ probe: BatteryProbe) {
        switch probe {
        case let .reading(info):
            charge.record(info, at: .now)
            if presence != .present {
                presence = .present
            }
            if demand.needsDetails {
                refreshHealthIfNeeded()
            }
        case .notPresent where presence != .present:
            presence = .absent
        case .unreadable, .notPresent:
            // An internal battery is not hot-pluggable. An empty read after
            // successful discovery is not a reason to remove its menu item.
            markCharge(.unavailable)
            if presence == .unknown {
                scheduleDiscoveryRetry()
            }
            return
        }
        discoveryRetry?.cancel()
        discoveryRetry = nil
    }

    private func scheduleDiscoveryRetry() {
        guard discoveryRetry == nil else { return }
        discoveryRetry = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(30), tolerance: .seconds(5))
            } catch {
                return
            }
            guard let self else { return }
            discoveryRetry = nil
            if presence == .unknown {
                refresh()
            }
        }
    }

    private func markCharge(_ state: MetricState) {
        var next = charge
        next.invalidate(state, at: .now, keepFor: .seconds(90))
        if next != charge {
            charge = next
        }
    }

    private func refreshHealthIfNeeded() {
        guard healthLookup == nil else { return }
        let now = ContinuousClock.now
        if let sampledAt = health.sampledAt, sampledAt.duration(to: now) < .seconds(12 * 3600) {
            return
        }
        if let healthLookupAt, healthLookupAt.duration(to: now) < .seconds(60) {
            return
        }
        healthLookupAt = now
        health.invalidate(.collecting, at: now, keepFor: .seconds(24 * 3600))
        healthLookup = Task.detached(priority: .utility) { [weak self] in
            let capacity = BatterySampler.maximumCapacity()
            await self?.ingestHealth(capacity)
        }
    }

    private func ingestHealth(_ capacity: Int?) {
        guard !Task.isCancelled else { return }
        healthLookup = nil
        if let capacity {
            health.record(capacity, at: .now)
        } else {
            health.invalidate(.unavailable, at: .now, keepFor: .seconds(24 * 3600))
        }
    }

    /// Locking is not the same as display sleep or session deactivation.
    /// Listen for both locks and fast user switching; none of these observers
    /// depend on the module's visibility or its sampling timer.
    private func observeSessionChanges() {
        let distributed = DistributedNotificationCenter.default()
        for (name, locked) in [
            ("com.apple.screenIsLocked", true),
            ("com.apple.screenIsUnlocked", false),
        ] {
            let observer = distributed.addObserver(
                forName: Notification.Name(name),
                object: nil,
                queue: .main,
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.sleepPrevention.setScreenLocked(locked)
                }
            }
            sessionObservers.append(observer)
        }

        let workspace = NSWorkspace.shared.notificationCenter
        let resignObserver = workspace.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            Task { @MainActor in
                self?.sleepPrevention.setSessionActive(false)
            }
        }
        let activeObserver = workspace.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            Task { @MainActor in
                // An active session can still be locked: resample both flags.
                self?.sleepPrevention.updateSessionState(.current())
            }
        }
        workspaceObservers.append(contentsOf: [resignObserver, activeObserver])
    }
}
