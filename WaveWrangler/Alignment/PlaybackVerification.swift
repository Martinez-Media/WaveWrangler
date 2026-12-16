import AppKit
import Foundation
import Synchronization
import WWAlignPipeline
import WWCore
import WWDecode
import WWMix
import WWSources

/// One explicit Play, never an episode-level permission cache. File events
/// accelerate invalidation; the independent clock also checks for missed events.
final class PlaybackVerification: Sendable {
    enum Level: Sendable { case poll, boundary, full }

    struct Input: Sendable {
        let access: DeviceAccessSnapshot
        let location: URL
        let snapshot: MixerSourceSnapshot
        let supplemental: Bool
        let observation: SourceChangeObservation?
    }

    let startup: ProductionPlaybackStartup
    private let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let dirty = Mutex(false)
    private let inputs = Mutex<[SourceID: Input]>([:])
    private let resolved = Mutex<(sources: [AlignmentSource], snapshots: [DeviceAccessKey: DeviceAccessSnapshot])>(([], [:]))
    private let firstDialogue = Mutex<MixerPCMWindow?>(nil)

    init(startup: ProductionPlaybackStartup) { self.startup = startup }

    func input(_ id: SourceID) -> Input? { inputs.withLock { $0[id] } }
    var recordings: [AlignmentSource] { resolved.withLock { $0.sources } }
    func setRecordings(_ sources: [AlignmentSource], snapshots: [DeviceAccessKey: DeviceAccessSnapshot]) {
        resolved.withLock { $0 = (sources, snapshots) }
    }
    func resolvedAccess(_ key: DeviceAccessKey) -> DeviceAccessSnapshot? { resolved.withLock { $0.snapshots[key] } }

    func savePrefetch(_ window: MixerPCMWindow) { firstDialogue.withLock { $0 = window } }
    func takePrefetch(_ frames: Range<Int64>) -> MixerPCMWindow? {
        firstDialogue.withLock { window in
            defer { window = nil }
            return window?.frames == frames ? window : nil
        }
    }

    func register(_ input: Input) throws {
        try inputs.withLock {
            if let prior = $0[input.snapshot.source] {
                guard prior.snapshot == input.snapshot, prior.access == input.access,
                      prior.location == input.location, prior.supplemental == input.supplemental else {
                    throw MixerFailure.staleDependencies
                }
                return
            }
            $0[input.snapshot.source] = input
        }
    }

    func finish() {
        events.continuation.finish()
        resolved.withLock { $0 = ([], [:]) }
        firstDialogue.withLock { $0 = nil }
        let observed = inputs.withLock { inputs in
            defer { inputs.removeAll() }
            return inputs.values.compactMap(\.observation)
        }
        for observation in observed { observation.cancel() }
    }

    func changed() {
        dirty.withLock { $0 = true }
        events.continuation.yield()
    }

    func consumeChange() -> Bool {
        dirty.withLock { value in
            defer { value = false }
            return value
        }
    }

    func monitor(sweepInterval: Duration = .seconds(15),
                 _ verify: @Sendable (Level) async throws -> Void) async throws {
        async let _: Void = tick()
        let notifications = await PlaybackNotifications { [weak self] in self?.changed() }
        var nextSweep = ContinuousClock.now.advanced(by: sweepInterval)
        do {
            for await _ in events.stream {
                try Task.checkCancellation()
                let full = consumeChange() || ContinuousClock.now >= nextSweep
                try await verify(full ? .full : .poll)
                if full { nextSweep = .now.advanced(by: sweepInterval) }
            }
        } catch {
            await notifications.stop()
            try Task.checkCancellation()
            throw error
        }
        await notifications.stop()
    }

    private func tick() async throws {
        while !Task.isCancelled {
            try await Task.sleep(for: .milliseconds(250))
            events.continuation.yield()
        }
    }
}

@MainActor
private final class PlaybackNotifications {
    private let active: NSObjectProtocol
    private let wake: NSObjectProtocol
    private let permissions: NSObjectProtocol

    init(refresh: @escaping @Sendable () -> Void) {
        active = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
            object: nil, queue: nil) { _ in refresh() }
        wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
            object: nil, queue: nil) { _ in refresh() }
        permissions = NotificationCenter.default.addObserver(forName: .deviceAccessDidChange,
            object: nil, queue: nil) { _ in refresh() }
    }

    func stop() {
        NotificationCenter.default.removeObserver(active)
        NSWorkspace.shared.notificationCenter.removeObserver(wake)
        NotificationCenter.default.removeObserver(permissions)
    }
}
