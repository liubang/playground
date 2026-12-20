import AppKit
@testable import AuraBar
import Combine
import Darwin
import Foundation
import IOKit.ps
import Metal
import os
import SwiftUI
import SystemConfiguration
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
            persist: @escaping (Bool) -> Void = { _ in },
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
                persistContinuous: persist,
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

    func testTimedSystemOnlyCountsDownAndReleasesWithoutPersisting() async {
        await MainActor.run {
            let activities = Activities()
            var persisted: [Bool] = []
            let prevention = activities.makePrevention(persist: { persisted.append($0) })
            let now = ContinuousClock.now
            prevention.startTimed(.halfHour, keepDisplayAwake: false, at: now)
            guard case let .timed(session) = prevention.mode else { return XCTFail("Expected a timed session") }
            XCTAssertEqual(session.remainingSeconds(at: now), 1800)
            XCTAssertEqual(session.remainingSeconds(at: session.deadline - .milliseconds(100)), 1)
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated])
            prevention.setScreenLocked(true)
            prevention.setScreenLocked(false)
            XCTAssertEqual(activities.started.count, 1)
            prevention.expireIfNeeded(at: now + .seconds(1799))
            XCTAssertEqual(prevention.mode, .timed(session))
            prevention.expireIfNeeded(at: now + .seconds(1800))
            XCTAssertEqual(prevention.mode, .off)
            XCTAssertTrue(activities.active.isEmpty)
            XCTAssertTrue(persisted.isEmpty)
        }
    }

    func testReplacingTimedModeKeepsAssertionUntilNewDeadlineOrCancellation() async {
        await MainActor.run {
            let activities = Activities()
            let prevention = activities.makePrevention()
            let now = ContinuousClock.now
            prevention.startTimed(.halfHour, keepDisplayAwake: false, at: now)
            let system = activities.active.first
            prevention.startTimed(.hour, keepDisplayAwake: true, at: now + .seconds(600))
            prevention.expireIfNeeded(at: now + .seconds(1800))
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated, .idleDisplaySleepDisabled])
            XCTAssertTrue(activities.active.first === system)
            prevention.setScreenLocked(true)
            XCTAssertEqual(activities.active.map(\.options), [.userInitiated])
            prevention.setEnabled(false)
            prevention.setScreenLocked(false)
            XCTAssertTrue(activities.active.isEmpty)
        }
    }

    func testTimedModeCannotReplacePersistedContinuousModeAndQuitPreservesIt() async {
        await MainActor.run {
            let activities = Activities()
            var persisted: [Bool] = []
            let prevention = activities.makePrevention(persist: { persisted.append($0) })
            prevention.setEnabled(true)
            prevention.startTimed(.halfHour, keepDisplayAwake: false)
            XCTAssertEqual(prevention.mode, .continuous)
            XCTAssertEqual(activities.active.count, 2)
            prevention.setEnabled(false)
            prevention.setEnabled(true)
            prevention.stopForTermination()
            XCTAssertEqual(persisted, [true, false, true])
            XCTAssertEqual(prevention.mode, .off)
            XCTAssertTrue(activities.active.isEmpty)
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

final class DetailReadTests: XCTestCase {
    @MainActor
    func testSlowReadTimesOutWithoutBlockingAnotherSourceOrStartingASecondWorker() async {
        let started = XCTestExpectation(description: "slow worker started")
        let expired = XCTestExpectation(description: "slow read expired")
        let independent = XCTestExpectation(description: "other source published")
        let recovered = XCTestExpectation(description: "latest request completed")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let count = OSAllocatedUnfairLock(initialState: 0)
        let slow = BoundedDetailRead<Int>(label: "test.slow", timeout: .seconds(1)) { shouldContinue in
            let invocation = count.withLock { value in
                value += 1
                return value
            }
            if invocation == 1 {
                started.fulfill()
                _ = release.wait(timeout: .now() + 10)
                XCTAssertFalse(shouldContinue())
            }
            return invocation
        }
        let fast = BoundedDetailRead<Int>(label: "test.fast", timeout: .seconds(4)) { _ in 42 }
        slow.request { value in
            XCTAssertNil(value)
            expired.fulfill()
        }
        fast.request { value in
            XCTAssertEqual(value, 42)
            independent.fulfill()
        }
        let initial = await XCTWaiter.fulfillment(of: [started, independent, expired], timeout: 5)
        guard initial == .completed else { return XCTFail("An independent source or the slow timeout did not publish") }

        var unavailable = false
        slow.request { value in
            if let value {
                XCTAssertEqual(value, 2)
                recovered.fulfill()
            } else {
                unavailable = true
            }
        }
        XCTAssertTrue(unavailable)
        XCTAssertEqual(count.withLock { $0 }, 1)
        release.signal()
        let result = await XCTWaiter.fulfillment(of: [recovered], timeout: 5)
        XCTAssertEqual(result, .completed)
    }

    @MainActor
    func testCancelledRequestDoesNotPublishIntoReopenedDetail() async {
        let started = XCTestExpectation(description: "old detail entered its read")
        let recovered = XCTestExpectation(description: "reopened detail received its own data")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let count = OSAllocatedUnfairLock(initialState: 0)
        let reader = BoundedDetailRead<Int>(label: "test.cancel", timeout: .seconds(5)) { shouldContinue in
            let invocation = count.withLock { value in
                value += 1
                return value
            }
            if invocation == 1 {
                started.fulfill()
                _ = release.wait(timeout: .now() + 10)
                XCTAssertFalse(shouldContinue())
            }
            return invocation
        }
        reader.request { _ in XCTFail("A cancelled detail read must not publish") }
        let entered = await XCTWaiter.fulfillment(of: [started], timeout: 3)
        guard entered == .completed else { return XCTFail("Detail reader did not start") }
        reader.cancel()
        reader.request { value in
            guard let value else { return } // The old worker still owns the slot.
            XCTAssertEqual(value, 2)
            recovered.fulfill()
        }
        release.signal()
        let result = await XCTWaiter.fulfillment(of: [recovered], timeout: 5)
        XCTAssertEqual(result, .completed)
    }
}

final class AudioOutputStoreTests: XCTestCase {
    private actor Backend: AudioOutputBackend {
        static let first = AudioOutputDevice(id: .init(object: 1, uid: "first"), name: "First")
        static let second = AudioOutputDevice(id: .init(object: 2, uid: "second"), name: "Second")
        let started = XCTestExpectation(description: "selection reached the backend")
        private var preflight: CheckedContinuation<Void, Never>?
        private var preflightReleased = false
        private var demand: AudioOutputDemand?
        private var current = first
        private var volume = 0.5
        private(set) var selected: AudioOutputDevice.ID?

        func select(_ id: AudioOutputDevice.ID, permit: AudioOutputSelectionPermit) async -> AudioOutputIssue? {
            if !preflightReleased {
                await withCheckedContinuation { continuation in
                    preflight = continuation
                    started.fulfill()
                }
            }
            if permit.tryCommit() {
                selected = id
            }
            return nil
        }

        func finishPreflight() {
            preflightReleased = true
            preflight?.resume()
            preflight = nil
        }

        func confirmSelection() {
            if selected == Self.second.id {
                current = Self.second
                demand?.notify(topologyChanged: true, routeChanged: true)
            }
        }

        func update(demand: AudioOutputDemand, command: AudioOutputCommand?) async -> AudioOutputUpdate {
            self.demand = demand
            if case .volume? = command {
                volume = 0.55
            }
            let target = AudioOutputControlTarget(device: current.id, dataSource: .unsupported, activationID: demand.id, revision: demand.routeRevision)
            return .init(snapshot: .init(
                devices: [Self.first, Self.second], current: current, controlTarget: target, routeRevision: demand.routeRevision,
                canSwitch: true, volume: volume, muted: false, liveUpdates: true,
            ), writeIssue: nil)
        }

        func stop() async {
            demand = nil
        }
    }

    @MainActor
    private func waitForSnapshot(_ store: AudioOutputStore, matching predicate: @escaping (AudioOutputSnapshot) -> Bool) async -> Bool {
        let found = XCTestExpectation(description: "audio snapshot arrived")
        let subscription = store.$phase.compactMap { phase -> AudioOutputSnapshot? in
            guard case let .ready(snapshot) = phase, predicate(snapshot) else { return nil }
            return snapshot
        }.first().sink { _ in found.fulfill() }
        defer { subscription.cancel() }
        let result = await XCTWaiter.fulfillment(of: [found], timeout: 4)
        return result == .completed
    }

    @MainActor
    func testClosingKeepsTheSelectionAndReopeningWaitsForConfirmation() async {
        let backend = Backend()
        let store = AudioOutputStore(backend: backend, confirmationTimeout: .seconds(15))
        store.setActive(true)
        guard await waitForSnapshot(store, matching: { $0.current == Backend.first }) else { return XCTFail("Missing initial route") }
        store.select(Backend.second.id)
        let started = await XCTWaiter.fulfillment(of: [backend.started], timeout: 4)
        store.setActive(false)
        await backend.finishPreflight()
        XCTAssertEqual(started, .completed)
        XCTAssertEqual(store.switchingTo, Backend.second.id)
        store.setActive(true)
        guard await waitForSnapshot(store, matching: { $0.current == Backend.first }) else { return XCTFail("Missing reopened route") }
        XCTAssertEqual(store.switchingTo, Backend.second.id)
        let selected = await backend.selected
        XCTAssertEqual(selected, Backend.second.id)
        await backend.confirmSelection()
        guard await waitForSnapshot(store, matching: { $0.current == Backend.second }) else { return XCTFail("Missing confirmed route") }
        XCTAssertNil(store.switchingTo)
        XCTAssertNil(store.issue)
    }

    @MainActor
    func testSleepRevokesUncommittedSelectionEvenWhenThePanelIsHidden() async {
        let backend = Backend()
        let store = AudioOutputStore(backend: backend)
        store.setActive(true)
        guard await waitForSnapshot(store, matching: { $0.current == Backend.first }) else { return XCTFail("Missing initial route") }
        store.select(Backend.second.id)
        let started = await XCTWaiter.fulfillment(of: [backend.started], timeout: 4)
        store.setActive(false)
        store.setActive(false, finishPendingSelection: false)
        await backend.finishPreflight()
        XCTAssertEqual(started, .completed)
        XCTAssertNil(store.switchingTo)
        store.setActive(true)
        guard await waitForSnapshot(store, matching: { $0.current == Backend.first }) else { return XCTFail("Missing reopened route") }
        let selected = await backend.selected
        XCTAssertNil(selected)
    }

    @MainActor
    func testOverviewFitsWithBatteryAndAudioWithoutExpandingControls() async {
        let audio = AudioOutputStore(backend: Backend())
        audio.setActive(true)
        defer { audio.setActive(false) }
        guard await waitForSnapshot(audio, matching: { $0.controlTarget != nil && $0.volume != nil }) else {
            return XCTFail("Missing audio controls in overview fixture")
        }

        let power = BatterySleepPrevention(
            sessionState: .init(screenLocked: false, isActive: true),
            beginActivity: { _, _ in NSObject() }, endActivity: { _ in },
        )
        defer { power.stopForTermination() }

        let sample = SystemOverviewAppearancePreview.sample
        func idealSize(
            isPreview: Bool = false,
            network: MetricSnapshot<TransferReadings.Rates>? = nil,
            diskIO: MetricSnapshot<TransferReadings.Rates>? = nil,
        ) -> CGSize {
            // Measure all content, not a scroller already clipped to its budget.
            let panel = SystemOverviewSummary(
                readings: .init(
                    cpu: sample.cpu, gpu: sample.gpu, memory: sample.memory, memoryPressure: sample.memoryPressure,
                    disk: sample.disk, network: network ?? sample.network, diskIO: diskIO ?? sample.diskIO, battery: sample.battery,
                ),
                sleepPrevention: power, audio: audio, select: isPreview ? nil : { _ in },
            )
            .environment(\.isPanelPreview, isPreview)
            .environment(\.panelHeightBudget, nil)
            return NSHostingView(rootView: panel).fittingSize
        }

        // The full overview should fit even when there are only 560 pt below the menu bar.
        let budget = PanelMetrics.heightBudget(anchorBottom: 560, visibleBottom: 0)
        let size = idealSize()
        XCTAssertEqual(size.width, OverviewMetrics.width, accuracy: 1)
        XCTAssertGreaterThan(size.height, 0)
        XCTAssertLessThanOrEqual(size.height, budget, "The default overview should not require a tall viewport")

        let preview = idealSize(isPreview: true)
        XCTAssertEqual(preview.width, size.width, accuracy: 1)
        XCTAssertEqual(preview.height, size.height, accuracy: 1)

        let idle = MetricSnapshot(result: TransferReadings.Rates(incoming: 0, outgoing: 0))
        let active = MetricSnapshot(result: TransferReadings.Rates(incoming: 1023 * 1024, outgoing: 144 * 1024))
        XCTAssertEqual(idealSize(network: idle, diskIO: idle).height, size.height, accuracy: 1)
        XCTAssertEqual(idealSize(network: active, diskIO: idle).height, size.height, accuracy: 1)
        XCTAssertEqual(idealSize(network: .init(), diskIO: active).height, size.height, accuracy: 1)

        power.startTimed(.halfHour, keepDisplayAwake: false)
        XCTAssertLessThanOrEqual(idealSize().height, budget, "The countdown should also fit without scrolling")
    }

    @MainActor
    func testVolumeUsesTheHardwareReadbackEvenWhenTheDriverRounds() async throws {
        let store = AudioOutputStore(backend: Backend())
        store.setActive(true)
        guard await waitForSnapshot(store, matching: { $0.volume == 0.5 }) else { return XCTFail("Missing initial volume") }
        let target = try XCTUnwrap(store.snapshot?.controlTarget)
        store.setVolume(0.53, for: target)
        guard await waitForSnapshot(store, matching: { $0.volume == 0.55 }) else { return XCTFail("Missing volume readback") }
        XCTAssertEqual(store.volume, 0.55)
        XCTAssertNil(store.issue)
    }
}

final class StatsSamplingTests: XCTestCase {
    func testOnlyDemandedMetricsReadAndWakePrimesOnlyActiveConsumers() async {
        await MainActor.run {
            var cpuReads = 0
            var memoryReads = 0
            var networkReads = 0
            let store = SystemStatsStore(readers: .init(
                cpu: {
                    cpuReads += 1
                    return nil
                },
                memory: {
                    memoryReads += 1
                    return nil
                },
                network: {
                    networkReads += 1
                    return nil
                },
            ))
            store.setDemand(menuBar: [])
            store.systemDidWake()
            XCTAssertEqual([cpuReads, memoryReads, networkReads], [0, 0, 0])

            store.setDemand(menuBar: [.cpu])
            store.setDemand(menuBar: [.cpu])
            XCTAssertEqual([cpuReads, memoryReads, networkReads], [1, 0, 0])
            store.setDemand(menuBar: [.cpu, .network])
            XCTAssertEqual([cpuReads, memoryReads, networkReads], [1, 0, 1])

            store.systemWillSleep()
            store.setDemand(menuBar: [.memory, .network])
            XCTAssertEqual([cpuReads, memoryReads, networkReads], [1, 0, 1])
            store.systemDidWake()
            XCTAssertEqual([cpuReads, memoryReads, networkReads], [1, 1, 2])
            store.setDemand(menuBar: [])
            store.systemDidWake()
            XCTAssertEqual([cpuReads, memoryReads, networkReads], [1, 1, 2])
        }
    }

    func testSummaryPrimesOnlyNewConsumersAndReleasesThemWhenClosed() async {
        await MainActor.run {
            var cpuReads = 0
            var memoryReads = 0
            var networkReads = 0
            var pressureReads = 0
            let store = SystemStatsStore(readers: .init(
                cpu: { cpuReads += 1; return nil },
                memory: { memoryReads += 1; return nil },
                network: { networkReads += 1; return nil },
                memoryPressure: { pressureReads += 1; return .normal },
            ))
            store.setDemand(menuBar: [.cpu])
            XCTAssertEqual([cpuReads, memoryReads, networkReads, pressureReads], [1, 0, 0, 0])

            store.setDemand(menuBar: [.cpu], overviewOpen: true)
            XCTAssertEqual([cpuReads, memoryReads, networkReads, pressureReads], [1, 1, 1, 1])
            XCTAssertEqual(store.memoryPressure, .level(.normal))
            XCTAssertEqual(store.topCPU, .sampling)
            XCTAssertEqual(store.topMemory, .sampling)
            XCTAssertEqual(store.interfaces, .sampling)
            XCTAssertNil(store.publicIP)

            // Hand a running metric to the menu bar as the overview closes.
            store.setDemand(menuBar: [.network])
            XCTAssertEqual([cpuReads, memoryReads, networkReads, pressureReads], [1, 1, 1, 1])
            XCTAssertEqual(store.memoryPressure, .sampling)
            store.systemDidWake()
            XCTAssertEqual([cpuReads, memoryReads, networkReads, pressureReads], [1, 1, 2, 1])
            store.setDemand(menuBar: [])
        }
    }

    func testOverviewOpeningResetsDetailAndRestoresSummaryDemand() async {
        await MainActor.run {
            var configuration = MenuBarLayout()
            configuration.placements[.gpu] = .grouped
            let layout = configuration.resolve(hasBattery: true)
            let route = OverviewRoute()
            var changes: [MenuBarModule?] = []
            route.onChange = { [weak route] in changes.append(route?.detail) }

            route.showSummary()
            XCTAssertNil(route.detail)
            XCTAssertEqual(layout.panelDemand(for: .gpu, openItem: .overview, overviewDetail: route.detail), .summary)
            route.showDetail(.gpu)
            XCTAssertEqual(route.detail, .gpu)
            XCTAssertEqual(layout.panelDemand(for: .gpu, openItem: .overview, overviewDetail: route.detail), .detail)
            XCTAssertEqual(layout.panelDemand(for: .disk, openItem: .overview, overviewDetail: route.detail), .none)
            route.showDetail(.calendar)
            XCTAssertEqual(route.detail, .gpu)

            // The status item starts a new presentation at the summary, even
            // when the previous one was closed with a detail still selected.
            route.showSummary()
            XCTAssertNil(route.detail)
            XCTAssertEqual(layout.panelDemand(for: .gpu, openItem: .overview, overviewDetail: route.detail), .summary)
            configuration.placements[.gpu] = .standalone
            let standalone = configuration.resolve(hasBattery: true)
            XCTAssertTrue(standalone.entries.contains(.gpu))
            XCTAssertEqual(standalone.panelDemand(for: .gpu, openItem: .gpu, overviewDetail: route.detail), .detail)
            XCTAssertEqual(changes, [.gpu, nil])
        }
    }

    func testCapacityTimeoutHoldsSlotUntilTheQueryReturns() {
        let now = ContinuousClock.now
        var capacity = DiskCapacityReadings()
        let volume = DiskSampler.VolumeInfo(name: "Boot", total: 100, available: 23)
        XCTAssertTrue(capacity.begin(at: now))
        XCTAssertFalse(capacity.begin(at: now + .seconds(1)))
        XCTAssertEqual(capacity.snapshot.state, .collecting)
        let deadline = now + DiskCapacityReadings.timeout
        capacity.expireIfNeeded(at: deadline)
        XCTAssertEqual(capacity.snapshot.state, .unavailable)
        XCTAssertFalse(capacity.begin(at: deadline + .seconds(30)))
        capacity.finish(volume, at: deadline + .seconds(31))
        XCTAssertNil(capacity.snapshot.value, "A late result is not a fresh reading")
        XCTAssertTrue(capacity.begin(at: deadline + .seconds(32)))
        capacity.finish(volume, at: deadline + .seconds(33))
        XCTAssertEqual(capacity.snapshot.liveValue, volume)
    }

    func testReopeningCapacityReusesFreshResultWithoutRestartingItsRefreshInterval() {
        let now = ContinuousClock.now
        let volume = DiskSampler.VolumeInfo(name: "Boot", total: 100, available: 23)
        var capacity = DiskCapacityReadings()
        XCTAssertTrue(capacity.begin(at: now, reusingFreshReading: true))
        capacity.finish(volume, at: now + .seconds(1))

        let reopened = now + .seconds(30)
        XCTAssertFalse(capacity.begin(at: reopened, reusingFreshReading: true))
        XCTAssertEqual(capacity.nextRefreshDelay(at: reopened), 31)
        XCTAssertEqual(capacity.snapshot.liveValue, volume)

        XCTAssertTrue(capacity.begin(at: now + .seconds(61), reusingFreshReading: true))
        XCTAssertNil(capacity.nextRefreshDelay(at: now + .seconds(61)))
    }

    func testCapacityReadFailureRetainsLastGoodValueOnlyForItsTTL() {
        let now = ContinuousClock.now
        let volume = DiskSampler.VolumeInfo(name: "Boot", total: 100, available: 0)
        var capacity = DiskCapacityReadings()
        XCTAssertTrue(capacity.begin(at: now))
        capacity.finish(volume, at: now + .seconds(1))
        XCTAssertEqual(capacity.snapshot.liveValue?.available, 0)
        XCTAssertTrue(capacity.begin(at: now + .seconds(61)))
        capacity.finish(nil, at: now + .seconds(62))
        XCTAssertEqual(capacity.snapshot.state, .stale)
        XCTAssertEqual(capacity.snapshot.sampledAt, now + .seconds(1))
        XCTAssertEqual(capacity.snapshot.value, volume)
        XCTAssertTrue(capacity.begin(at: now + .seconds(302)))
        XCTAssertNil(capacity.snapshot.value)
        XCTAssertEqual(capacity.snapshot.state, .collecting)
        capacity.finish(nil, at: now + .seconds(303))
        XCTAssertEqual(capacity.snapshot.state, .unavailable)
    }

    func testBatteryReadTimeoutKeepsBoundedSlotsAndDiscardsLateResults() throws {
        var gate = BatteryReadGate()
        let first = try XCTUnwrap(gate.request())
        XCTAssertNil(gate.request())
        XCTAssertTrue(gate.expire(first))
        XCTAssertEqual(gate.timeout, .seconds(4))
        let replacement = try XCTUnwrap(gate.takePending())
        XCTAssertTrue(gate.expire(replacement))
        XCTAssertNil(gate.takePending())
        XCTAssertFalse(gate.finish(first))
        let current = try XCTUnwrap(gate.takePending())
        XCTAssertFalse(gate.finish(replacement))
        XCTAssertEqual(gate.current, current)
        XCTAssertTrue(gate.finish(current))
        XCTAssertEqual(gate.timeout, .seconds(2))
    }

    func testBatteryReadInvalidationCoalescesAndRejectsThePreviousGeneration() throws {
        var gate = BatteryReadGate()
        let old = try XCTUnwrap(gate.request())
        XCTAssertNil(gate.request())
        gate.invalidate()
        XCTAssertNil(gate.takePending())
        let active = try XCTUnwrap(gate.request())
        XCTAssertFalse(gate.finish(old))
        XCTAssertTrue(gate.finish(active))
        XCTAssertNil(gate.takePending())
    }

    func testBatteryDiscoveryDistinguishesAbsentAndUnreadable() {
        XCTAssertEqual(BatterySampler.classify([]), .notPresent)
        XCTAssertEqual(BatterySampler.classify([nil]), .unreadable)
        XCTAssertEqual(BatterySampler.classify([[kIOPSTypeKey: "UPS"]]), .notPresent)
        XCTAssertEqual(BatterySampler.classify([[kIOPSTypeKey: kIOPSInternalBatteryType]]), .unreadable)
    }

    func testShortcutAnchorRejectsHiddenMenuBarAndNotch() {
        let screen = CGRect(x: -1200, y: 180, width: 1200, height: 900)
        let visible = CGRect(x: -1200, y: 240, width: 1200, height: 810)
        let button = CGRect(x: -90, y: 1050, width: 48, height: 24)
        let auxiliary = [CGRect(x: -500, y: 1050, width: 500, height: 30)]
        XCTAssertTrue(ShortcutPopoverAnchor.canUseButton(button, on: screen, visible: visible, topAreas: auxiliary))
        XCTAssertFalse(ShortcutPopoverAnchor.canUseButton(button, on: screen, visible: screen, topAreas: []))
        XCTAssertFalse(ShortcutPopoverAnchor.canUseButton(button.offsetBy(dx: -420, dy: 0), on: screen, visible: visible, topAreas: auxiliary))
        XCTAssertFalse(ShortcutPopoverAnchor.canUseButton(button.offsetBy(dx: 100, dy: 0), on: screen, visible: visible, topAreas: []))
        let fallback = ShortcutPopoverAnchor.frame(in: screen, safeTop: 1050)
        XCTAssertTrue(screen.contains(fallback))
        XCTAssertLessThan(fallback.maxY, 1050)
        XCTAssertEqual(fallback.minX, -600)
    }

    func testShortcutRequiresAPrimaryModifierAndAvoidsSystemKeys() throws {
        let shortcut = OverviewShortcut(keyCode: 0, flags: [.command, .option, .shift, .capsLock])
        XCTAssertEqual(shortcut.modifiers, OverviewShortcut.command | OverviewShortcut.option | OverviewShortcut.shift)
        XCTAssertTrue(shortcut.isValid)
        let serialized = try JSONEncoder().encode(shortcut)
        XCTAssertEqual(try JSONDecoder().decode(OverviewShortcut.self, from: serialized), shortcut)
        XCTAssertFalse(OverviewShortcut(keyCode: 0, flags: .shift).isValid)
        XCTAssertFalse(OverviewShortcut(keyCode: 53, flags: .command).isValid) // Esc
        XCTAssertFalse(OverviewShortcut(keyCode: 49, flags: .command).isValid) // Spotlight
        XCTAssertFalse(OverviewShortcut(keyCode: 48, flags: [.command, .shift]).isValid) // App switcher
    }

    func testPopoverButtonHitIncludesRightEdgeOnSecondaryScreen() {
        let frame = CGRect(x: -670, y: 1010, width: 24, height: 25)
        XCTAssertTrue(PopoverClickGuard.hitsButton(CGPoint(x: frame.maxX, y: frame.maxY), frame: frame))
        XCTAssertFalse(PopoverClickGuard.hitsButton(CGPoint(x: frame.maxX + 0.1, y: frame.maxY), frame: frame))
        XCTAssertFalse(PopoverClickGuard.hitsButton(.zero, frame: nil))
        XCTAssertFalse(PopoverClickGuard.hitsButton(.zero, frame: .zero))
    }

    func testPopoverGuardOnlyConsumesMatchedReleaseOnce() {
        var guardState = PopoverClickGuard()
        guardState.recordMouseDown(number: 33, at: 1)
        XCTAssertTrue(guardState.consumeMouseUp(number: 33, at: 1.1))
        XCTAssertFalse(guardState.consumeMouseUp(number: 33, at: 1.1))
        guardState.recordMouseDown(number: 34, at: 2)
        XCTAssertFalse(guardState.consumeMouseUp(number: 35, at: 2.1))
        guardState.recordMouseDown(number: 36, at: 3)
        XCTAssertFalse(guardState.consumeMouseUp(number: 36, at: 4))
        guardState.recordMouseDown(number: nil, at: 5)
        XCTAssertFalse(guardState.consumeMouseUp(number: nil, at: 5.1))
    }
}

final class MenuBarLayoutTests: XCTestCase {
    private struct StoredLayout: Encodable {
        let placements: [MenuBarModule: MenuBarPlacement]
        let style: MenuBarStyle
        var groupedOrder: [String]?
    }

    func testLegacySettingsKeepTheirPlacementsAndDefaultOrder() throws {
        let stored = StoredLayout(placements: [.calendar: .hidden, .gpu: .grouped], style: .icons)
        let layout = try JSONDecoder().decode(MenuBarLayout.self, from: JSONEncoder().encode(stored))
        XCTAssertEqual(layout.placements, stored.placements)
        XCTAssertEqual(layout.style, .icons)
        let resolved = layout.resolve(hasBattery: false)
        XCTAssertEqual(resolved.availableMonitors, [.cpu, .gpu, .memory, .network, .disk])
        XCTAssertEqual(resolved.grouped, [.cpu, .gpu, .memory, .network])
    }

    func testPartialOrderIgnoresDuplicateAndUnrecognizedItems() throws {
        let stored = StoredLayout(placements: [:], style: .readings, groupedOrder: ["network", "weather", "network", "future"])
        let layout = try JSONDecoder().decode(MenuBarLayout.self, from: JSONEncoder().encode(stored))
        XCTAssertEqual(layout.resolve(hasBattery: true).grouped, [.network, .cpu, .memory])
    }

    func testGroupedOrderMovesInBothDirectionsAndSurvivesSavingAndPresets() throws {
        var layout = MenuBarLayout()
        let initial = layout.resolve(hasBattery: true)
        layout.moveGroupedMonitor(.network, to: .cpu, hasBattery: true)
        XCTAssertEqual(layout.resolve(hasBattery: true).grouped, [.network, .cpu, .memory])
        layout.moveGroupedMonitor(.cpu, to: .memory, hasBattery: true)
        let reordered = layout.resolve(hasBattery: true)
        XCTAssertEqual(reordered.grouped, [.network, .memory, .cpu])
        XCTAssertEqual(reordered.availableMonitors, [.network, .gpu, .memory, .cpu, .disk, .battery])
        XCTAssertEqual(reordered.entries, initial.entries)

        var restored = try JSONDecoder().decode(MenuBarLayout.self, from: JSONEncoder().encode(layout))
        restored.apply(.standalone)
        XCTAssertTrue(restored.resolve(hasBattery: true).grouped.isEmpty)
        restored.apply(.compact)
        XCTAssertEqual(restored.resolve(hasBattery: true), reordered)
    }

    func testReorderingOnlyChangesVisibleGroupedSlots() {
        var layout = MenuBarLayout()
        layout.placements[.gpu] = .standalone
        layout.placements[.battery] = .grouped
        let original = layout
        layout.moveGroupedMonitor(.gpu, to: .cpu, hasBattery: false)
        layout.moveGroupedMonitor(.network, to: .battery, hasBattery: false)
        layout.moveGroupedMonitor(.cpu, to: .cpu, hasBattery: false)
        XCTAssertEqual(layout, original)

        layout.moveGroupedMonitor(.network, to: .cpu, hasBattery: false)
        let desktop = layout.resolve(hasBattery: false)
        XCTAssertEqual(desktop.availableMonitors, [.network, .gpu, .cpu, .memory, .disk])
        XCTAssertEqual(desktop.grouped, [.network, .cpu, .memory])
        XCTAssertEqual(desktop.entries, original.resolve(hasBattery: false).entries)
        XCTAssertEqual(layout.placements, original.placements)

        layout.placements[.gpu] = .grouped
        let laptop = layout.resolve(hasBattery: true)
        XCTAssertEqual(laptop.availableMonitors, desktop.availableMonitors + [.battery])
        XCTAssertEqual(laptop.grouped, [.network, .gpu, .cpu, .memory, .battery])
    }
}

final class StatsGlyphTests: XCTestCase {
    func testTemplateFramesDoNotJumpBetweenTypicalReadings() async throws {
        try await MainActor.run {
            let rates: [TransferReadings.Rates?] = [nil, .init(incoming: 0, outgoing: 0), .init(incoming: 0.4, outgoing: 1024 * 1024 * 1024 - 1)]
            let percents: [Int?] = [nil, 0, 9, 10, 100]
            let gib: UInt64 = 1024 * 1024 * 1024
            var pages = vm_statistics64()
            pages.internal_page_count = 1023
            let memory = try XCTUnwrap(SystemSampler.MemoryBreakdown(stats: pages, pageSize: gib, total: 1024 * gib))
            let groups = [
                percents.map(StatsGlyphs.makeCPU),
                percents.map(StatsGlyphs.makeGPU),
                percents.map { StatsGlyphs.makeBattery(percent: $0, charging: false) }
                    + [StatsGlyphs.makeBattery(percent: 100, charging: true)],
                [StatsGlyphs.makeMemory(nil), StatsGlyphs.makeMemory(memory)],
                rates.map(StatsGlyphs.makeNetwork),
                rates.map(StatsGlyphs.makeDisk),
            ]
            for images in groups {
                let size = try XCTUnwrap(images.first).size
                XCTAssertEqual(size.height, 18)
                XCTAssertEqual(size.width, size.width.rounded())
                for image in images {
                    XCTAssertTrue(image.isTemplate)
                    XCTAssertEqual(image.size, size)
                }
            }
        }
    }

    func testGlyphsAndReadingsHaveSeparateVisibleInkAtOneAndTwoTimes() async throws {
        try await MainActor.run {
            let images: [(name: String, image: NSImage, glyphEnd: Int, readingStart: Int)] = [
                ("CPU", StatsGlyphs.makeCPU(percent: nil), 18, 20),
                ("MEM", StatsGlyphs.makeMemory(nil), 18, 20),
                ("GPU", StatsGlyphs.makeGPU(percent: 50), 18, 20),
                ("Battery", StatsGlyphs.makeBattery(percent: 50, charging: true), 18, 20),
                ("Network", StatsGlyphs.makeNetwork(rates: .init(incoming: 0, outgoing: 0.4)), 8, 10),
                ("Disk", StatsGlyphs.makeDisk(rates: nil), 18, 28),
            ]
            for scale in [1, 2] {
                for (name, image, glyphEnd, readingStart) in images {
                    let bitmap = try rasterize(image, at: scale)
                    let rows = 0 ..< bitmap.pixelsHigh
                    let message = "\(name) @\(scale)x"
                    XCTAssertGreaterThan(ink(in: bitmap, columns: scale ..< glyphEnd * scale, rows: rows), 0, "Missing glyph: \(message)")
                    XCTAssertGreaterThan(ink(in: bitmap, columns: readingStart * scale ..< bitmap.pixelsWide, rows: rows), 0, "Missing reading: \(message)")
                    XCTAssertEqual(ink(in: bitmap, columns: 0 ..< 1, rows: rows), 0, "Missing left padding: \(message)")
                }
            }
        }
    }

    func testChargingReplacesTheFillWithADistinctMark() async throws {
        try await MainActor.run {
            for scale in [1, 2] {
                let columns = 5 * scale ..< 12 * scale
                let rows = 7 * scale ..< 11 * scale
                let batteryInk = try [
                    StatsGlyphs.makeBattery(percent: 0, charging: false),
                    StatsGlyphs.makeBattery(percent: 100, charging: true),
                    StatsGlyphs.makeBattery(percent: 100, charging: false),
                ].map {
                    let bitmap = try rasterize($0, at: scale)
                    return ink(in: bitmap, columns: columns, rows: rows)
                }
                XCTAssertEqual(batteryInk[0], 0)
                XCTAssertGreaterThan(batteryInk[1], batteryInk[0])
                XCTAssertGreaterThan(batteryInk[2], batteryInk[1])
            }
        }
    }

    func testCompositeKeepsItsGlyphAndGroupedReadingsWhenSamplesChange() async throws {
        try await MainActor.run {
            var configuration = MenuBarLayout()
            configuration.placements[.gpu] = .grouped
            configuration.moveGroupedMonitor(.network, to: .cpu, hasBattery: true)
            let layout = configuration.resolve(hasBattery: true)
            let values: [MenuBarModule: MenuBarValue] = [
                .cpu: .load(100, .live),
                .gpu: .load(12, .live),
                .memory: .memory(.init(used: 8 * 1024 * 1024 * 1024, total: 16 * 1024 * 1024 * 1024), .live),
                .network: .transfer(.init(incoming: 0, outgoing: 1024 * 1024), .live),
            ]
            let waiting = StatsGlyphs.composite(layout: layout, values: [:])
            let live = StatsGlyphs.composite(layout: layout, values: values)
            XCTAssertTrue(live.image.isTemplate)
            XCTAssertEqual(live.image.size, waiting.image.size)
            let overview = StatsGlyphs.reading(for: .overview, value: nil, style: layout.style)
            let order: [MenuBarModule] = [.network, .cpu, .gpu, .memory]
            let chips = order.map { StatsGlyphs.reading(for: $0, value: values[$0], style: layout.style, grouped: true) }
            XCTAssertEqual(live.description, ([overview] + chips).map(\.description).joined(separator: " · "))

            let bitmap = try rasterize(live.image, at: 2)
            let rows = 0 ..< bitmap.pixelsHigh
            XCTAssertGreaterThan(ink(in: bitmap, columns: 0 ..< Int(overview.image.size.width * 2), rows: rows), 0)
            var x = overview.image.size.width + 7
            for chip in chips {
                let end = x + chip.image.size.width
                XCTAssertGreaterThan(ink(in: bitmap, columns: Int(x * 2) ..< Int(end * 2), rows: rows), 0)
                x = end + 5
            }
        }
    }

    private func rasterize(_ image: NSImage, at scale: Int) throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(image.size.width) * scale, pixelsHigh: Int(image.size.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0,
        ))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        let bounds = NSRect(origin: .zero, size: image.size)
        context.cgContext.clear(bounds)
        image.draw(in: bounds)
        return bitmap
    }

    private func ink(in bitmap: NSBitmapImageRep, columns: Range<Int>, rows: Range<Int>) -> Int {
        var count = 0
        for y in rows {
            for x in columns where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.15 {
                count += 1
            }
        }
        return count
    }
}

