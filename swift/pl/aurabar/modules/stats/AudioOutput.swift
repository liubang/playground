import CoreAudio
import Darwin
import Dispatch
import Foundation
import os
import SwiftUI

struct AudioOutputDevice: Identifiable, Equatable, Sendable {
    struct ID: Hashable, Sendable {
        let object: AudioDeviceID
        let uid: String
    }

    let id: ID
    let name: String
}

/// The same HAL device can change its physical output (e.g. a headphone jack).
struct AudioOutputControlTarget: Hashable, Sendable {
    enum DataSource: Hashable, Sendable {
        case unsupported
        case selected([UInt32])
    }

    let device: AudioOutputDevice.ID
    let dataSource: DataSource
    let activationID: UUID
    let revision: UInt64
}

struct AudioOutputSnapshot: Equatable, Sendable {
    let devices: [AudioOutputDevice]
    let current: AudioOutputDevice?
    let controlTarget: AudioOutputControlTarget?
    let routeRevision: UInt64
    let canSwitch: Bool
    // A value is available only for a readable, writable output control.
    let volume: Double?
    let muted: Bool?
    let liveUpdates: Bool
}

enum AudioOutputCommand: Equatable, Sendable {
    case volume(AudioOutputControlTarget, Double)
    case mute(AudioOutputControlTarget, Bool)
}

enum AudioOutputIssue: String, Sendable {
    case deviceChanged = "音频设备已变化，请重试"
    case switchFailed = "无法切换到所选输出"
    case switchUnconfirmed = "系统未确认输出切换，请重试"
    case volumeFailed = "未能调整输出音量，请重试"
    case muteFailed = "未能更改静音状态，请重试"
    case muteUnconfirmed = "系统未确认静音状态"
}

struct AudioOutputUpdate: Sendable {
    let snapshot: AudioOutputSnapshot?
    let writeIssue: AudioOutputIssue?
}

/// A session is cancelled synchronously by the store, without waiting for HAL.
/// Bursts share one wakeup slot; topology flags and route revisions are
/// retained independently of the buffered wakeup.
final class AudioOutputDemand: Sendable {
    private struct Flags: Sendable {
        var active = true
        var topologyChanged = true
        var routeRevision: UInt64 = 0
        var serviceGeneration: UInt64 = 0
        var watchedDevice: AudioDeviceID?
    }

    let id = UUID()
    let changes: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let flags = OSAllocatedUnfairLock(initialState: Flags())

    init() {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        changes = stream
        self.continuation = continuation
    }

    var isActive: Bool {
        flags.withLock { $0.active }
    }

    var routeRevision: UInt64 {
        flags.withLock { $0.routeRevision }
    }

    fileprivate var serviceGeneration: UInt64 {
        flags.withLock { $0.serviceGeneration }
    }

    fileprivate func watchDevice(_ id: AudioDeviceID?) {
        flags.withLock { $0.watchedDevice = id }
    }

    func notify(topologyChanged: Bool, routeChanged: Bool = false, device: AudioDeviceID? = nil, serviceRestarted: Bool = false) {
        let active = flags.withLock {
            guard $0.active else { return false }
            $0.topologyChanged = $0.topologyChanged || topologyChanged || routeChanged || serviceRestarted
            if serviceRestarted {
                $0.serviceGeneration &+= 1
            }
            if serviceRestarted || (routeChanged && (device == nil || $0.watchedDevice == device)) {
                $0.routeRevision &+= 1
            }
            return true
        }
        if active {
            continuation.yield()
        }
    }

    fileprivate func takeReadStamp() -> (revision: UInt64, topologyChanged: Bool, serviceGeneration: UInt64) {
        flags.withLock {
            let stamp = ($0.routeRevision, $0.topologyChanged, $0.serviceGeneration)
            $0.topologyChanged = false
            return stamp
        }
    }

    func cancel() {
        flags.withLock { $0.active = false }
        continuation.finish()
    }
}

/// The write and lifecycle cancellation compete for one transition out of
/// pending. Once committed, the write can proceed without holding the lock.
final class AudioOutputSelectionPermit: Sendable {
    private enum State: Sendable, Equatable { case pending, committed, cancelled }

    private let state = OSAllocatedUnfairLock(initialState: State.pending)

    var isPending: Bool {
        state.withLock { $0 == .pending }
    }

    func tryCommit() -> Bool {
        transition(to: .committed)
    }

    fileprivate func cancelIfPending() -> Bool {
        transition(to: .cancelled)
    }

    private func transition(to next: State) -> Bool {
        state.withLock {
            guard $0 == .pending else { return false }
            $0 = next
            return true
        }
    }
}

/// One serial backend per store. Test doubles can stamp snapshots with the
/// demand's route revision and deliver events without touching the host's HAL.
protocol AudioOutputBackend: Sendable {
    /// Claim the permit immediately before issuing the write; skip it if the claim fails.
    func select(_ id: AudioOutputDevice.ID, permit: AudioOutputSelectionPermit) async -> AudioOutputIssue?
    func update(demand: AudioOutputDemand, command: AudioOutputCommand?) async -> AudioOutputUpdate
    func stop() async
}

// MARK: - Store

