@testable import AuraBar
import Darwin
import Foundation
import IOKit.ps
import XCTest

final class BatterySleepPreventionTests: XCTestCase {
    @MainActor
    private final class Activities {
        final class Token: NSObject {
            let options: ProcessInfo.ActivityOptions

            init(_ options: ProcessInfo.ActivityOptions) {
                self.options = options
            }
        }

        var started: [Token] = []
        var ended: [Token] = []

        var active: [Token] {
            started.filter { token in !ended.contains { $0 === token } }
        }

        func makePrevention(
            locked: Bool = false,
            active: Bool = true,
        ) -> BatterySleepPrevention {
            BatterySleepPrevention(
                sessionState: .init(screenLocked: locked, isActive: active),
                beginActivity: { options, _ in
                    let token = Token(options)
                    self.started.append(token)
                    return token
                },
                endActivity: { token in
                    guard let token = token as? Token else {
                        XCTFail("unexpected activity token")
                        return
                    }
                    XCTAssertFalse(self.ended.contains { $0 === token }, "released twice")
                    self.ended.append(token)
                },
            )
        }
    }

    func testUnlockedEnableAcquiresIndependentSystemAndDisplayActivities() async {
        await MainActor.run {
            let activities = Activities()
            let prevention = activities.makePrevention()
            XCTAssertTrue(activities.active.isEmpty)

            prevention.setEnabled(true)
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated, .idleDisplaySleepDisabled])
            XCTAssertTrue(activities.active[0].options.contains(.idleSystemSleepDisabled))
            XCTAssertFalse(activities.active[0].options.contains(.idleDisplaySleepDisabled))
            XCTAssertFalse(activities.active[1].options.contains(.idleSystemSleepDisabled))
        }
    }

    func testLockReleasesOnlyDisplayAndUnlockRestoresIt() async {
        await MainActor.run {
            let activities = Activities()
            let prevention = activities.makePrevention()
            prevention.setEnabled(true)
            let system = activities.active[0]
            let display = activities.active[1]

            prevention.setScreenLocked(true)
            XCTAssertEqual(activities.active.count, 1)
            XCTAssertTrue(activities.active[0] === system)
            XCTAssertEqual(activities.ended.count, 1)
            XCTAssertTrue(activities.ended[0] === display)

            prevention.setScreenLocked(false)
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated, .idleDisplaySleepDisabled])
            XCTAssertTrue(activities.active[0] === system)
            XCTAssertEqual(activities.started.count, 3)
            XCTAssertEqual(activities.ended.count, 1)
        }
    }

    func testStartingLockedDoesNotAcquireDisplayActivity() async {
        await MainActor.run {
            let activities = Activities()
            let prevention = activities.makePrevention(locked: true)
            prevention.setEnabled(true)
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated])

            prevention.setScreenLocked(false)
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated, .idleDisplaySleepDisabled])
        }
    }

    func testInactiveSessionNeverKeepsDisplayAwakeEvenAfterUnlock() async {
        await MainActor.run {
            let activities = Activities()
            let prevention = activities.makePrevention()
            prevention.setEnabled(true)
            let system = activities.active[0]

            let display = activities.active[1]
            prevention.setSessionActive(false)
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated])
            XCTAssertEqual(activities.ended.count, 1)
            XCTAssertTrue(activities.ended[0] === display)

            prevention.setScreenLocked(true)
            prevention.setScreenLocked(false)
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated])
            XCTAssertTrue(activities.active[0] === system)

            // Switching back to a locked session must not relight it.
            prevention.updateSessionState(.init(screenLocked: true, isActive: true))
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated])
            prevention.setScreenLocked(false)
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated, .idleDisplaySleepDisabled])
            XCTAssertTrue(activities.active[0] === system)
        }
    }

    func testStartingInactiveOnlyPreventsSystemSleep() async {
        await MainActor.run {
            let activities = Activities()
            let prevention = activities.makePrevention(active: false)
            prevention.setEnabled(true)
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated])

            prevention.updateSessionState(.init(screenLocked: false, isActive: true))
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated, .idleDisplaySleepDisabled])
        }
    }

    func testDisableReleasesBothAndSessionChangesCannotReenable() async {
        await MainActor.run {
            let activities = Activities()
            let prevention = activities.makePrevention()
            prevention.setEnabled(true)
            prevention.setEnabled(false)
            XCTAssertTrue(activities.active.isEmpty)
            XCTAssertEqual(activities.ended.count, 2)

            prevention.setScreenLocked(true)
            prevention.setScreenLocked(false)
            prevention.setSessionActive(true)
            prevention.updateSessionState(.init(screenLocked: false, isActive: true))
            XCTAssertTrue(activities.active.isEmpty)
            XCTAssertEqual(activities.started.count, 2)
        }
    }

    func testDisableWhileLockedAndReenableKeepsOnlySystemAwake() async {
        await MainActor.run {
            let activities = Activities()
            let prevention = activities.makePrevention()
            prevention.setEnabled(true)
            prevention.setScreenLocked(true)
            prevention.setEnabled(false)
            XCTAssertTrue(activities.active.isEmpty)

            prevention.setEnabled(true)
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated])
            prevention.setScreenLocked(false)
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated, .idleDisplaySleepDisabled])
        }
    }

    func testRepeatedNotificationsAndToggleAreIdempotent() async {
        await MainActor.run {
            let activities = Activities()
            let prevention = activities.makePrevention()
            prevention.setEnabled(true)
            prevention.setEnabled(true)
            prevention.setScreenLocked(false)
            prevention.setSessionActive(true)
            XCTAssertEqual(activities.started.count, 2)

            prevention.setScreenLocked(true)
            prevention.setScreenLocked(true)
            XCTAssertEqual(activities.ended.count, 1)
            prevention.setScreenLocked(false)
            prevention.setScreenLocked(false)
            XCTAssertEqual(activities.started.count, 3)

            prevention.setEnabled(false)
            prevention.setEnabled(false)
            XCTAssertTrue(activities.active.isEmpty)
            XCTAssertEqual(activities.ended.count, 3)
        }
    }

    func testWakeResamplesLockedStateWithoutDroppingSystemActivity() async {
        await MainActor.run {
            let activities = Activities()
            let prevention = activities.makePrevention()
            prevention.setEnabled(true)
            let system = activities.active[0]

            prevention.updateSessionState(.init(screenLocked: true, isActive: true))
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated])
            XCTAssertTrue(activities.active[0] === system)

            prevention.updateSessionState(.init(screenLocked: false, isActive: true))
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated, .idleDisplaySleepDisabled])
            XCTAssertTrue(activities.active[0] === system)
        }
    }

    func testDeinitReleasesActivitiesUnlockedAndLocked() async {
        await MainActor.run {
            for locked in [false, true] {
                let activities = Activities()
                var prevention: BatterySleepPrevention? = activities.makePrevention(locked: locked)
                prevention?.setEnabled(true)
                XCTAssertEqual(activities.active.count, locked ? 1 : 2)

                prevention = nil
                XCTAssertTrue(activities.active.isEmpty)
                XCTAssertEqual(activities.ended.count, locked ? 1 : 2)
            }
        }
    }
}