final class DiskProcessTests: XCTestCase {
    func testExternalVolumeFilteringAndCapacityPreserveReadOnlyAndZeroValues() {
        let local = UInt32(MNT_LOCAL)
        let path = "/Volumes/Archive"
        XCTAssertEqual(DiskSampler.externalMountDevice(flags: local | UInt32(MNT_RDONLY), source: "/dev/disk5s1", path: path, fileSystem: "exfat"), "/dev/disk5s1")
        XCTAssertNil(DiskSampler.externalMountDevice(flags: 0, source: "/dev/disk5s1", path: path, fileSystem: "apfs"))
        XCTAssertNil(DiskSampler.externalMountDevice(flags: local | UInt32(MNT_DONTBROWSE), source: "/dev/disk5s1", path: path, fileSystem: "apfs"))
        XCTAssertNil(DiskSampler.externalMountDevice(flags: local, source: "/dev/diskImage", path: path, fileSystem: "apfs"))
        XCTAssertNil(DiskSampler.externalMountDevice(flags: local, source: "/dev/disk5s1", path: "/", fileSystem: "apfs"))
        XCTAssertEqual(DiskSampler.externalMedia(interconnect: "Virtual Interface", location: "External"), .excluded)
        XCTAssertEqual(DiskSampler.externalMedia(interconnect: "USB", location: nil), .external)
        XCTAssertEqual(DiskSampler.externalMedia(interconnect: "USB", location: "Internal/External"), .unknown)
        XCTAssertEqual(DiskSampler.externalMedia(interconnect: "USB", location: "Internal"), .excluded)
        XCTAssertEqual(DiskSampler.externalMedia(interconnect: "PCI-Express", location: nil), .unknown)
        XCTAssertEqual(DiskSampler.externalVolumeCapacity(blockSize: 4096, totalBlocks: 10, availableBlocks: 0), .init(total: 40960, available: 0))
        XCTAssertEqual(DiskSampler.externalVolumeCapacity(blockSize: 4096, totalBlocks: 10, availableBlocks: 11), .init(total: 40960, available: 40960))
        XCTAssertNil(DiskSampler.externalVolumeCapacity(blockSize: 4096, totalBlocks: UInt64(Int64.max), availableBlocks: 0))
        XCTAssertNil(DiskSampler.externalVolumeCapacity(blockSize: 4096, totalBlocks: 10, availableBlocks: .max - 1))
    }