@MainActor
final class AudioOutputStore: ObservableObject {
    enum Phase: Equatable {
        case inactive, loading, unavailable
        case ready(AudioOutputSnapshot)
    }

    @Published private(set) var phase: Phase = .inactive
    @Published private(set) var issue: AudioOutputIssue?
    @Published private(set) var switchingTo: AudioOutputDevice.ID?
    @Published private(set) var isMuting = false
    @Published private var volumeDraft: Double?

    private let backend: any AudioOutputBackend
    private let confirmationTimeout: Duration
    private var demand: AudioOutputDemand?
    private var observation: Task<Void, Never>?
    private var confirmationTask: Task<Void, Never>?
    private var nextConfirmation: ContinuousClock.Instant?
    private var switchDeadline: ContinuousClock.Instant?
    private var volumeReadback: (baseline: Double, deadline: ContinuousClock.Instant)?
    private var muteConfirmation: (expected: Bool, deadline: ContinuousClock.Instant)?

    private var inFlight = false
    private var needsStop = false
    private var needsRefresh = false
    private var pendingSelection: AudioOutputDevice.ID?
    private var selectionPermit: AudioOutputSelectionPermit?
    private var pendingMute: AudioOutputCommand?
    private var pendingVolume: AudioOutputCommand?

    convenience init() {
        self.init(backend: CoreAudioOutputBackend())
    }

    init(backend: any AudioOutputBackend, confirmationTimeout: Duration = .seconds(3)) {
        self.backend = backend
        self.confirmationTimeout = confirmationTimeout
    }

    deinit {
        _ = selectionPermit?.cancelIfPending()
        demand?.cancel()
        observation?.cancel()
        confirmationTask?.cancel()
        let stopPending = needsStop
        if demand != nil || stopPending {
            let backend = backend
            Task { await backend.stop() }
        }
    }

    var snapshot: AudioOutputSnapshot? {
        guard case let .ready(snapshot) = phase else { return nil }
        return snapshot
    }

    var volume: Double? {
        volumeDraft ?? snapshot?.volume
    }

    fileprivate var activationID: UUID? {
        demand?.id
    }

    func setActive(_ active: Bool, finishPendingSelection: Bool = true) {
        // Closing the card stops observation, not the selection or its confirmation.
        // Sleep and termination can still revoke an uncommitted selection while hidden.
        let cancelledSelection: Bool
        if !active, !finishPendingSelection {
            let wasQueued = pendingSelection != nil
            pendingSelection = nil
            let revoked = selectionPermit?.cancelIfPending() ?? false
            cancelledSelection = wasQueued || revoked
        } else {
            cancelledSelection = false
        }
        guard active != (demand != nil) else {
            if cancelledSelection {
                finishSwitch(nil)
            }
            return
        }
        if active {
            let demand = AudioOutputDemand()
            self.demand = demand
            phase = .loading
            needsRefresh = true
            observation = Task { [weak self] in
                for await _ in demand.changes {
                    guard !Task.isCancelled, let self, self.demand === demand else { return }
                    needsRefresh = true
                    pump()
                }
            }
        } else {
            demand?.cancel()
            demand = nil
            observation?.cancel()
            observation = nil
            needsStop = true
            needsRefresh = false
            discardControls()
            if cancelledSelection {
                finishSwitch(nil)
            } else if issue != nil {
                issue = nil
            }
            scheduleConfirmationRead()
            phase = .inactive
        }
        pump()
    }

    func refresh() {
        guard let demand else { return }
        issue = nil
        if phase == .unavailable {
            phase = .loading
        }
        demand.notify(topologyChanged: true)
    }

    func select(_ id: AudioOutputDevice.ID) {
        guard demand != nil, switchingTo == nil, let snapshot, snapshot.canSwitch,
              snapshot.current?.id != id, snapshot.devices.contains(where: { $0.id == id })
        else { return }
        discardControls()
        issue = nil
        switchingTo = id
        pendingSelection = id
        pump()
    }

    func setVolume(_ value: Double, for target: AudioOutputControlTarget) {
        guard let demand, target.activationID == demand.id, target.revision == demand.routeRevision,
              switchingTo == nil, snapshot?.controlTarget == target,
              snapshot?.volume != nil, value.isFinite
        else { return }
        let level = min(1, max(0, value))
        guard volume != level else { return }
        if issue != nil {
            issue = nil
        }
        volumeDraft = level
        volumeReadback = nil
        pendingVolume = .volume(target, level)
        pump()
    }

    func toggleMute(for target: AudioOutputControlTarget) {
        guard let demand, target.activationID == demand.id, target.revision == demand.routeRevision,
              switchingTo == nil, !isMuting, snapshot?.controlTarget == target,
              let muted = snapshot?.muted
        else { return }
        issue = nil
        isMuting = true
        pendingMute = .mute(target, !muted)
        pump()
    }

    private func clearVolume() {
        pendingVolume = nil
        volumeReadback = nil
        if volumeDraft != nil {
            volumeDraft = nil
        }
    }

    private func clearMute() {
        pendingMute = nil
        muteConfirmation = nil
        if isMuting {
            isMuting = false
        }
    }

    private func discardControls() {
        clearVolume()
        clearMute()
    }

