import Foundation

/// Disk throughput and boot volume capacity, sampled only when visible.
@MainActor
final class DiskStore: ObservableObject {
    @Published private(set) var transfer = TransferReadings()
    @Published private(set) var volume: DiskSampler.VolumeInfo?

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
        transfer = TransferReadings()
        sample()
    }

    private func sample() {
        let next = DiskSampler.bootVolume()
        if volume != next {
            volume = next
        }
        let counters = DiskSampler.bytes().map { TransferCounters(incoming: $0.read, outgoing: $0.write) }
        transfer.sample(counters, at: .now)
    }
}