final class SystemSamplerTests: XCTestCase {
    func testSystemCPUUsesTickWeightedCoreUsage() throws {
        let previous: [SystemSampler.CPUTicks] = [.init(), .init()]
        let current: [SystemSampler.CPUTicks] = [.init(user: 2, system: 3, idle: 4, nice: 1), .init(idle: 20)]

        let usage = try XCTUnwrap(SystemSampler.cpuUsage(from: previous, to: current))
        XCTAssertEqual(usage.overall, 0.2, accuracy: 1e-9)
        XCTAssertEqual(usage.perCore, [0.6, 0])
    }

    func testSystemCPUHandlesCounterWrapAndSignBit() throws {
        let previous: [SystemSampler.CPUTicks] = [.init(user: .max - 2, idle: UInt32(Int32.max) - 2)]
        let current: [SystemSampler.CPUTicks] = [.init(user: 2, idle: UInt32(Int32.max) + 3)]

        let usage = try XCTUnwrap(SystemSampler.cpuUsage(from: previous, to: current))
        XCTAssertEqual(usage.overall, 0.5, accuracy: 1e-9)
    }

    func testSystemCPURejectsMissingOrDiscontinuousCounters() {
        let previous: [SystemSampler.CPUTicks] = [.init(user: 100, idle: 200)]
        XCTAssertNil(SystemSampler.cpuUsage(from: previous, to: []))
        XCTAssertNil(SystemSampler.cpuUsage(from: previous, to: previous))
        XCTAssertNil(SystemSampler.cpuUsage(from: previous, to: [.init(user: 1, idle: 210)]))
    }