    private func pump() {
        // Do not release this slot on close or sleep: a synchronous HAL call
        // may still be finishing. Pending input occupies fixed slots, not tasks.
        guard !inFlight else { return }
        // A chosen output does not need listeners; don't put its write behind teardown.
        if let id = pendingSelection {
            pendingSelection = nil
            inFlight = true
            let permit = AudioOutputSelectionPermit()
            selectionPermit = permit
            Task { [backend, weak self] in
                let issue = await backend.select(id, permit: permit)
                guard let self else { return }
                selectionPermit = nil
                inFlight = false
                if switchingTo == id {
                    if let issue {
                        finishSwitch(issue)
                    } else {
                        switchDeadline = .now + confirmationTimeout
                    }
                    if self.demand != nil {
                        needsRefresh = true
                    }
                }
                pump()
            }
            return
        }
        if needsStop {
            needsStop = false
            inFlight = true
            Task { [backend, weak self] in
                await backend.stop()
                guard let self else { return }
                inFlight = false
                pump()
            }
            return
        }
        guard let demand else { return }
        let command = pendingMute ?? pendingVolume
        guard command != nil || needsRefresh else { return }
        if pendingMute != nil {
            pendingMute = nil
        } else {
            pendingVolume = nil
        }
        needsRefresh = false // Every command also reads back the current state.
        inFlight = true
        Task { [backend, weak self] in
            let startedAt = ContinuousClock.now
            let result = await backend.update(demand: demand, command: command)
            self?.receive(result, command: command, demand: demand, startedAt: startedAt)
        }
    }

    private func receive(
        _ result: AudioOutputUpdate, command: AudioOutputCommand?,
        demand: AudioOutputDemand, startedAt: ContinuousClock.Instant,
    ) {
        defer {
            inFlight = false
            scheduleConfirmationRead()
            pump()
        }
        guard self.demand === demand else { return }

        let previous = snapshot
        let fresh = result.snapshot.flatMap { $0.routeRevision == demand.routeRevision ? $0 : nil }
        let staleRoute = result.snapshot != nil && fresh == nil
        if staleRoute {
            needsRefresh = true
        }
        if fresh?.controlTarget != previous?.controlTarget {
            discardControls()
        }
        let next = staleRoute ? Phase.loading : (fresh.map(Phase.ready) ?? .unavailable)
        if phase != next {
            phase = next
        }

        let deadline = ContinuousClock.now + confirmationTimeout
        switch command {
        case let .volume(target, _)? where pendingVolume == nil && switchingTo == nil:
            if let issue = result.writeIssue {
                clearVolume()
                self.issue = issue
            } else if fresh?.controlTarget == target, volumeDraft != nil, let baseline = previous?.volume {
                volumeReadback = (baseline: baseline, deadline: deadline)
            }
        case let .mute(target, value)? where switchingTo == nil:
            if let issue = result.writeIssue {
                clearMute()
                self.issue = issue
            } else if fresh?.controlTarget == target, isMuting {
                muteConfirmation = (expected: value, deadline: deadline)
            }
        default: break
        }
        if let actual = fresh?.volume {
            // A successful write can round to any supported step, even the old
            // level. Keep the draft until a changed value or the final read.
            if let readback = volumeReadback, actual != readback.baseline || startedAt >= readback.deadline {
                clearVolume()
            }
        } else {
            clearVolume()
        }
        if let actual = fresh?.muted {
            if let confirmation = muteConfirmation {
                if actual == confirmation.expected {
                    clearMute()
                } else if startedAt >= confirmation.deadline {
                    clearMute()
                    issue = .muteUnconfirmed
                }
            }
        } else {
            clearMute()
        }
        if let target = switchingTo, let switchDeadline {
            if fresh?.current?.id == target {
                finishSwitch(nil)
            } else if startedAt >= switchDeadline, !staleRoute {
                let present = fresh?.devices.contains { $0.id == target }
                finishSwitch(present == false ? .deviceChanged : .switchUnconfirmed)
            }
        }
    }

    private func scheduleConfirmationRead() {
        // While hidden, keep the switch deadline but wait for reopening to
        // read back the route. The timer only requests reads while visible.
        let deadlines = [switchDeadline, volumeReadback?.deadline, muteConfirmation?.deadline]
        let deadline = demand == nil ? nil : deadlines.compactMap(\.self).min()
        guard deadline != nextConfirmation else { return }
        confirmationTask?.cancel()
        nextConfirmation = deadline
        confirmationTask = deadline.map { deadline in
            Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard !Task.isCancelled, let self, demand != nil else { return }
                nextConfirmation = nil
                confirmationTask = nil
                needsRefresh = true
                pump()
            }
        }
    }

    private func finishSwitch(_ issue: AudioOutputIssue?) {
        switchDeadline = nil
        switchingTo = nil
        self.issue = issue
    }
}

// MARK: - CoreAudio HAL