    func testLocalUserspaceMountRequiresABlockDeviceSource() {
        let local = UInt32(MNT_LOCAL)
        let path = "/Volumes/Archive"
        XCTAssertEqual(DiskSampler.externalMountDevice(flags: local, source: "msdos://disk5s1/Archive", path: path, fileSystem: "lifs"), "/dev/disk5s1")
        for source in ["smb://host/disk5s1", "msdos://disk5s/Archive", "msdos://disk5s1@host/Archive"] {
            XCTAssertNil(DiskSampler.externalMountDevice(flags: local, source: source, path: path, fileSystem: "lifs"))
        }
        XCTAssertNil(DiskSampler.externalMountDevice(flags: 0, source: "msdos://disk5s1/Archive", path: path, fileSystem: "lifs"))
    }

    func testExternalVolumeScanRejectsLateResultsAcrossDetailSessionsAndMountChanges() {
        let now = ContinuousClock.now
        let scan = DiskSampler.ExternalVolumeScan(volumes: [], hasUnidentifiedMounts: false)
        var readings = DiskExternalVolumeReadings()
        readings.requestRefresh(at: now)
        XCTAssertTrue(readings.beginIfNeeded(at: now))
        readings.stop()
        XCTAssertTrue(readings.shouldCancelRead)
        readings.requestRefresh(at: now + .seconds(1), invalidating: true)
        XCTAssertFalse(readings.beginIfNeeded(at: now + .seconds(1)))
        readings.ingest(.listing(scan), at: now + .seconds(2))
        readings.finish(at: now + .seconds(2))
        XCTAssertEqual(readings.reading, .collecting)
        XCTAssertTrue(readings.beginIfNeeded(at: now + .seconds(2)))
        readings.requestRefresh(at: now + .seconds(3), invalidating: true)
        readings.ingest(.listing(scan), at: now + .seconds(4))
        readings.finish(at: now + .seconds(4))
        XCTAssertEqual(readings.reading, .collecting)
        XCTAssertTrue(readings.beginIfNeeded(at: now + .seconds(4)))
        let deadline = now + .seconds(4) + DiskExternalVolumeReadings.timeout
        readings.expireIfNeeded(at: deadline)
        XCTAssertEqual(readings.reading, .unavailable)
        readings.ingest(.listing(scan), at: deadline)
        readings.finish(at: deadline)
        XCTAssertEqual(readings.reading, .unavailable)
        readings.requestRefresh(at: deadline)
        XCTAssertTrue(readings.beginIfNeeded(at: deadline))
        readings.ingest(.listing(scan), at: deadline + .seconds(1))
        readings.finish(at: deadline + .seconds(1))
        XCTAssertEqual(readings.reading, .ready(scan))
    }