    func testProcessCPUMeasuresMachTicksAgainstTheSameClock() {
        let previous = SystemSampler.ProcessCPUTime(ticks: 12000, sampledAt: 60000, startedAt: 1)
        let singleCore = SystemSampler.ProcessCPUTime(ticks: 36000, sampledAt: 84000, startedAt: 1)
        let twoCores = SystemSampler.ProcessCPUTime(ticks: 60000, sampledAt: 84000, startedAt: 1)

        XCTAssertEqual(singleCore.percent(since: previous), 100)
        XCTAssertEqual(twoCores.percent(since: previous), 200)
    }

    func testProcessCPUIgnoresReusedPIDAndInvalidDeltas() {
        let previous = SystemSampler.ProcessCPUTime(ticks: 12000, sampledAt: 60000, startedAt: 1)
        let reusedPID = SystemSampler.ProcessCPUTime(ticks: 36000, sampledAt: 84000, startedAt: 2)
        let reset = SystemSampler.ProcessCPUTime(ticks: 1, sampledAt: 84000, startedAt: 1)
        let sameTime = SystemSampler.ProcessCPUTime(ticks: 36000, sampledAt: 60000, startedAt: 1)

        XCTAssertNil(reusedPID.percent(since: previous))
        XCTAssertNil(reset.percent(since: previous))
        XCTAssertNil(sameTime.percent(since: previous))

        let idle = SystemSampler.ProcessCPUTime(ticks: 12000, sampledAt: 84000, startedAt: 1)
        XCTAssertEqual(idle.percent(since: previous), 0)
    }

    func testProcessSamplerReadsFootprintAndIdentityForSelf() throws {
        let current = try XCTUnwrap(SystemSampler.processInfos().first { $0.pid == getpid() })
        XCTAssertGreaterThan(current.memory, 0)
        XCTAssertGreaterThan(current.cpu.startedAt, 0)
        XCTAssertGreaterThan(current.cpu.sampledAt, current.cpu.startedAt)
    }

    func testMemoryPressureUsesKernelEventValuesAndRejectsUnknownLevels() {
        XCTAssertEqual(SystemSampler.MemoryPressure(rawValue: 1), .normal)
        XCTAssertEqual(SystemSampler.MemoryPressure(rawValue: 2), .warning)
        XCTAssertEqual(SystemSampler.MemoryPressure(rawValue: 4), .critical)
        for unknown: UInt32 in [0, 3, 5, 8] {
            XCTAssertNil(SystemSampler.MemoryPressure(rawValue: unknown))
        }
    }