/// All HAL calls (including listener registration) run on this dedicated
/// serial queue, not on the main actor or the cooperative executor.
private actor CoreAudioOutputBackend: AudioOutputBackend {
    private nonisolated let queue = DispatchSerialQueue(label: "AuraBar.audio-output", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    private var listeners: AudioHALListeners?
    private var catalog: [AudioOutputDevice]?
    private var catalogProperties: Set<AudioHALProperty> = []
    private var watchedDevice: AudioOutputDevice.ID?
    private var serviceGeneration: UInt64 = 0
    private var channelBalance: (
        device: AudioOutputDevice.ID, source: AudioOutputControlTarget.DataSource,
        properties: [AudioHALProperty], ratios: [Float32],
    )?

    func update(demand: AudioOutputDemand, command: AudioOutputCommand?) async -> AudioOutputUpdate {
        guard demand.isActive else { return AudioOutputUpdate(snapshot: nil, writeIssue: nil) }
        if listeners?.demand !== demand {
            reset()
            listeners = AudioHALListeners(demand: demand, queue: queue)
        }
        let issue = command.flatMap { apply($0, demand: demand) }
        let snapshot = demand.isActive ? listeners.flatMap { readSnapshot($0) } : nil
        if !demand.isActive {
            reset()
        }
        return AudioOutputUpdate(snapshot: snapshot, writeIssue: issue)
    }

    func select(_ id: AudioOutputDevice.ID, permit: AudioOutputSelectionPermit) async -> AudioOutputIssue? {
        guard permit.isPending else { return nil }
        catalog = nil
        guard Self.isEligible(id.object), Self.uid(id.object) == id.uid else { return .deviceChanged }
        if AudioHALProperty.defaultOutput.read(AudioDeviceID(0)) == id.object {
            return nil
        }
        // The independent system sound-effects output is deliberately untouched.
        guard AudioHALProperty.defaultOutput.isSettable else { return .switchFailed }
        guard Self.uid(id.object) == id.uid else { return .deviceChanged }
        guard permit.tryCommit() else { return nil }
        return AudioHALProperty.defaultOutput.set(id.object) ? nil : .switchFailed
    }

    func stop() async {
        reset()
    }

    private func reset() {
        listeners?.stop()
        listeners = nil
        catalog = nil
        catalogProperties = []
        watchedDevice = nil
        serviceGeneration = 0
    }

    private func readSnapshot(_ listeners: AudioHALListeners) -> AudioOutputSnapshot? {
        let system: Set<AudioHALProperty> = [.deviceList, .defaultOutput, .serviceRestarted]
        let demand = listeners.demand
        // A route can change while HAL is answering multiple property queries.
        for _ in 0 ..< 2 {
            let (routeRevision, topologyChanged, generation) = demand.takeReadStamp()
            guard demand.isActive else { break }
            if serviceGeneration != generation {
                listeners.removeStale(keeping: [])
                serviceGeneration = generation
                channelBalance = nil
                catalog = nil
                catalogProperties = []
                watchedDevice = nil
                demand.watchDevice(nil)
            }
            // Subscribe before reading or reusing the catalog. A restored listener
            // cannot replay device changes that happened while it was missing.
            let missingCatalogListeners = system.union(catalogProperties).subtracting(listeners.registered)
            listeners.add(missingCatalogListeners)
            let recoveredCatalogListener = !missingCatalogListeners.isDisjoint(with: listeners.registered)
            let defaultID = AudioHALProperty.defaultOutput.read(AudioDeviceID(0))
            let unexpectedDefault = defaultID.map { $0 != kAudioObjectUnknown && watchedDevice?.object != $0 } ?? false
            if catalog == nil || topologyChanged || unexpectedDefault || recoveredCatalogListener {
                readCatalog(listeners)
            }
            guard let devices = catalog, demand.isActive, defaultID != nil || devices.isEmpty else { break }
            let current = defaultID.flatMap { id in
                devices.first { $0.id.object == id } ?? Self.readDevice(id)
            }
            let catalogObserved = system.union(catalogProperties)
            if watchedDevice != current?.id {
                watchedDevice = current?.id
                demand.watchDevice(current?.id.object)
                listeners.removeStale(keeping: catalogObserved)
            }
            let topology = Set(current.map { Self.topologyProperties($0.id.object).filter(\.exists) } ?? [])
            // Catalog listeners are attempted before their corresponding reads, never after.
            listeners.add(topology.subtracting(catalogObserved))
            let target = current.flatMap { device in
                Self.dataSource(for: device.id.object).map {
                    AudioOutputControlTarget(device: device.id, dataSource: $0, activationID: demand.id, revision: routeRevision)
                }
            }
            let controls = target.map { AudioHALControls($0.device.object) }
            let controlProperties = Set(controls?.volume ?? []).union(controls?.mute ?? [])
            let observed = catalogObserved.union(topology).union(controlProperties)
            listeners.removeStale(keeping: observed)
            listeners.add(controlProperties)
            let volume = controls.flatMap { $0.volumeValues?.max() }.map { Double($0) }
            let muted = controls?.muted
            let canSwitch = AudioHALProperty.defaultOutput.isSettable
            guard AudioHALProperty.defaultOutput.read(AudioDeviceID(0)) == defaultID,
                  current.map({ Self.uid($0.id.object) == $0.id.uid }) ?? true,
                  target.map({ Self.dataSource(for: $0.device.object) == $0.dataSource }) ?? true
            else {
                catalog = nil
                continue
            }
            return AudioOutputSnapshot(
                devices: devices, current: current, controlTarget: target, routeRevision: routeRevision,
                canSwitch: canSwitch, volume: volume, muted: muted,
                liveUpdates: observed.isSubset(of: listeners.registered) && (current == nil || target != nil),
            )
        }
        listeners.removeStale(keeping: system)
        catalog = nil
        catalogProperties = []
        watchedDevice = nil
        demand.watchDevice(nil)
        return nil
    }

    private func apply(_ command: AudioOutputCommand, demand: AudioOutputDemand) -> AudioOutputIssue? {
        guard demand.isActive else { return nil }
        switch command {
        case let .volume(target, value):
            guard let controls = currentControls(for: target, demand: demand) else { return .deviceChanged }
            guard let values = controls.volumeValues, let peak = values.max(), value.isFinite
            else { return .volumeFailed }
            let level = Float32(min(1, max(0, value)))
            let ratios: [Float32]
            if peak > 0 {
                ratios = values.map { $0 / peak }
                if values.count > 1 {
                    channelBalance = (target.device, target.dataSource, controls.volume, ratios)
                }
            } else if let balance = channelBalance, balance.device == target.device,
                      balance.source == target.dataSource, balance.properties == controls.volume
            {
                // Zero cannot encode balance. Retain one entry across panel sessions.
                ratios = balance.ratios
            } else {
                ratios = Array(repeating: 1, count: values.count)
            }
            let levels = ratios.map { level * $0 }
            return write(controls.volume, values: levels, to: target, demand: demand, failure: .volumeFailed)
        case let .mute(target, muted):
            guard let controls = currentControls(for: target, demand: demand) else { return .deviceChanged }
            guard controls.muted != nil else { return .muteFailed }
            let values = Array(repeating: UInt32(muted ? 1 : 0), count: controls.mute.count)
            return write(controls.mute, values: values, to: target, demand: demand, failure: .muteFailed)
        }
    }

    private func currentControls(for target: AudioOutputControlTarget, demand: AudioOutputDemand) -> AudioHALControls? {
        guard demand.isActive, target.activationID == demand.id,
              target.revision == demand.routeRevision, Self.isCurrent(target)
        else {
            catalog = nil
            channelBalance = nil
            return nil
        }
        return AudioHALControls(target.device.object)
    }

    private func write(
        _ properties: [AudioHALProperty], values: [some Any], to target: AudioOutputControlTarget,
        demand: AudioOutputDemand, failure: AudioOutputIssue,
    ) -> AudioOutputIssue? {
        for (property, value) in zip(properties, values) {
            guard demand.isActive else { return nil }
            // An old control must never be redirected to the new default.
            guard Self.isCurrent(target), demand.isActive, target.revision == demand.routeRevision else {
                catalog = nil
                channelBalance = nil
                return .deviceChanged
            }
            guard property.set(value) else { return failure }
        }
        return nil
    }

    private static func isCurrent(_ target: AudioOutputControlTarget) -> Bool {
        let id = target.device
        return uid(id.object) == id.uid && dataSource(for: id.object) == target.dataSource
            && AudioHALProperty.defaultOutput.read(AudioDeviceID(0)) == id.object
    }

    private static func dataSource(for id: AudioDeviceID) -> AudioOutputControlTarget.DataSource? {
        let property = AudioHALProperty.dataSource(id)
        guard property.exists else { return .unsupported }
        guard let sources = property.uint32Values() else { return nil }
        return .selected(sources.sorted())
    }

    private static let canBeDefault = kAudioDevicePropertyDeviceCanBeDefaultDevice

    private static func uid(_ id: AudioDeviceID) -> String? {
        AudioHALProperty(id, kAudioDevicePropertyDeviceUID).string()
    }

    private static func isEligible(_ id: AudioDeviceID) -> Bool {
        let hidden = AudioHALProperty(id, kAudioDevicePropertyIsHidden)
        let streams = AudioHALProperty(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        let eligible = AudioHALProperty(id, canBeDefault, scope: kAudioObjectPropertyScopeOutput)
        return AudioHALProperty(id, kAudioDevicePropertyDeviceIsAlive).read(UInt32(0)) == 1
            && (!hidden.exists || hidden.read(UInt32(0)) == 0)
            && eligible.read(UInt32(0)) == 1
            && (streams.dataSize ?? 0) >= MemoryLayout<AudioStreamID>.size
    }

    private func readCatalog(_ listeners: AudioHALListeners) {
        guard let ids = AudioHALProperty.deviceList.objectIDs() else {
            catalog = nil
            return
        }
        var devices: [AudioOutputDevice] = []
        var properties: Set<AudioHALProperty> = []
        for id in Set(ids) {
            guard listeners.demand.isActive else { return }
            // Watch ineligible devices too: their streams can change without
            // a device-list event, and make them valid outputs.
            let observed = Set(Self.catalogProperties(for: id).filter(\.exists))
            listeners.add(observed)
            properties.formUnion(observed)
            if Self.isEligible(id), let device = Self.readDevice(id) {
                devices.append(device)
            }
        }
        catalogProperties = properties
        catalog = devices.sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id.object < rhs.id.object : order == .orderedAscending
        }
    }

    private static func readDevice(_ id: AudioDeviceID) -> AudioOutputDevice? {
        guard id != kAudioObjectUnknown, let uid = uid(id) else { return nil }
        let name = AudioHALProperty(id, kAudioObjectPropertyName).string() ?? "未命名音频设备"
        return AudioOutputDevice(id: .init(object: id, uid: uid), name: name)
    }

    private static func catalogProperties(for id: AudioDeviceID) -> [AudioHALProperty] {
        [
            .init(id, kAudioObjectPropertyName),
            .init(id, kAudioDevicePropertyDeviceIsAlive),
            .init(id, kAudioDevicePropertyIsHidden),
            .init(id, canBeDefault, scope: kAudioObjectPropertyScopeOutput),
            .init(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput),
        ]
    }

    private static func topologyProperties(_ id: AudioDeviceID) -> [AudioHALProperty] {
        catalogProperties(for: id) + [
            .init(id, kAudioObjectPropertyControlList),
            .init(id, kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput),
            .dataSource(id),
        ]
    }
}

private struct AudioHALControls {
    let volume: [AudioHALProperty]
    let mute: [AudioHALProperty]

    init(_ id: AudioDeviceID) {
        let volumeMain = AudioHALProperty(id, kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput)
        let muteMain = AudioHALProperty(id, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput)
        let hasMainVolume = volumeMain.isSettable
        let hasMainMute = muteMain.isSettable
        let channels = hasMainVolume && hasMainMute ? [] : Self.channels(id)
        volume = hasMainVolume ? [volumeMain] : Self.channelControls(volumeMain, channels: channels)
        mute = hasMainMute ? [muteMain] : Self.channelControls(muteMain, channels: channels)
    }

    var volumeValues: [Float32]? {
        let values = volume.compactMap { $0.read(Float32(0)) }
        guard !values.isEmpty, values.count == volume.count,
              values.allSatisfy({ $0.isFinite && (0 ... 1).contains($0) })
        else { return nil }
        return values
    }

    var muted: Bool? {
        let values = mute.compactMap { $0.read(UInt32(0)) }
        guard !values.isEmpty, values.count == mute.count else { return nil }
        return values.allSatisfy { $0 != 0 }
    }

    private static func channelControls(_ main: AudioHALProperty, channels: [UInt32]) -> [AudioHALProperty] {
        let properties = channels.map { AudioHALProperty(main.object, main.selector, scope: main.scope, element: $0) }
        // A partial set of channel controls is not a device-wide control.
        return properties.allSatisfy(\.isSettable) ? properties : []
    }

    private static func channels(_ id: AudioDeviceID) -> [UInt32] {
        let streamProperty = AudioHALProperty(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        guard let streams = streamProperty.objectIDs() else { return [] }
        var elements: Set<UInt32> = []
        for stream in streams {
            let streamFormat = AudioHALProperty(stream, kAudioStreamPropertyVirtualFormat)
            guard let start = AudioHALProperty(stream, kAudioStreamPropertyStartingChannel).read(UInt32(0)), start > 0,
                  let format = streamFormat.read(AudioStreamBasicDescription()),
                  format.mChannelsPerFrame <= 4096 - UInt32(elements.count)
            else { return [] }
            let (end, overflow) = start.addingReportingOverflow(format.mChannelsPerFrame)
            guard !overflow else { return [] }
            elements.formUnion(start ..< end)
        }
        return elements.sorted()
    }
}

private struct AudioHALProperty: Hashable, Sendable {
    static let deviceList = Self(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
    static let defaultOutput = Self(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
    static let serviceRestarted = Self(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyServiceRestarted)

    static func dataSource(_ id: AudioDeviceID) -> Self {
        Self(id, kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput)
    }

    let object: AudioObjectID
    let selector: AudioObjectPropertySelector
    let scope: AudioObjectPropertyScope
    let element: AudioObjectPropertyElement

    init(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
    ) {
        self.object = object
        self.selector = selector
        self.scope = scope
        self.element = element
    }

    var address: AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: scope, mElement: element)
    }

    var exists: Bool {
        var address = address
        return AudioObjectHasProperty(object, &address)
    }

    var isSettable: Bool {
        var address = address
        var writable = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(object, &address, &writable) == kAudioHardwareNoError && writable.boolValue
    }

    var dataSize: Int? {
        var address = address
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == kAudioHardwareNoError ? Int(size) : nil
    }

    func read<Value>(_ initial: Value) -> Value? {
        var address = address
        var value = initial
        let expected = UInt32(MemoryLayout<Value>.size)
        var size = expected
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, UnsafeMutableRawPointer($0))
        }
        return status == kAudioHardwareNoError && size == expected ? value : nil
    }

    func set<Value>(_ value: Value) -> Bool {
        var address = address
        let size = UInt32(MemoryLayout<Value>.size)
        return withUnsafePointer(to: value) {
            AudioObjectSetPropertyData(object, &address, 0, nil, size, UnsafeRawPointer($0)) == kAudioHardwareNoError
        }
    }

    func string() -> String? {
        guard let result = read(Unmanaged<CFString>?.none), let result else { return nil }
        let text = result.takeRetainedValue() as String
        return text.isEmpty ? nil : text
    }

    func objectIDs() -> [AudioObjectID]? {
        uint32Values()?.filter { $0 != kAudioObjectUnknown }
    }

    func uint32Values() -> [UInt32]? {
        var address = address
        let stride = MemoryLayout<UInt32>.stride
        // HAL can change an array between the size query and the read.
        for _ in 0 ..< 2 {
            guard let capacity = dataSize, capacity.isMultiple(of: stride), capacity / stride <= 65536 else { return nil }
            if capacity == 0 {
                return []
            }
            var values = Array(repeating: UInt32(0), count: capacity / stride)
            var size = UInt32(capacity)
            let status = values.withUnsafeMutableBytes { bytes in
                guard let base = bytes.baseAddress else { return kAudioHardwareBadPropertySizeError }
                return AudioObjectGetPropertyData(object, &address, 0, nil, &size, base)
            }
            let count = Int(size) / stride
            if status == kAudioHardwareNoError, Int(size).isMultiple(of: stride), count <= values.count {
                return Array(values.prefix(count))
            }
        }
        return nil
    }
}

