import Foundation

enum MetricState: Equatable, Sendable {
    case collecting
    case live
    case stale
    case unavailable
}

/// Last usable value and its presentation state. A failed read never invents
/// zero or updates the time of an older measurement.
struct MetricSnapshot<Value: Equatable>: Equatable {
    private(set) var value: Value?
    private(set) var sampledAt: ContinuousClock.Instant?
    private(set) var state: MetricState = .collecting

    var liveValue: Value? {
        state == .live ? value : nil
    }

    mutating func record(_ value: Value, at time: ContinuousClock.Instant) {
        self.value = value
        sampledAt = time
        state = .live
    }

    mutating func invalidate(_ emptyState: MetricState, at time: ContinuousClock.Instant, keepFor: Duration) {
        if let sampledAt, sampledAt.duration(to: time) <= keepFor {
            state = .stale
        } else {
            self = Self()
            state = emptyState
        }
    }
}

/// A store whose background work follows module visibility. Every
/// module store already exposes these two methods; the protocol lets
/// AppDelegate wire both visibility streams generically.
@MainActor
protocol VisibilityDriven: AnyObject {
    func statusItemVisibilityChanged(_ visible: Bool)
    func popoverVisibilityChanged(_ open: Bool)
}

extension BatteryStore: VisibilityDriven {}
extension DiskStore: VisibilityDriven {}
extension GPUStore: VisibilityDriven {}
extension WeatherStore: VisibilityDriven {}

/// Shared "sample only while visible" driver for the module stores.
///
/// The timer runs while the status item or popover needs data, unless
/// explicitly paused for system sleep. A store with multiple modules can
/// combine their demand before handing it to this controller.
///
/// Callbacks:
/// - `onStart`: once per inactive→active transition, before the timer
///   is created — immediate sample, history backfill, stale-data
///   refetch, whatever the store needs on wake.
/// - `onTick`: every `interval` while active.
/// - `onVisibilityEvent`: every visibility *change* while active (even
///   when the timer keeps running) — a catch-up hook for stores whose
///   timer is only a fallback, e.g. the event-driven battery store.
@MainActor
final class SamplingController {
    private let interval: TimeInterval
    private let tolerance: TimeInterval
    private let onStart: () -> Void
    private let onTick: () -> Void
    private let onVisibilityEvent: () -> Void

    private var timer: Timer?
    private var statusItemVisible = false
    private(set) var popoverOpen = false
    private var suspended = false

    init(
        interval: TimeInterval,
        tolerance: TimeInterval = 1,
        onStart: @escaping () -> Void = {},
        onTick: @escaping () -> Void,
        onVisibilityEvent: @escaping () -> Void = {},
    ) {
        self.interval = interval
        self.tolerance = tolerance
        self.onStart = onStart
        self.onTick = onTick
        self.onVisibilityEvent = onVisibilityEvent
    }

    var isActive: Bool {
        !suspended && (statusItemVisible || popoverOpen)
    }

    func statusItemVisibilityChanged(_ visible: Bool) {
        guard statusItemVisible != visible else { return }
        statusItemVisible = visible
        update()
    }

    func popoverVisibilityChanged(_ open: Bool) {
        guard popoverOpen != open else { return }
        popoverOpen = open
        update()
    }

    func systemWillSleep() {
        suspended = true
        stopTimer()
    }

    func systemDidWake() {
        // Start a full interval even if no willSleep notification arrived.
        stopTimer()
        suspended = false
        update()
    }

    deinit {
        timer?.invalidate()
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func update() {
        guard isActive else {
            stopTimer()
            return
        }
        onVisibilityEvent()
        // onStart fires only on the inactive→active transition: when
        // the timer is already running, an extra popover opening must
        // not trigger an out-of-band sample (a tiny diff window would
        // inflate rate readings into bogus spikes).
        guard timer == nil else { return }
        onStart()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            // This timer is installed only on the main run loop. Don't enqueue a
            // tick that can outlive the timer when a panel closes or the Mac sleeps.
            MainActor.assumeIsolated { self?.onTick() }
        }
        t.tolerance = tolerance
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}
