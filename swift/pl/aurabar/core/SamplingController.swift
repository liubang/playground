import Foundation
import os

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

    init() {}

    init(result: Value?, at time: ContinuousClock.Instant = .now) {
        if let result {
            record(result, at: time)
        } else {
            state = .unavailable
        }
    }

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

/// A shared one-slot worker for optional, synchronous system reads. A timeout
/// revokes publication, not the actual call. If it is still blocked on reopen,
/// the card can report unavailable without starting another worker.
@MainActor
final class BoundedDetailRead<Value: Sendable> {
    private let queue: DispatchQueue
    private let timeout: Duration
    private let read: @Sendable (_ shouldContinue: @Sendable () -> Bool) -> Value?
    private var cancellation: OSAllocatedUnfairLock<Bool>?
    private var pending: ((Value?) -> Void)?
    private var publication: ((Value?) -> Void)?
    private var timeoutTask: Task<Void, Never>?

    init(label: String, timeout: Duration, read: @escaping @Sendable (_ shouldContinue: @Sendable () -> Bool) -> Value?) {
        queue = DispatchQueue(label: label, qos: .utility)
        self.timeout = timeout
        self.read = read
    }

    deinit {
        cancellation?.withLock { $0 = true }
        timeoutTask?.cancel()
    }

    func request(publish: @escaping (Value?) -> Void) {
        pending = publish
        if cancellation != nil, publication == nil {
            publish(nil)
        }
        pump()
    }

    /// The owner invalidates obsolete context (e.g. a changed route) before requesting again.
    func cancel() {
        pending = nil
        publication = nil
        cancellation?.withLock { $0 = true }
        timeoutTask?.cancel()
        timeoutTask = nil
    }

    private func pump() {
        guard cancellation == nil, let pending else { return }
        self.pending = nil
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        cancellation = cancelled
        publication = pending
        let deadline = ContinuousClock.now + timeout
        timeoutTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            cancelled.withLock { $0 = true }
            self?.publishOnce(nil)
        }
        queue.async { [read, weak self] in
            let shouldContinue: @Sendable () -> Bool = { ContinuousClock.now < deadline && !cancelled.withLock { $0 } }
            let value = shouldContinue() ? read(shouldContinue) : nil
            Task { @MainActor [weak self] in
                self?.finish(value, deadline: deadline)
            }
        }
    }

    private func finish(_ value: Value?, deadline: ContinuousClock.Instant) {
        publishOnce(ContinuousClock.now < deadline ? value : nil)
        cancellation = nil
        pump()
    }

    private func publishOnce(_ value: Value?) {
        timeoutTask?.cancel()
        timeoutTask = nil
        let publish = publication
        publication = nil
        publish?(value)
    }
}

/// The overview requests basic readings but never starts detail-only work
/// such as the process rankings, public IP lookup or battery health query.
enum PanelDemand: Equatable {
    case none, summary, detail

    var isVisible: Bool {
        self != .none
    }

    var needsDetails: Bool {
        self == .detail
    }
}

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
/// - `onTick`: every `interval` while active. `firstTickDelay` can align
///   the first tick with an existing cached reading's refresh deadline.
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
    private let firstTickDelay: () -> TimeInterval?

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
        firstTickDelay: @escaping () -> TimeInterval? = { nil },
    ) {
        self.interval = interval
        self.tolerance = tolerance
        self.onStart = onStart
        self.onTick = onTick
        self.onVisibilityEvent = onVisibilityEvent
        self.firstTickDelay = firstTickDelay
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
        if let delay = firstTickDelay() {
            t.fireDate = Date(timeIntervalSinceNow: delay)
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}