/// The C listener's context is an opaque registry key, never a dereferenced
/// pointer. Late callbacks after removal therefore cannot access freed memory.
private final class AudioHALListeners {
    private struct Registry: Sendable {
        var next: UInt = 0
        var demands: [UInt: AudioOutputDemand] = [:]
    }

    private static let registry = OSAllocatedUnfairLock(initialState: Registry())
    private static let changed: AudioObjectPropertyListenerProc = { object, count, addresses, context in
        let key = UInt(bitPattern: context)
        guard let demand = AudioHALListeners.registry.withLock({ $0.demands[key] }) else { return kAudioHardwareNoError }
        var topologyChanged = false
        var routeChanged = false
        var serviceRestarted = false
        for address in UnsafeBufferPointer(start: addresses, count: Int(count)) {
            switch address.mSelector {
            case kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute:
                break
            case kAudioHardwarePropertyServiceRestarted:
                serviceRestarted = true
            case kAudioHardwarePropertyDefaultOutputDevice, kAudioDevicePropertyDataSource,
                 kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyStreams,
                 kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyControlList:
                routeChanged = true
            default:
                topologyChanged = true
            }
        }
        demand.notify(
            topologyChanged: topologyChanged, routeChanged: routeChanged,
            device: object == AudioObjectID(kAudioObjectSystemObject) ? nil : object, serviceRestarted: serviceRestarted,
        )
        return kAudioHardwareNoError
    }

