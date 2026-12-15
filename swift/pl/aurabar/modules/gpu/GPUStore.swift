import Foundation

struct GPUReadings {
    private(set) var history = StatsHistory<GPUInfo>()

    var info: GPUInfo? {
        history.latest
    }

    mutating func sample(_ info: GPUInfo?, at time: ContinuousClock.Instant) {
        guard let info else {
            self = Self()
            return
        }
        if let previous = history.latestTime,
           previous.duration(to: time) > StatsTrend.maximumGap || self.info?.name != info.name
        {
            history = StatsHistory()
        }
        history.append(info, at: time)
    }
}

/// GPU snapshots are fed by IOKit only while the item or popover is visible.
@MainActor
final class GPUStore: ObservableObject {
    @Published private(set) var readings = GPUReadings()

    private lazy var sampler = SamplingController(
        interval: StatsTrend.sampleInterval,
        onStart: { [weak self] in self?.restartSampling() },
        onTick: { [weak self] in self?.sample() },
    )

    func statusItemVisibilityChanged(_ visible: Bool) {
        sampler.statusItemVisibilityChanged(visible)
    }

    func popoverVisibilityChanged(_ open: Bool) {
        sampler.popoverVisibilityChanged(open)
    }

    private func restartSampling() {
        readings = GPUReadings()
        sample()
    }

    private func sample() {
        let info = GPUSampler.info()
        readings.sample(info, at: .now)
    }
}
