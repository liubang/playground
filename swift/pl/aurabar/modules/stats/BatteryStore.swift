import AppKit
import CoreFoundation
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

struct BatteryPowerReading: Equatable, Sendable {
    enum CurrentSource: Equatable, Sendable { case instantaneous, average }

    /// Positive while charging; negative while discharging. This is pack power only.
    let watts: Double
    let currentSource: CurrentSource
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
            let cycles = IORegistryEntryCreateCFProperty(
                service, "CycleCount" as CFString, kCFAllocatorDefault, 0,
            )?.takeRetainedValue() as? Int
            info.cycleCount = cycles.flatMap { $0 >= 0 ? $0 : nil }
        }
        return .reading(info)
    }

    static func batteryPower() -> BatteryPowerReading? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        // Read voltage, current and state together, not as separate snapshots.
        var properties: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let registry = properties?.takeRetainedValue() as? [String: Any]
        else { return nil }
        return batteryPower(from: registry, now: .now)
    }

    static func externalAdapterWatts() -> Int? {
        let details = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any]
        return adapterWatts(from: details)
    }

    /// The adapter's reported capability, not measured input power.
    static func adapterWatts(from adapter: [String: Any]?) -> Int? {
        guard let rating = integer(adapter?[kIOPSPowerAdapterWattsKey])?.int64Value, (1 ... 1000).contains(rating)
        else { return nil }
        return Int(rating)
    }

    static func batteryPower(from registry: [String: Any], now: Date) -> BatteryPowerReading? {
        // Use one coherent registry snapshot, even if the separate powerd charge
        // query failed. AppleSmartBattery fields vary by model; reject stale or
        // implausible readings rather than guessing the units or direction.
        guard let connected = registry["ExternalConnected"] as? Bool,
              let charging = registry["IsCharging"] as? Bool, connected || !charging,
              let updated = registry["UpdateTime"] as? NSNumber, CFGetTypeID(updated) != CFBooleanGetTypeID(),
              (-5 ... 90).contains(now.timeIntervalSince1970 - updated.doubleValue),
              let millivolts = integer(registry["Voltage"])?.int64Value, (1000 ... 30000).contains(millivolts)
        else { return nil }
        let fields: [(String, BatteryPowerReading.CurrentSource)] = [("InstantAmperage", .instantaneous), ("Amperage", .average)]
        for (key, currentSource) in fields {
            // Some drivers store negative current in an unsigned NSNumber.
            guard let milliamps = integer(registry[key])?.int64Value, (-30000 ... 30000).contains(milliamps),
                  charging ? milliamps > 0 : (connected ? milliamps <= 0 : milliamps < 0)
            else { continue }
            let watts = Double(millivolts) * Double(milliamps) / 1_000_000
            return .init(watts: watts, currentSource: currentSource)
        }
        return nil
    }

    private static func integer(_ value: Any?) -> NSNumber? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: number.objCType)) else { return nil }
        return number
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
final class BatterySleepPrevention: ObservableObject {
    enum TimedDuration: Int, CaseIterable {
        case halfHour = 30
        case hour = 60

        var title: String {
            self == .halfHour ? "30 分钟" : "1 小时"
        }
    }

    struct TimedSession: Equatable {
        let deadline: ContinuousClock.Instant
        let keepDisplayAwake: Bool

        func remainingSeconds(at now: ContinuousClock.Instant = .now) -> Int {
            Int(max(0, ceil(now.duration(to: deadline) / .seconds(1))))
        }
    }

    enum Mode: Equatable {
        case off, continuous, timed(TimedSession)
    }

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