    let demand: AudioOutputDemand
    private let queue: DispatchQueue
    private let key: UInt
    private(set) var registered: Set<AudioHALProperty> = []

    init(demand: AudioOutputDemand, queue: DispatchQueue) {
        self.demand = demand
        self.queue = queue
        key = Self.registry.withLock {
            $0.next += 1
            let key = $0.next
            $0.demands[key] = demand
            return key
        }
    }

    deinit {
        let key = self.key
        let registered = self.registered
        Self.forget(key)
        if !registered.isEmpty {
            queue.async { AudioHALListeners.remove(registered, key: key) }
        }
    }

    func add(_ properties: Set<AudioHALProperty>) {
        let context = UnsafeMutableRawPointer(bitPattern: key)
        for property in properties.subtracting(registered) {
            guard demand.isActive else { return }
            var address = property.address
            if AudioObjectAddPropertyListener(property.object, &address, Self.changed, context) == kAudioHardwareNoError {
                registered.insert(property)
            }
        }
    }

    func removeStale(keeping desired: Set<AudioHALProperty>) {
        let stale = registered.subtracting(desired)
        Self.remove(stale, key: key)
        registered.subtract(stale)
    }

    func stop() {
        Self.forget(key)
        Self.remove(registered, key: key)
        registered.removeAll()
    }