    func testExternalVolumeTimeoutPreservesListingAndAlreadyReadCapacities() {
        let now = ContinuousClock.now
        var scan = DiskSampler.ExternalVolumeScan(volumes: [
            .init(id: "/Volumes/Archive", name: "Archive", isAPFS: true, capacity: nil),
            .init(id: "/Volumes/Archive 1", name: "Archive", isAPFS: true, capacity: nil),
        ], hasUnidentifiedMounts: false)
        let first = DiskSampler.ExternalVolumeCapacity(total: 100, available: 20)
        let late = DiskSampler.ExternalVolumeCapacity(total: 100, available: 18)
        var readings = DiskExternalVolumeReadings()
        readings.requestRefresh(at: now)
        XCTAssertTrue(readings.beginIfNeeded(at: now))
        readings.ingest(.listing(scan), at: now)
        readings.ingest(.capacity(index: 0, first), at: now + .seconds(1))
        scan.volumes[0].capacity = first
        XCTAssertEqual(readings.reading, .ready(scan))

        let deadline = now + DiskExternalVolumeReadings.timeout
        readings.expireIfNeeded(at: deadline)
        scan.refreshTimedOut = true
        XCTAssertTrue(readings.shouldCancelRead)
        XCTAssertEqual(readings.reading, .ready(scan))
        readings.requestRefresh(at: deadline, invalidating: true)
        XCTAssertFalse(readings.beginIfNeeded(at: deadline))
        readings.ingest(.capacity(index: 1, late), at: deadline + .seconds(1))
        readings.finish(at: deadline + .seconds(1))
        XCTAssertEqual(readings.reading, .collecting)
        XCTAssertTrue(readings.beginIfNeeded(at: deadline + .seconds(1)))
    }

