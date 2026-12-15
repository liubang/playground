@testable import AuraBar
import Darwin
import Foundation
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