    private static func forget(_ key: UInt) {
        _ = registry.withLock { $0.demands.removeValue(forKey: key) }
    }

    private static func remove(_ properties: Set<AudioHALProperty>, key: UInt) {
        let context = UnsafeMutableRawPointer(bitPattern: key)
        for property in properties {
            var address = property.address
            _ = AudioObjectRemovePropertyListener(property.object, &address, changed, context)
        }
    }
}

// MARK: - Overview audio row

@MainActor
struct OverviewAudioRow: View {
    @ObservedObject var store: AudioOutputStore
    @Environment(\.theme) private var theme
    /// The popover host may retain this view between openings. A new audio
    /// session should always start with the device picker, not the slider.
    @State private var expandedActivation: UUID?

    var body: some View {
        let snapshot = store.snapshot
        let target = snapshot.flatMap { $0.volume != nil || $0.muted != nil ? $0.controlTarget : nil }
        let activation = store.activationID
        let isExpanded = activation != nil && expandedActivation == activation
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                PanelSymbolBadge(symbol: "speaker.wave.2", color: theme.accent, size: OverviewMetrics.controlHeight)
                Text("音频输出").font(PanelTypography.label).fixedSize()
                Spacer(minLength: 0)
                route
                if target != nil, let activation {
                    let control = snapshot?.volume == nil ? "静音" : "音量"
                    let title = snapshot?.muted == true ? "已静音" : control
                    PanelDisclosureButton(
                        title: title,
                        expandedTitle: title,
                        isExpanded: Binding(
                            get: { expandedActivation == activation },
                            set: { expandedActivation = $0 ? activation : nil },
                        ),
                        compact: false,
                    )
                    .fixedSize()
                    .disabled(store.switchingTo != nil)
                    .help(isExpanded ? "收起\(control)控制" : "展开\(control)控制")
                }
            }
            .frame(minHeight: OverviewMetrics.controlHeight)
            if isExpanded, let target, store.switchingTo == nil {
                PanelRule()
                controls(for: target, muted: snapshot?.muted)
            }
            if let issue = store.issue {
                Label(issue.rawValue, systemImage: "exclamationmark.circle")
                    .font(PanelTypography.caption)
                    .foregroundStyle(theme.textInk(theme.warning, on: theme.cardBackground))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let snapshot, !snapshot.liveUpdates, store.switchingTo == nil {
                retryRow("未能订阅部分音频变化", action: "刷新")
            }
        }
    }

    @ViewBuilder
    private var route: some View {
        switch store.phase {
        case .inactive:
            note("未开启监听")
        case .loading:
            note("读取中…")
            ProgressView().controlSize(.small).accessibilityHidden(true)
        case .unavailable:
            if store.switchingTo != nil {
                note("正在确认输出切换…")
                ProgressView().controlSize(.small).accessibilityHidden(true)
            } else {
                note("无法读取输出")
                Button("重试", action: store.refresh)
                    .buttonStyle(.hoverablePlain)
                    .font(PanelTypography.caption)
                    .accessibilityLabel("重新读取音频输出")
            }
        case let .ready(snapshot):
            if let target = store.switchingTo {
                let name = snapshot.devices.first(where: { $0.id == target })?.name
                let message = name.map { "正在切换至 \($0)…" } ?? "正在切换…"
                note(message).lineLimit(1).help(message)
                ProgressView().controlSize(.small).accessibilityHidden(true)
            } else {
                let name = snapshot.current?.name ?? (snapshot.devices.isEmpty ? "没有可用的输出设备" : "未检测到当前输出")
                if let activation = store.activationID, snapshot.canSwitch,
                   snapshot.devices.contains(where: { $0.id != snapshot.current?.id })
                {
                    deviceMenu(snapshot, name: name, activation: activation)
                } else {
                    deviceName(name)
                        .help(!snapshot.canSwitch && !snapshot.devices.isEmpty ? "\(name) · 系统当前不允许切换输出" : name)
                        .accessibilityLabel("当前音频输出")
                        .accessibilityValue(Text(name))
                }
            }
        }
    }

    private func deviceMenu(_ snapshot: AudioOutputSnapshot, name: String, activation: UUID) -> some View {
        Menu {
            ForEach(snapshot.devices) { device in
                let title = device.name.count > 40 ? String(device.name.prefix(39)) + "…" : device.name
                Button {
                    if store.activationID == activation {
                        store.select(device.id)
                    }
                } label: {
                    if device.id == snapshot.current?.id {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }
                .accessibilityLabel(Text(device.name))
                .disabled(device.id == snapshot.current?.id)
            }
        } label: {
            OverviewMenuLabel(title: name)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .menuOrder(.fixed)
        .help(name)
        .accessibilityLabel("切换音频输出")
        .accessibilityValue(Text(name))
    }

    private func deviceName(_ name: String) -> some View {
        Text(name)
            .font(PanelTypography.label)
            .foregroundStyle(theme.textPrimary)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private func controls(for target: AudioOutputControlTarget, muted: Bool?) -> some View {
        HStack(spacing: 8) {
            if let muted {
                let title = muted ? "取消静音" : "静音"
                Button {
                    store.toggleMute(for: target)
                } label: {
                    Image(systemName: muted ? "speaker.slash" : "speaker.wave.2")
                        .font(PanelTypography.label)
                        .foregroundStyle(theme.textPrimary)
                        .frame(minWidth: 22, minHeight: 22)
                }
                .buttonStyle(.hoverablePlain)
                .disabled(store.isMuting)
                .help(title)
                .accessibilityLabel(Text(title))
                .accessibilityValue(Text(muted ? "已静音" : "未静音"))
            }
            if let volume = store.volume {
                let percent = "\(Int((volume * 100).rounded()))%"
                Slider(value: Binding<Double>(
                    get: {
                        guard store.snapshot?.controlTarget == target else { return volume }
                        return store.volume ?? volume
                    },
                    set: { store.setVolume($0, for: target) },
                ), in: 0 ... 1)
                    .tint(theme.markInk(theme.accent))
                    .accessibilityLabel("输出音量")
                    .accessibilityValue(Text(percent))
                Text(percent)
                    .font(PanelTypography.rowValue)
                    .foregroundStyle(theme.textSecondary)
                    .frame(minWidth: 36, alignment: .trailing)
                    .accessibilityHidden(true)
            } else {
                note("音量由设备控制")
            }
        }
        .id(target)
    }

    private func retryRow(_ message: String, action: String) -> some View {
        HStack(spacing: 6) {
            note(message)
            Spacer(minLength: 0)
            Button(action, action: store.refresh)
                .buttonStyle(.hoverablePlain)
                .font(PanelTypography.caption)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(PanelTypography.caption)
            .foregroundStyle(theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