    func testMeasureDiskProcessSamplingCost() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["AURABAR_MEASURE_DISK_IO"] == "1", "Opt-in sampling benchmark")
        let iterations = 80
        let listedPIDs = SystemSampler.processIDs().count(where: { $0 > 0 })
        var readings = DiskProcessReadings()
        _ = readings.sample(DiskSampler.processBytes(), at: .now)
        var times: [Double] = []
        var readablePIDs = 0
        var nameLookups = 0
        var before = rusage()
        var after = rusage()
        XCTAssertEqual(getrusage(RUSAGE_SELF, &before), 0)
        for _ in 0 ..< iterations {
            // Allow counters to change between snapshots rather than timing a hot loop.
            Thread.sleep(forTimeInterval: 0.05)
            let start = ContinuousClock.now
            let counters = DiskSampler.processBytes()
            _ = readings.sample(counters, at: start) { id in
                nameLookups += 1
                return DiskSampler.processName(id)
            }
            times.append(start.duration(to: .now) / .milliseconds(1))
            readablePIDs += counters.count
        }
        XCTAssertEqual(getrusage(RUSAGE_SELF, &after), 0)
        XCTAssertGreaterThan(readablePIDs, 0)

        func milliseconds(_ time: timeval) -> Double {
            Double(time.tv_sec) * 1000 + Double(time.tv_usec) / 1000
        }
        let user = (milliseconds(after.ru_utime) - milliseconds(before.ru_utime)) / Double(iterations)
        let system = (milliseconds(after.ru_stime) - milliseconds(before.ru_stime)) / Double(iterations)
        let mean = times.reduce(0, +) / Double(iterations)
        let p95 = times.sorted()[Int(ceil(Double(iterations) * 0.95)) - 1]
        print("Disk process sampling: \(iterations) scans; \(listedPIDs) listed PIDs; \(readablePIDs / iterations) readable per scan")
        print(String(format: "Wall %.3f ms mean, %.3f ms p95; CPU %.3f ms user + %.3f ms system per scan", mean, p95, user, system))
        print(String(format: "Name lookups %.1f per scan; estimated %.3f%% of one core at %d s cadence",
                     Double(nameLookups) / Double(iterations), (user + system) / Double(DiskProcessReadings.refreshSeconds * 10),
                     DiskProcessReadings.refreshSeconds))
    }

    func testKernelCountersIncludeSelfWithAStableIdentity() throws {
        let first = DiskSampler.processBytes()
        let id = try XCTUnwrap(first.keys.first { $0.pid == getpid() })
        XCTAssertGreaterThan(id.startedAt, 0)

        let second = try XCTUnwrap(DiskSampler.processBytes()[id])
        let before = try XCTUnwrap(first[id])
        XCTAssertGreaterThanOrEqual(second.read, before.read)
        XCTAssertGreaterThanOrEqual(second.written, before.written)
        XCTAssertFalse(DiskSampler.processName(id).isEmpty)
        XCTAssertTrue(DiskSampler.processName(.init(pid: id.pid, startedAt: id.startedAt - 1)).isEmpty)
    }

    func testIndependentTopListsUseElapsedTimeAndResolveOnlyRankedNames() throws {
        var readings = DiskProcessReadings()
        let start = ContinuousClock.now
        let ids = (1 ... 9).map { ProcessIdentity(pid: Int32($0), startedAt: 1) }
        let baseline = Dictionary(uniqueKeysWithValues: ids.map { ($0, DiskSampler.ProcessBytes(read: 1024, written: 4096)) })
        var lookups: [Int32] = []
        func name(_ id: ProcessIdentity) -> String {
            lookups.append(id.pid)
            return id.pid == 1 ? "" : "Process \(id.pid)"
        }
        XCTAssertEqual(readings.sample(baseline, at: start, nameForProcess: name), .sampling)
        XCTAssertTrue(lookups.isEmpty)

        var current = baseline
        for id in ids where id.pid < 9 {
            current[id] = .init(read: 3072, written: 4096 + UInt64(id.pid) * 1024)
        }
        let ranking = readings.sample(current, at: start + .milliseconds(2500), nameForProcess: name)
        guard case let .ready(read, write) = ranking else { return XCTFail("Expected disk process rankings") }
        XCTAssertEqual(read.map(\.id.pid), [1, 2, 3, 4, 5])
        XCTAssertEqual(write.map(\.id.pid), [8, 7, 6, 5, 4])
        XCTAssertEqual(read.first?.name, "进程 1")
        XCTAssertEqual(try XCTUnwrap(read.first?.bytesPerSecond), 819.2, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(write.first?.bytesPerSecond), 3276.8, accuracy: 1e-9)
        XCTAssertEqual(lookups.sorted(), (1 ... 8).map(Int32.init))
    }

    func testReusedPIDAndResetCountersDoNotProduceSpikes() {
        var readings = DiskProcessReadings()
        let start = ContinuousClock.now
        let reused = ProcessIdentity(pid: 1, startedAt: 1)
        let reset = ProcessIdentity(pid: 2, startedAt: 1)
        let baseline: [ProcessIdentity: DiskSampler.ProcessBytes] = [
            reused: .init(read: 100, written: 100),
            reset: .init(read: 100, written: 100),
        ]
        let current: [ProcessIdentity: DiskSampler.ProcessBytes] = [
            .init(pid: reused.pid, startedAt: 2): .init(read: 10000, written: 10000),
            reset: .init(read: 99, written: 10000),
        ]
        func unexpectedLookup(_: ProcessIdentity) -> String {
            XCTFail("No unmeasured or idle process should have its name resolved")
            return ""
        }
        XCTAssertEqual(readings.sample(baseline, at: start, nameForProcess: unexpectedLookup), .sampling)
        XCTAssertEqual(readings.sample(current, at: start + .seconds(4), nameForProcess: unexpectedLookup), .sampling)
        XCTAssertEqual(readings.sample(current, at: start + .seconds(8), nameForProcess: unexpectedLookup), .ready(read: [], write: []))
    }

    func testLongGapAndUnavailableCountersRequireANewBaseline() {
        var readings = DiskProcessReadings()
        let start = ContinuousClock.now
        let id = ProcessIdentity(pid: 1, startedAt: 1)
        let baseline = [id: DiskSampler.ProcessBytes(read: 100, written: 200)]
        let afterGap = [id: DiskSampler.ProcessBytes(read: 9000, written: 8000)]
        XCTAssertEqual(readings.sample(baseline, at: start), .sampling)
        XCTAssertEqual(readings.sample(afterGap, at: start + .seconds(20)), .sampling)
        XCTAssertEqual(readings.sample(afterGap, at: start + .seconds(24)), .ready(read: [], write: []))
        XCTAssertEqual(readings.sample([:], at: start + .seconds(28)), .unavailable)
        XCTAssertEqual(readings.sample(afterGap, at: start + .seconds(32)), .sampling)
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
        XCTAssertNil(readings.snapshot.liveValue)
        XCTAssertNil(readings.peak)
        XCTAssertTrue(readings.trend.isEmpty)

        readings.append(overall: 0.8, perCore: [0.8], at: start)
        XCTAssertEqual(readings.trend, [.init(position: 1, value: 0.8)])
        readings.append(overall: 0.3, perCore: [0.2, 0.4], at: start + .seconds(3))
        XCTAssertEqual(try XCTUnwrap(readings.trend.first).position, 0.975, accuracy: 1e-9)
        XCTAssertEqual(readings.trend.last?.position, 1)
        XCTAssertEqual(readings.peak, 0.8)
        XCTAssertEqual(readings.snapshot.liveValue, 0.3)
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
        transfer.sample(counters(100, 200), at: start)
        XCTAssertNil(transfer.rates)
        XCTAssertTrue(transfer.history.trend(\.incoming).isEmpty)

        transfer.sample(counters(3100, 200), at: start + .milliseconds(250))
        XCTAssertNil(transfer.rates)
        transfer.sample(counters(6100, 200), at: start + .seconds(2))
        XCTAssertEqual(transfer.rates, .init(incoming: 3000, outgoing: 0))
        XCTAssertEqual(transfer.history.trend(\.incoming), [.init(position: 1, value: 3000)])
        XCTAssertEqual(transfer.maxY, 4096)

        transfer.sample(counters(6100, 18200), at: start + .seconds(5))
        XCTAssertEqual(transfer.rates, .init(incoming: 0, outgoing: 6000))
        let down = transfer.history.trend(\.incoming)
        let up = transfer.history.trend(\.outgoing)
        XCTAssertEqual(down.map(\.position), up.map(\.position))
        XCTAssertEqual(try XCTUnwrap(up.first).position, 0.975, accuracy: 1e-9)
        XCTAssertEqual(transfer.maxY, 8192)
    }

    func testNetworkCountersKeepExact64BitBytesAndExcludeTunnelAndLoopback() {
        func record(_ name: String, received: UInt64, sent: UInt64) -> ifmibdata {
            var interface = ifmibdata()
            withUnsafeMutableBytes(of: &interface.ifmd_name) { $0.copyBytes(from: name.utf8) }
            interface.ifmd_data.ifi_ibytes = received
            interface.ifmd_data.ifi_obytes = sent
            return interface
        }
        let over4GiB: UInt64 = 5 * 1024 * 1024 * 1024 + 7
        let interfaces = [
            record("en0", received: over4GiB, sent: 400),
            record("lo0", received: 100, sent: 200),
            record("utun2", received: 100, sent: 200),
            record("bridge0", received: 100, sent: 200),
            record("en12", received: 80, sent: 20),
        ]
        let ids: [String: UInt32] = ["en0": 4, "en12": 9]
        let summed = SystemSampler.networkCounters(in: interfaces[...]) { ids[$0] ?? 0 }
        XCTAssertEqual(summed, .init(sources: [4: .init(incoming: over4GiB, outgoing: 400), 9: .init(incoming: 80, outgoing: 20)]))
        XCTAssertEqual(summed?.incoming, over4GiB + 80)
        XCTAssertEqual(summed?.outgoing, 420)
        XCTAssertNil(SystemSampler.networkCounters(in: interfaces[...]) { _ in 0 })
        XCTAssertNil(SystemSampler.networkCounters(in: interfaces[...]) { _ in 4 })
    }

    func testTransferDoesNotTreatNewSourcesOrMaskedResetsAsCurrentTraffic() {
        let start = ContinuousClock.now
        let diskID: UInt64 = 0x1_0000_0042
        var transfer = TransferReadings()
        transfer.sample(counters(0, 0), at: start)
        transfer.sample(counters(20, 10), at: start + .seconds(2))
        XCTAssertEqual(transfer.rates, .init(incoming: 10, outgoing: 5))
        let newSources = TransferCounters(sources: [4: .init(incoming: 40, outgoing: 20), diskID: .init(incoming: 1_000_000, outgoing: 200)])
        transfer.sample(newSources, at: start + .seconds(4))
        XCTAssertEqual(transfer.counters, newSources)
        XCTAssertNil(transfer.rates)
        XCTAssertEqual(transfer.snapshot.state, .stale)
        XCTAssertEqual(transfer.history.trend(\.incoming).map(\.value), [10])
        XCTAssertEqual(transfer.sessionBytes, .init(incoming: 20, outgoing: 10))

        let next = TransferCounters(sources: [4: .init(incoming: 60, outgoing: 30), diskID: .init(incoming: 1_000_080, outgoing: 230)])
        transfer.sample(next, at: start + .seconds(6))
        XCTAssertEqual(transfer.rates, .init(incoming: 50, outgoing: 20))
        XCTAssertEqual(transfer.sessionBytes, .init(incoming: 120, outgoing: 50))
        XCTAssertEqual(transfer.history.trend(\.incoming).last?.startsSegment, true)
        let oneReset = TransferCounters(sources: [4: .init(incoming: 1, outgoing: 0), diskID: .init(incoming: 1_001_080, outgoing: 1230)])
        transfer.sample(oneReset, at: start + .seconds(8))
        XCTAssertNil(transfer.rates)
        transfer.sample(counters(2, 5), at: start + .seconds(10))
        XCTAssertNil(transfer.rates)
        XCTAssertEqual(transfer.sessionBytes, .init(incoming: 120, outgoing: 50))
        XCTAssertNil(TransferCounters(sources: [:]))
        XCTAssertNil(TransferCounters(sources: [1: .init(incoming: .max, outgoing: 0), 2: .init(incoming: 1, outgoing: 0)]))
    }

    func testTransferScaleKeepsItsRangeUntilTheBurstLeavesTheWindow() {
        let start = ContinuousClock.now
        var transfer = TransferReadings()
        transfer.sample(counters(0, 0), at: start)
        let afterBurst = counters(0, 262_144)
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
        transfer.sample(counters(100, 10), at: start)
        transfer.sample(counters(180, 12), at: start + .seconds(2))
        XCTAssertEqual(transfer.rates, .init(incoming: 40, outgoing: 1))

        transfer.sample(counters(1, 99), at: start + .seconds(4))
        XCTAssertEqual(transfer.snapshot.state, .stale)
        XCTAssertNil(transfer.rates)
        transfer.sample(counters(1, 99), at: start + .seconds(6))
        XCTAssertEqual(transfer.rates, .init(incoming: 0, outgoing: 0))

        transfer.sample(counters(1000, 1000), at: start + .seconds(25))
        XCTAssertNil(transfer.rates)
        XCTAssertEqual(transfer.snapshot.state, .collecting)
        XCTAssertEqual(transfer.history.trend(\.outgoing).map(\.value), [1, 0])
        transfer.sample(nil, at: start + .seconds(27))
        XCTAssertEqual(transfer.snapshot.state, .unavailable)
        transfer.sample(counters(1100, 1200), at: start + .seconds(29))
        XCTAssertEqual(transfer.snapshot.state, .collecting)
        XCTAssertNil(transfer.rates)
        XCTAssertEqual(transfer.sessionBytes, .init(incoming: 80, outgoing: 2))
        transfer.sample(nil, at: start + StatsTrend.window + .seconds(7))
        XCTAssertTrue(transfer.history.trend(\.outgoing).isEmpty)
    }

    func testShortSleepDoesNotDiffCPUOrTransfersAndBreaksTheTrend() throws {
        let start = ContinuousClock.now
        var cpu = CPUReadings()
        var transfer = TransferReadings()
        cpu.sample([.init(user: 0, system: 0, idle: 0, nice: 0)], at: start)
        transfer.sample(counters(0, 0), at: start)
        cpu.sample([.init(user: 50, system: 0, idle: 50, nice: 0)], at: start + .seconds(2))
        transfer.sample(counters(20, 40), at: start + .seconds(2))
        let wake = start + .seconds(3)
        cpu.resetBaseline(at: wake)
        transfer.resetBaseline(at: wake)
        cpu.sample([.init(user: 10000, system: 0, idle: 60, nice: 0)], at: wake)
        transfer.sample(counters(80000, 90000), at: wake)
        XCTAssertEqual(cpu.snapshot.state, .stale)
        XCTAssertEqual(cpu.snapshot.value, 0.5)
        XCTAssertNil(transfer.rates)
        XCTAssertLessThan(try XCTUnwrap(cpu.trend.last).position, 1)
        XCTAssertEqual(transfer.sessionBytes, .init(incoming: 20, outgoing: 40))

        cpu.sample([.init(user: 10001, system: 0, idle: 63, nice: 0)], at: wake + .milliseconds(250))
        transfer.sample(counters(80001, 90001), at: wake + .milliseconds(250))
        XCTAssertNil(cpu.snapshot.liveValue)
        XCTAssertNil(transfer.rates)
        cpu.sample([.init(user: 10005, system: 0, idle: 75, nice: 0)], at: wake + .seconds(2))
        transfer.sample(counters(80012, 90016), at: wake + .seconds(2))
        XCTAssertEqual(cpu.snapshot.liveValue, 0.25)
        XCTAssertEqual(transfer.rates, .init(incoming: 6, outgoing: 8))
        XCTAssertEqual(transfer.sessionBytes, .init(incoming: 32, outgoing: 56))
        XCTAssertEqual(cpu.trend.map(\.startsSegment), [false, true])
        XCTAssertEqual(transfer.history.trend(\.incoming).map(\.startsSegment), [false, true])
    }

    func testHoverSnapsToMeasuredSamplesButNotAcrossGaps() {
        let points: [StatsTrend.Point] = [
            .init(position: 0.2, value: 0),
            .init(position: 0.3, value: 1),
            .init(position: 0.9, value: 2, startsSegment: true),
        ]
        XCTAssertEqual(StatsTrend.nearestPoint(to: 0.24, in: points), points[0])
        XCTAssertNil(StatsTrend.nearestPoint(to: 0.6, in: points))
        XCTAssertEqual(StatsTrend.nearestPoint(to: 0.9, in: points), points[2])
        XCTAssertNil(StatsTrend.nearestPoint(to: 1, in: points))
        XCTAssertNil(StatsTrend.nearestPoint(to: 0.1, in: points))
        XCTAssertNil(StatsTrend.nearestPoint(to: 0.1, in: []))
    }

    func testGPUHistoryKeepsDevicesSeparateAndDropsAbsentDevices() {
        let start = ContinuousClock.now
        let primary = GPUInfo(id: 1, name: "GPU", utilization: 0.8, memoryUsed: 4096)
        let secondary = GPUInfo(id: 2, name: "GPU", utilization: 0.2, memoryUsed: nil)
        var readings = GPUReadings()
        readings.sample([primary, secondary], at: start)
        XCTAssertEqual(readings.busiest, primary)
        XCTAssertEqual(readings.history(for: 1).peak(\.self), 0.8)
        XCTAssertEqual(readings.history(for: 2).peak(\.self), 0.2)
        readings.sample([secondary], at: start + .seconds(2))
        XCTAssertEqual(readings.busiest, secondary)
        XCTAssertTrue(readings.history(for: 1).trend(\.self).isEmpty)
        readings.sample([], at: start + .seconds(4))
        XCTAssertNil(readings.busiest)
        XCTAssertTrue(readings.history(for: 2).trend(\.self).isEmpty)
    }

    func testGPUHistoryPreservesRecentPeaksAndBreaksAtSamplingInterruptions() {
        let start = ContinuousClock.now
        let peak = GPUInfo(id: 1, name: "GPU", utilization: 0.8)
        let lower = GPUInfo(id: 1, name: "GPU", utilization: 0.1)
        var readings = GPUReadings()
        readings.sample([peak], at: start)
        readings.sample([lower], at: start + .seconds(2), resuming: true)
        readings.sample([lower], at: start + .seconds(12))

        let history = readings.history(for: 1)
        XCTAssertEqual(history.peak(\.self), 0.8)
        XCTAssertEqual(history.trend(\.self).map(\.startsSegment), [false, true, true])
        XCTAssertEqual(history.trend(\.self).last?.position, 1)

        readings.sample([lower], at: start + StatsTrend.window + .seconds(13), resuming: true)
        XCTAssertEqual(readings.history(for: 1).trend(\.self), [.init(position: 1, value: 0.1)])
    }

    private func counters(_ incoming: UInt64, _ outgoing: UInt64) -> TransferCounters? {
        .init(sources: [4: .init(incoming: incoming, outgoing: outgoing)])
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
        XCTAssertEqual(Formatters.rate(0.4, expanded: true), "<1 B/s")
        XCTAssertEqual(Formatters.rate(1536, expanded: true), "1.5 KiB/s")
        XCTAssertEqual(Formatters.rateAmount(1536).number, "1.5")
        XCTAssertEqual(Formatters.rateAmount(1536).unit, "KiB/s")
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
        XCTAssertEqual(Formatters.usagePair(16 * gib, 24 * gib), "16.0 / 24 GiB")
        XCTAssertEqual(Formatters.usagePair(512 * gib, 1536 * gib), "0.5 / 1.5 TiB")
        XCTAssertEqual(Formatters.bytes(0, expanded: true), "0 B")
        XCTAssertEqual(Formatters.bytes(1536, expanded: true), "1.5 KiB")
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

    func testBatteryPowerPrefersInstantaneousCurrentAndFallsBackToAverage() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var registry: [String: Any] = [
            "Voltage": 12500, "InstantAmperage": 1600, "Amperage": 1200, "UpdateTime": now.timeIntervalSince1970,
            "ExternalConnected": true, "IsCharging": true,
        ]
        XCTAssertEqual(BatterySampler.batteryPower(from: registry, now: now), .init(watts: 20, currentSource: .instantaneous))
        registry["InstantAmperage"] = -1600 // Disagrees with the charging flag.
        XCTAssertEqual(BatterySampler.batteryPower(from: registry, now: now), .init(watts: 15, currentSource: .average))
        registry.removeValue(forKey: "InstantAmperage")
        registry["ExternalConnected"] = false
        XCTAssertNil(BatterySampler.batteryPower(from: registry, now: now))
        registry["IsCharging"] = false
        registry["Amperage"] = NSNumber(value: UInt64(bitPattern: -1200))
        XCTAssertEqual(BatterySampler.batteryPower(from: registry, now: now), .init(watts: -15, currentSource: .average))
        XCTAssertNil(BatterySampler.batteryPower(from: registry, now: now + 91))
        registry["Amperage"] = true
        XCTAssertNil(BatterySampler.batteryPower(from: registry, now: now))
        registry["ExternalConnected"] = true
        registry["InstantAmperage"] = 0
        XCTAssertEqual(BatterySampler.batteryPower(from: registry, now: now), .init(watts: 0, currentSource: .instantaneous))
    }

    func testAdapterWattageRequiresAReportedRating() {
        XCTAssertEqual(BatterySampler.adapterWatts(from: [kIOPSPowerAdapterWattsKey: 67]), 67)
        XCTAssertNil(BatterySampler.adapterWatts(from: nil))
        for badValue: Any in [true, 0, -5, 12.5, 1001, "67"] {
            XCTAssertNil(BatterySampler.adapterWatts(from: [kIOPSPowerAdapterWattsKey: badValue]))
        }
    }

    func testBatteryHealthUsesTheReportedPercentageNotAnUnrelatedCapacity() {
        let report = #"{"SPPowerDataType":[{}, {"sppower_battery_health_info":{"sppower_battery_health_maximum_capacity":"88%"}}]}"#
        XCTAssertEqual(BatterySampler.maximumCapacity(from: Data(report.utf8)), 88)
        for value in ["0%", "101%", "7392", "100 mAh", "Unknown"] {
            let invalid = report.replacingOccurrences(of: "88%", with: value)
            XCTAssertNil(BatterySampler.maximumCapacity(from: Data(invalid.utf8)))
        }
        XCTAssertNil(BatterySampler.maximumCapacity(from: Data(#"{"SPPowerDataType":[{"MaxCapacity":100}]}"#.utf8)))
    }
}

final class GPUProcessTests: XCTestCase {
    private func usage(pid: Int32, start: UInt64 = 1, times: [UInt64]) -> GPUSampler.ProcessUsage {
        .init(
            identity: .init(pid: pid, startedAt: start),
            creatorName: "Driver name",
            usageByAPI: ["Metal": .init(queueCount: times.count, nanoseconds: times.reduce(0, +))],
        )
    }

    func testDriverFieldsDistinguishZeroFromMissingAndAllocatedFromUsed() throws {
        XCTAssertNil(GPUSampler.memory(from: ["Alloc system memory": 4999]))
        XCTAssertEqual(GPUSampler.memory(from: ["In use system memory": 0, "Alloc system memory": 4999]), 0)
        XCTAssertNil(GPUSampler.memory(from: ["In use system memory": true]))
        XCTAssertNil(GPUSampler.memory(from: ["In use system memory": -1]))
        XCTAssertEqual(GPUSampler.accumulatedUsage([] as [[String: Any]]), [:])
        XCTAssertNil(GPUSampler.accumulatedUsage([["API": "Metal", "lastSubmittedTime": 0]]))
        XCTAssertEqual(
            GPUSampler.accumulatedUsage([
                ["API": "Metal", "accumulatedGPUTime": 300],
                ["API": "Metal", "accumulatedGPUTime": 17],
                ["API": "GL/CL", "accumulatedGPUTime": 27],
            ]),
            ["Metal": .init(queueCount: 2, nanoseconds: 317), "GL/CL": .init(queueCount: 1, nanoseconds: 27)],
        )
        let owner = try XCTUnwrap(GPUSampler.creator("pid 42, UI, Helper"))
        XCTAssertEqual(owner.pid, 42)
        XCTAssertEqual(owner.name, "UI, Helper")
        XCTAssertNil(GPUSampler.creator("pid 0, kernel_task"))
    }

    func testSumsClientDeltasByProcessAndUsesElapsedSecondsWithoutClamping() throws {
        let start = ContinuousClock.now
        var readings = GPUProcessReadings()
        let before: [UInt64: GPUSampler.ProcessUsage] = [
            1: usage(pid: 7, times: [5000, 9000]),
            2: usage(pid: 7, times: [3000]),
            3: usage(pid: 2, times: [8000]),
        ]
        let after: [UInt64: GPUSampler.ProcessUsage] = [
            1: usage(pid: 7, times: [1_000_005_000, 2_000_009_000]),
            2: usage(pid: 7, times: [2_000_003_000]),
            3: usage(pid: 2, times: [100_008_000]),
        ]
        XCTAssertEqual(readings.sample(before, at: start), .sampling)
        var lookedUp: [Int32] = []
        let result = readings.sample(after, at: start + .milliseconds(2500)) { process in
            lookedUp.append(process.pid)
            return process.pid == 7 ? "App" : ""
        }
        XCTAssertEqual(lookedUp, [7, 2])
        guard case let .ready(rows) = result else { return XCTFail("Expected measured GPU time") }
        XCTAssertEqual(rows.map(\.pid), [7, 2])
        XCTAssertEqual(rows.map(\.name), ["App", "Driver name"])
        XCTAssertEqual(try XCTUnwrap(rows.first?.rate), 2000, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(rows.last?.rate), 40, accuracy: 1e-6)
    }

    func testDiscardsReusedPIDsNewClientsQueueChangesAndCounterResets() {
        let start = ContinuousClock.now
        var readings = GPUProcessReadings()
        let before: [UInt64: GPUSampler.ProcessUsage] = [
            1: usage(pid: 1, times: [200, 100]),
            2: usage(pid: 2, times: [0]),
            3: usage(pid: 3, times: [1]),
            4: usage(pid: 4, times: [1]),
        ]
        let after: [UInt64: GPUSampler.ProcessUsage] = [
            1: usage(pid: 1, times: [1, 100]),
            2: usage(pid: 2, start: 2, times: [10_000_000]),
            3: usage(pid: 3, times: [1, 10_000_000]),
            5: usage(pid: 4, times: [10_000_000]),
        ]
        XCTAssertEqual(readings.sample(before, at: start), .sampling)
        XCTAssertEqual(readings.sample(after, at: start + .seconds(2)), .sampling)
        XCTAssertEqual(readings.sample(after, at: start + .seconds(4)), .ready([]))
        XCTAssertEqual(readings.sample(after, at: start + .seconds(20)), .sampling)
        XCTAssertEqual(readings.sample(nil, at: start + .seconds(22)), .unavailable)
        XCTAssertEqual(readings.sample([:], at: start + .seconds(24)), .sampling)
        XCTAssertEqual(readings.sample([:], at: start + .seconds(26)), .ready([]))
    }
}

final class NetworkDiagnosticsTests: XCTestCase {
    func testUsesMainConfigurationPerProtocolAndKeepsDNSOrder() {
        let reading = SystemSampler.primaryNetworkConfiguration(
            ipv4: ["Router": "192.0.2.1", "PrimaryInterface": "en5"],
            ipv6: ["Router": "fe80::1", "PrimaryInterface": "en0"],
            dns: ["ServerAddresses": ["2001:db8::53", "", "192.0.2.53", "2001:db8::53"]],
        )
        XCTAssertEqual(reading.ipv4Gateway, .init(address: "192.0.2.1", interface: "en5"))
        XCTAssertEqual(reading.ipv6Gateway, .init(address: "fe80::1", interface: "en0"))
        XCTAssertEqual(reading.dnsServers, ["2001:db8::53", "192.0.2.53"])
        let missing = SystemSampler.primaryNetworkConfiguration(ipv4: ["Router": ""], ipv6: nil, dns: nil)
        XCTAssertNil(missing.ipv4Gateway)
        XCTAssertNil(missing.ipv6Gateway)
        XCTAssertTrue(missing.dnsServers.isEmpty)
    }

    func testProxyFlagsAreIndependentAndOnlyExplicitEnablesCount() {
        XCTAssertEqual(SystemSampler.enabledProxyModes(in: [
            kSCPropNetProxiesHTTPEnable as String: 1,
            kSCPropNetProxiesHTTPSEnable as String: 0,
            kSCPropNetProxiesSOCKSEnable as String: "1",
            kSCPropNetProxiesProxyAutoConfigEnable as String: 1,
            kSCPropNetProxiesProxyAutoDiscoveryEnable as String: 2,
        ]), [.http, .pac])
    }

    func testTunnelCandidatesRequireAnActiveNamedInterfaceAndNonlocalAddress() {
        let flags = UInt32(IFF_UP | IFF_RUNNING | IFF_POINTOPOINT)
        func match(_ octets: [UInt8], name: String = "utun4", flags active: UInt32? = nil) -> Bool {
            SystemSampler.isActiveTunnelCandidate(name: name, flags: active ?? flags, address: octets)
        }
        XCTAssertTrue(match([10, 0, 0, 1]))
        XCTAssertFalse(match([169, 254, 0, 10]))
        XCTAssertFalse(match([127, 0, 0, 1]))
        XCTAssertFalse(match([10, 0, 0, 1], name: "en0"))
        XCTAssertFalse(match([10, 0, 0, 1], flags: UInt32(IFF_UP)))
        XCTAssertFalse(match([10, 0, 0, 1], name: "utunnel"))
        XCTAssertFalse(match([0xFE, 0x80] + Array(repeating: 0, count: 14)))
        XCTAssertTrue(match([0xFD, 0x12] + Array(repeating: 1, count: 14)))
    }
}

final class NetworkProcessTests: XCTestCase {
    private let header = "time,,bytes_in,bytes_out,\r\n"

    func testIgnoresFirstTotalsParsesChunkedDeltasAndKeepsClosedFlows() {
        var parser = NetworkProcessFrames()
        let start = ContinuousClock.now
        let baseline = header + "23:59:59.000001,Old.10,50000000,80000000,\r\n"
        XCTAssertEqual(parser.consume(Data(baseline.utf8), at: start), [.sampling])
        let next = start + .milliseconds(2500)
        let reversedHeader = "time,,bytes_out,bytes_in,\r\n"
        XCTAssertTrue(parser.consume(Data(reversedHeader.prefix(8).utf8), at: next).isEmpty)
        let closed = #"00:00:01.500001,"app, ""helper"".99",100,5120,"# + "\r\n"
        let active = "00:00:01.500010,com.example.10,2000,50,\r\n"
        let system = "00:00:01.500014,system.0,10000000,10000000,\r\n"
        let split = String(reversedHeader.dropFirst(8)) + closed + active + system
        XCTAssertEqual(parser.consume(Data(split.utf8), at: next), [.sampling])
        XCTAssertEqual(parser.consume(Data(header.utf8), at: next + .seconds(2)), [
            .ready(incoming: [
                .init(pid: 99, name: "app, \"helper\"", rate: 2048),
                .init(pid: 10, name: "com.example", rate: 20),
            ], outgoing: [
                .init(pid: 10, name: "com.example", rate: 800),
                .init(pid: 99, name: "app, \"helper\"", rate: 40),
            ]),
        ])
        XCTAssertEqual(parser.consume(Data(header.utf8), at: next + .seconds(4)), [.ready(incoming: [], outgoing: [])])
    }

    func testDiscardsDuplicatePIDsAndMalformedCountersRatherThanShowingZero() {
        var parser = NetworkProcessFrames()
        let start = ContinuousClock.now
        func sample(_ text: String, seconds: Int) -> [NetworkProcessRanking] {
            parser.consume(Data((header + text).utf8), at: start + .seconds(seconds))
        }
        XCTAssertEqual(sample("", seconds: 0), [.sampling])
        let duplicate = "12:00:02.0,Before.9,500,0,\n12:00:02.0001,After.9,600,0,\n"
        XCTAssertEqual(sample(duplicate, seconds: 2), [.sampling])
        XCTAssertEqual(sample("12:00:04.0,Process.9,12,-1,\n", seconds: 4), [.unavailable])
        XCTAssertEqual(sample("", seconds: 6), [.unavailable])
        XCTAssertEqual(sample("", seconds: 8), [.ready(incoming: [], outgoing: [])])
        XCTAssertEqual(parser.consume(Data(repeating: 65, count: 4097), at: start + .seconds(9)), [.unavailable])
        XCTAssertEqual(parser.consume(Data("time,,bits_in,bytes_out,\n".utf8), at: start + .seconds(10)), [.unavailable])
    }

    func testUsesSourceSamplingTimeInsteadOfDispatchJitter() throws {
        var parser = NetworkProcessFrames()
        let start = ContinuousClock.now
        _ = parser.consume(Data((header + "12:00:00.0,App.1,0,0,\n").utf8), at: start)
        _ = parser.consume(Data((header + "12:00:02.0,App.1,2000000,0,\n").utf8), at: start + .milliseconds(2200))
        let last = parser.consume(Data(header.utf8), at: start + .seconds(4)).last
        guard case let .ready(received, _)? = last else { return XCTFail("Expected valid jitter-tolerant interval") }
        XCTAssertEqual(try XCTUnwrap(received.first?.rate), 1_000_000, accuracy: 1e-6)
    }

    func testRejectsSleepGapsAndSourceTimestampsThatDisagreeWithDelivery() {
        var parser = NetworkProcessFrames()
        let start = ContinuousClock.now
        func sample(_ time: String, seconds: Int) -> [NetworkProcessRanking] {
            parser.consume(Data((header + "\(time),Active.1,100,0,\n").utf8), at: start + .seconds(seconds))
        }
        XCTAssertEqual(sample("12:00:00.0", seconds: 0), [.sampling])
        XCTAssertEqual(sample("12:00:01.0", seconds: 2), [.sampling])
        XCTAssertEqual(sample("12:00:04.0", seconds: 4), [.sampling])
        XCTAssertEqual(sample("12:00:12.0", seconds: 12), [.sampling])
        XCTAssertEqual(sample("12:00:14.0", seconds: 14), [.sampling])
        XCTAssertEqual(sample("12:00:16.0", seconds: 16), [
            .ready(incoming: [.init(pid: 1, name: "Active", rate: 50)], outgoing: []),
        ])
    }
}