    @Published private(set) var mode: Mode = .off
    private var sessionState: SessionState
    private let persistContinuous: (Bool) -> Void
    private var expiration: Task<Void, Never>?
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
        persistContinuous: @escaping (Bool) -> Void = { _ in },
    ) {
        self.sessionState = sessionState
        self.beginActivity = beginActivity
        self.endActivity = endActivity
        self.persistContinuous = persistContinuous
    }

    func setEnabled(_ enabled: Bool) {
        changeMode(enabled ? .continuous : .off)
    }

    func startTimed(_ duration: TimedDuration, keepDisplayAwake: Bool, at now: ContinuousClock.Instant = .now) {
        // The app's persisted switch is independent of a one-shot session.
        guard mode != .continuous else { return }
        changeMode(.timed(.init(deadline: now + .seconds(duration.rawValue * 60), keepDisplayAwake: keepDisplayAwake)))
    }

    func expireIfNeeded(at now: ContinuousClock.Instant = .now) {
        guard case let .timed(session) = mode, session.deadline <= now else { return }
        changeMode(.off)
    }

    func stopForTermination() {
        changeMode(.off, persist: false)
    }

    private func changeMode(_ next: Mode, persist: Bool = true) {
        guard mode != next else { return }
        let wasContinuous = mode == .continuous
        expiration?.cancel()
        expiration = nil
        mode = next
        if persist, wasContinuous != (next == .continuous) {
            persistContinuous(next == .continuous)
        }
        updateActivities()
        if case let .timed(session) = next {
            expiration = Task { [weak self] in
                do {
                    // The timer includes time spent in actual system sleep.
                    try await Task.sleep(until: session.deadline, clock: .continuous)
                } catch { return }
                guard !Task.isCancelled else { return }
                self?.expireIfNeeded()
            }
        }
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
        expiration?.cancel()
        if let displayActivity {
            endActivity(displayActivity)
        }
        if let systemActivity {
            endActivity(systemActivity)
        }
    }

    private func updateActivities() {
        let enabled = mode != .off
        let keepDisplayAwake = switch mode {
        case .off: false
        case .continuous: true
        case let .timed(session): session.keepDisplayAwake
        }
        if enabled, systemActivity == nil {
            // Plain userInitiated includes idleSystemSleepDisabled.
            // AppNapDisabler must keep using the allowing-idle-sleep variant.
            systemActivity = beginActivity(.userInitiated, "AuraBar 防止系统自动休眠")
        }

        if keepDisplayAwake, sessionState.isActive, !sessionState.screenLocked {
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
/// Owns the shared sleep-prevention policy even on desktops, where there
/// need not be a visible battery module.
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
    @Published private(set) var power = MetricSnapshot<BatteryPowerReading>()
    @Published private(set) var adapterPower = MetricSnapshot<Int>()

    private static let logger = Logger(subsystem: "cc.liubang.aurabar", category: "battery")

    // Preserve the existing preference for continuous mode only.
    private static let preventSleepKey = "AuraBar.battery.preventSleep"
    let sleepPrevention: BatterySleepPrevention

    private var powerSourceRunLoopSource: CFRunLoopSource?
    private var sessionObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var readQueue = DispatchQueue(label: "AuraBar.battery.read", qos: .utility)
    private var readGate = BatteryReadGate()
    private var readDeadline: Task<Void, Never>?
    private var discoveryRetry: Task<Void, Never>?
    private var healthLookup: Task<Void, Never>?
    private var healthLookupAt: ContinuousClock.Instant?
    private var demand: PanelDemand = .none
    private let batteryPowerRead = BoundedDetailRead<BatteryPowerReading>(
        label: "AuraBar.battery-power", timeout: .seconds(3), read: { _ in BatterySampler.batteryPower() },
    )
    private let adapterPowerRead = BoundedDetailRead<Int>(
        label: "AuraBar.adapter-power", timeout: .seconds(3), read: { _ in BatterySampler.externalAdapterWatts() },
    )
    private var lastPowerDetailsRefresh: ContinuousClock.Instant?
    private var sleeping = false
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
        !sleeping && (presence == .unknown || (presence == .present && sampler.isActive))
    }

    func statusItemVisibilityChanged(_ visible: Bool) {
        sampler.statusItemVisibilityChanged(visible)
        if !needsRead {
            invalidateRead()
        }
    }

    func panelDemandChanged(_ next: PanelDemand) {
        guard demand != next else { return }
        let previous = demand
        demand = next
        if previous.needsDetails, !next.needsDetails {
            clearPower()
        }
        sampler.popoverVisibilityChanged(next.isVisible)
        if next.needsDetails, presence == .present, !sleeping {
            refreshHealthIfNeeded()
            refreshPowerDetailsIfNeeded()
        }
        if !needsRead {
            invalidateRead()
        }
    }

    func systemWillSleep() {
        sleeping = true
        sleepPrevention.setSessionActive(false)
        sampler.systemWillSleep()
        clearPower()
        invalidateRead()
    }

    func systemDidWake() {
        sleeping = false
        sleepPrevention.expireIfNeeded()
        sleepPrevention.updateSessionState(.current())
        clearPower()
        invalidateRead()
        sampler.systemDidWake()
        if !sampler.isActive {
            refresh()
        }
    }

    private func clearPower() {
        batteryPowerRead.cancel()
        adapterPowerRead.cancel()
        lastPowerDetailsRefresh = nil
        if power.state != .collecting {
            power = MetricSnapshot()
        }
        if adapterPower.state != .collecting {
            adapterPower = MetricSnapshot()
        }
    }

    private func refreshPowerDetailsIfNeeded() {
        guard demand.needsDetails, presence == .present, !sleeping else { return }
        let now = ContinuousClock.now
        if let lastPowerDetailsRefresh, lastPowerDetailsRefresh.duration(to: now) < .seconds(15) {
            return
        }
        lastPowerDetailsRefresh = now
        // Each source is optional and uses its own worker. Neither waits for
        // IOPowerSources' basic charge query to succeed before starting.
        batteryPowerRead.request { [weak self] reading in
            guard let self else { return }
            let next = MetricSnapshot(result: reading)
            if power != next {
                power = next
            }
        }
        adapterPowerRead.request { [weak self] watts in
            guard let self else { return }
            let next = MetricSnapshot(result: watts)
            if adapterPower != next {
                adapterPower = next
            }
        }
    }

    init() {
        sleepPrevention = BatterySleepPrevention(
            sessionState: .init(screenLocked: true, isActive: false),
            persistContinuous: { UserDefaults.standard.set($0, forKey: Self.preventSleepKey) },
        )
        // Subscribe before sampling so a lock during startup cannot be lost
        // between the snapshot and notification registration.
        observeSessionChanges()
        sleepPrevention.updateSessionState(.current())
        sleepPrevention.setEnabled(UserDefaults.standard.bool(forKey: Self.preventSleepKey))
        observePowerSourceChanges()
        // Discovery is asynchronous and independent of menu-bar visibility.
        refresh()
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
        refreshPowerDetailsIfNeeded()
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
            let previous = charge.value?.powerState
            charge.record(info, at: .now)
            if let previous, (previous == .batteryPower) != (info.powerState == .batteryPower), demand.needsDetails {
                clearPower()
            }
            if presence != .present {
                presence = .present
            }
            if demand.needsDetails {
                refreshHealthIfNeeded()
                refreshPowerDetailsIfNeeded()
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
                guard let self, !self.sleeping else { return }
                self.sleepPrevention.updateSessionState(.current())
            }
        }
        workspaceObservers.append(contentsOf: [resignObserver, activeObserver])
    }
}