    func testCPUTrendUsesARealTimeWindowWithoutBackfill() throws {
        var readings = CPUReadings()
        let start = ContinuousClock.now
        XCTAssertNil(readings.usage)
        XCTAssertNil(readings.peak)
        XCTAssertTrue(readings.trend.isEmpty)

        readings.append(overall: 0.8, perCore: [0.8], at: start)
        XCTAssertEqual(readings.trend, [.init(position: 1, value: 0.8)])
        readings.append(overall: 0.3, perCore: [0.2, 0.4], at: start + .seconds(3))
        XCTAssertEqual(try XCTUnwrap(readings.trend.first).position, 0.975, accuracy: 1e-9)
        XCTAssertEqual(readings.trend.last?.position, 1)
        XCTAssertEqual(readings.peak, 0.8)
        XCTAssertEqual(readings.usage, 0.3)
        XCTAssertEqual(readings.perCore, [0.2, 0.4])

        readings.append(overall: 0.4, perCore: [0.4], at: start + StatsTrend.window)
        XCTAssertEqual(readings.trend.first?.position, 0)
        readings.append(overall: 0.5, perCore: [0.5], at: start + StatsTrend.window + .seconds(1))
        XCTAssertEqual(readings.trend.map(\.value), [0.3, 0.4, 0.5])
        XCTAssertEqual(readings.peak, 0.5)
    }

    func testTransferTrendUsesMeasuredIntervalsAndSharedScale() throws {
        let start = ContinuousClock.now
        var transfer = TransferReadings()
        transfer.sample(.init(incoming: 100, outgoing: 200), at: start)
        XCTAssertNil(transfer.rates)
        XCTAssertTrue(transfer.history.trend(\.incoming).isEmpty)

        transfer.sample(.init(incoming: 3100, outgoing: 200), at: start + .milliseconds(250))
        XCTAssertNil(transfer.rates)
        transfer.sample(.init(incoming: 6100, outgoing: 200), at: start + .seconds(2))
        XCTAssertEqual(transfer.rates, .init(incoming: 3000, outgoing: 0))
        XCTAssertEqual(transfer.history.trend(\.incoming), [.init(position: 1, value: 3000)])
        XCTAssertEqual(transfer.maxY, 4096)

        transfer.sample(.init(incoming: 6100, outgoing: 18200), at: start + .seconds(5))
        XCTAssertEqual(transfer.rates, .init(incoming: 1800, outgoing: 2400))
        let down = transfer.history.trend(\.incoming)
        let up = transfer.history.trend(\.outgoing)
        XCTAssertEqual(down.map(\.position), up.map(\.position))
        XCTAssertEqual(try XCTUnwrap(up.first).position, 0.975, accuracy: 1e-9)
        XCTAssertEqual(transfer.maxY, 4096)
    }

    func testNetworkCountersUse64BitValuesAndSkipLoopback() {
        func message(index: UInt16, flags: Int32 = 0, received: UInt64, sent: UInt64) -> Data {
            var header = if_msghdr2()
            header.ifm_msglen = UInt16(MemoryLayout<if_msghdr2>.size)
            header.ifm_version = UInt8(RTM_VERSION)
            header.ifm_type = UInt8(RTM_IFINFO2)
            header.ifm_flags = flags
            header.ifm_index = index
            header.ifm_data.ifi_ibytes = received
            header.ifm_data.ifi_obytes = sent
            return withUnsafeBytes(of: header) { Data($0) }
        }

        let over4GiB: UInt64 = 5 * 1024 * 1024 * 1024
        let bytes = message(index: 4, received: over4GiB, sent: 400)
            + message(index: 1, flags: IFF_LOOPBACK, received: 100, sent: 200)
            + message(index: 9, received: 80, sent: 20)
        let counters = bytes.withUnsafeBytes { SystemSampler.networkCounters(in: $0) }
        XCTAssertEqual(counters, .init(incoming: over4GiB + 80, outgoing: 420, sourceIDs: [4, 9]))
        let truncated = Data(bytes.dropLast())
        XCTAssertNil(truncated.withUnsafeBytes { SystemSampler.networkCounters(in: $0) })
    }

    func testTransferDoesNotTreatNewInterfaceCountersAsCurrentTraffic() {
        let start = ContinuousClock.now
        var transfer = TransferReadings()
        transfer.sample(.init(incoming: 0, outgoing: 0, sourceIDs: [4]), at: start)
        transfer.sample(.init(incoming: 20, outgoing: 10, sourceIDs: [4]), at: start + .seconds(2))
        XCTAssertEqual(transfer.rates, .init(incoming: 10, outgoing: 5))
        let newSources = TransferCounters(incoming: 1_000_000, outgoing: 100, sourceIDs: [4, 9])
        transfer.sample(newSources, at: start + .seconds(4))
        XCTAssertEqual(transfer.counters, newSources)
        XCTAssertNil(transfer.rates)
        XCTAssertTrue(transfer.history.trend(\.incoming).isEmpty)
    }

    func testTransferScaleKeepsItsRangeUntilTheBurstLeavesTheWindow() {
        let start = ContinuousClock.now
        var transfer = TransferReadings()
        transfer.sample(.init(incoming: 0, outgoing: 0), at: start)
        let afterBurst = TransferCounters(incoming: 0, outgoing: 262_144)
        for sample in 1 ... 61 {
            transfer.sample(afterBurst, at: start + .seconds(sample * 2))
        }
        XCTAssertEqual(transfer.history.peak(\.outgoing), 131_072)
        XCTAssertEqual(transfer.maxY, 131_072)
        for sample in 62 ... 67 {
            transfer.sample(afterBurst, at: start + .seconds(sample * 2))
        }
        XCTAssertLessThan(transfer.maxY, 131_072)
        XCTAssertGreaterThanOrEqual(transfer.maxY, transfer.history.peak(\.outgoing) ?? 0)
    }

    func testTransferRestartsAfterResetLongGapOrMissingCounters() {
        let start = ContinuousClock.now
        var transfer = TransferReadings()
        transfer.sample(.init(incoming: 100, outgoing: 10), at: start)
        transfer.sample(.init(incoming: 180, outgoing: 12), at: start + .seconds(2))
        XCTAssertEqual(transfer.rates, .init(incoming: 40, outgoing: 1))

        transfer.sample(.init(incoming: 1, outgoing: 99), at: start + .seconds(4))
        XCTAssertFalse(transfer.isUnavailable)
        XCTAssertNil(transfer.rates)
        transfer.sample(.init(incoming: 1, outgoing: 99), at: start + .seconds(6))
        XCTAssertEqual(transfer.rates, .init(incoming: 0, outgoing: 0))

        transfer.sample(.init(incoming: 1000, outgoing: 1000), at: start + .seconds(25))
        XCTAssertNil(transfer.rates)
        XCTAssertTrue(transfer.history.trend(\.outgoing).isEmpty)
        transfer.sample(nil, at: start + .seconds(27))
        XCTAssertTrue(transfer.isUnavailable)
        transfer.sample(.init(incoming: 1100, outgoing: 1200), at: start + .seconds(29))
        XCTAssertFalse(transfer.isUnavailable)
        XCTAssertNil(transfer.rates)
    }

    func testGPUHistoryDoesNotInventValuesOrJoinAcrossDeviceChanges() {
        let start = ContinuousClock.now
        let primary = GPUInfo(name: "GPU A", utilization: 0.8, memoryUsed: 4096)
        let secondary = GPUInfo(name: "GPU B", utilization: 0.2, memoryUsed: nil)
        var readings = GPUReadings()
        readings.sample(primary, at: start)
        XCTAssertEqual(readings.history.trend(\.utilization), [.init(position: 1, value: 0.8)])
        readings.sample(secondary, at: start + .seconds(2))
        XCTAssertEqual(readings.history.peak(\.utilization), 0.2)
        XCTAssertNil(readings.info?.memoryUsed)
        readings.sample(nil, at: start + .seconds(4))
        XCTAssertNil(readings.info)
        XCTAssertTrue(readings.history.trend(\.utilization).isEmpty)
        readings.sample(primary, at: start + .seconds(6))
        readings.sample(.init(name: "GPU A", utilization: 0.1), at: start + .seconds(24))
        XCTAssertEqual(readings.history.trend(\.utilization), [.init(position: 1, value: 0.1)])
    }

    func testBatteryReadsSystemTimeToFullAndEmpty() throws {
        var source: [String: Any] = [
            kIOPSTypeKey: kIOPSInternalBatteryType,
            kIOPSCurrentCapacityKey: 64,
            kIOPSMaxCapacityKey: 100,
            kIOPSPowerSourceStateKey: kIOPSACPowerValue,
            kIOPSIsChargingKey: true,
            kIOPSTimeToFullChargeKey: 41,
            kIOPSTimeToEmptyKey: 180,
        ]
        let charging = try XCTUnwrap(BatterySampler.powerSource(source))
        XCTAssertEqual(charging.percentage, 64)
        XCTAssertEqual(charging.powerState, .charging)
        XCTAssertEqual(charging.timeRemaining, 41)

        source[kIOPSIsChargingKey] = false
        let pluggedIn = try XCTUnwrap(BatterySampler.powerSource(source))
        XCTAssertEqual(pluggedIn.powerState, .externalPower)
        XCTAssertNil(pluggedIn.timeRemaining)
        source[kIOPSIsChargedKey] = true
        XCTAssertEqual(BatterySampler.powerSource(source)?.powerState, .charged)

        source[kIOPSPowerSourceStateKey] = kIOPSBatteryPowerValue
        let onBattery = try XCTUnwrap(BatterySampler.powerSource(source))
        XCTAssertEqual(onBattery.powerState, .batteryPower)
        XCTAssertEqual(onBattery.timeRemaining, 180)
        source[kIOPSTimeToEmptyKey] = -1
        XCTAssertNil(BatterySampler.powerSource(source)?.timeRemaining)
        source[kIOPSTimeToEmptyKey] = 0
        XCTAssertEqual(BatterySampler.powerSource(source)?.timeRemaining, 0)
        source[kIOPSMaxCapacityKey] = 0
        XCTAssertNil(BatterySampler.powerSource(source))
    }

    func testTransferAndStorageReadoutsUseExplicitUnits() {
        XCTAssertEqual(Formatters.rate(0, expanded: true), "0 B/s")
        XCTAssertEqual(Formatters.rate(1536, expanded: true), "1.5 KB/s")
        XCTAssertEqual(Formatters.rateAmount(1536).number, "1.5")
        XCTAssertEqual(Formatters.rateAmount(1536).unit, "KB/s")
        XCTAssertEqual(Formatters.storageAmount(256_000_000_000).number, "256")
        XCTAssertEqual(Formatters.storageAmount(256_000_000_000).unit, "GB")
    }

    func testProcessRankingDistinguishesBaselineIdleAndUnavailable() {
        let first = processInfo(pid: 1, startedAt: 1, sampledAt: 200, ticks: 10, memory: 123)
        let baseline = ProcessRankings(infos: [first], since: [:])
        XCTAssertEqual(baseline.cpu, .sampling)
        guard case let .ready(memoryRows) = baseline.memory else { return XCTFail("Expected immediate memory reading") }
        XCTAssertEqual(memoryRows.first?.memory, 123)

        let idle = processInfo(pid: 1, startedAt: 1, sampledAt: 300, ticks: 10, memory: 123)
        XCTAssertEqual(ProcessRankings(infos: [idle], since: baseline.baseline).cpu, .ready([]))
        let reused = processInfo(pid: 1, startedAt: 2, sampledAt: 300, ticks: 300, memory: 123)
        XCTAssertEqual(ProcessRankings(infos: [reused], since: baseline.baseline).cpu, .sampling)

        let failed = ProcessRankings(infos: [], since: baseline.baseline)
        XCTAssertEqual(failed.cpu, .unavailable)
        XCTAssertEqual(failed.memory, .unavailable)
        XCTAssertTrue(failed.baseline.isEmpty)
    }

    func testProcessRankingCapsTheListAndUsesStableTieBreakers() {
        let previous = (1 ... 12).map { processInfo(pid: Int32($0), startedAt: 1, sampledAt: 200, ticks: 0, memory: 1) }
        let current = (1 ... 12).reversed().map {
            processInfo(pid: Int32($0), startedAt: 1, sampledAt: 300, ticks: 200, memory: $0 == 12 ? 2 : 1)
        }
        let rankings = ProcessRankings(infos: current, since: ProcessRankings(infos: previous, since: [:]).baseline)
        guard case let .ready(cpu) = rankings.cpu, case let .ready(memory) = rankings.memory
        else { return XCTFail("Expected process rankings") }
        XCTAssertEqual(cpu.map(\.id.pid), Array(1 ... 10).map(Int32.init))
        XCTAssertEqual(cpu.first?.cpuPercent, 200)
        XCTAssertEqual(memory.map(\.id.pid), [12] + Array(1 ... 9).map(Int32.init))
    }

    func testMemoryReadoutsKeepUnitsAndFractionalCapacity() {
        let gib: UInt64 = 1024 * 1024 * 1024
        XCTAssertEqual(Formatters.usagePair(16 * gib, 24 * gib), "16.0 / 24 GB")
        XCTAssertEqual(Formatters.usagePair(512 * gib, 1536 * gib), "0.5 / 1.5 TB")
        XCTAssertEqual(Formatters.bytes(0, expanded: true), "0 B")
        XCTAssertEqual(Formatters.bytes(1536, expanded: true), "1.5 KB")
        XCTAssertEqual(Formatters.bytes(1536), "1.5K")
        XCTAssertEqual(Formatters.percent(0.04), "<0.1%")
    }

    private func processInfo(
        pid: Int32,
        startedAt: UInt64,
        sampledAt: UInt64,
        ticks: UInt64,
        memory: UInt64,
    ) -> SystemSampler.ProcessInfo {
        .init(pid: pid, name: "test", cpu: .init(ticks: ticks, sampledAt: sampledAt, startedAt: startedAt), memory: memory)
    }

    func testMemoryChargesPhysicalCompressionAndExcludesCache() throws {
        let pageSize: UInt64 = 16384
        var stats = vm_statistics64()
        stats.internal_page_count = 600
        stats.purgeable_count = 100
        stats.wire_count = 200
        stats.compressor_page_count = 100
        stats.total_uncompressed_pages_in_compressor = 900
        stats.external_page_count = 180

        let memory = try XCTUnwrap(SystemSampler.MemoryBreakdown(stats: stats, pageSize: pageSize, total: 1000 * pageSize))
        XCTAssertEqual(memory.app, 500 * pageSize)
        XCTAssertEqual(memory.wired, 200 * pageSize)
        XCTAssertEqual(memory.compressed, 100 * pageSize)
        XCTAssertEqual(memory.used, 800 * pageSize)
        XCTAssertEqual(memory.fraction, 0.8, accuracy: 1e-9)

        stats.external_page_count = 0
        let withoutCache = try XCTUnwrap(
            SystemSampler.MemoryBreakdown(stats: stats, pageSize: pageSize, total: memory.total),
        )
        XCTAssertEqual(withoutCache.used, memory.used)
    }

    func testMemoryRejectsInconsistentPageCountsAndInvalidTotals() {
        let pageSize: UInt64 = 16384
        var stats = vm_statistics64()
        stats.internal_page_count = 100
        stats.purgeable_count = 101
        XCTAssertNil(SystemSampler.MemoryBreakdown(stats: stats, pageSize: pageSize, total: 200 * pageSize))

        stats.purgeable_count = 0
        XCTAssertNil(SystemSampler.MemoryBreakdown(stats: stats, pageSize: pageSize, total: 99 * pageSize))
        XCTAssertNil(SystemSampler.MemoryBreakdown(stats: stats, pageSize: pageSize, total: 0))
        XCTAssertNil(SystemSampler.MemoryBreakdown(stats: stats, pageSize: 0, total: 200 * pageSize))
    }
}
