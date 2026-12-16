import AVFAudio
import Darwin
import Foundation
import Synchronization
import WWAlignPipeline
import WWCore
import WWMix

struct AlignmentAudioClip: Sendable {
    var sampleRate: Double
    var samples: [Float]
    var channelCount: Int = 1
    var sourceChannel: Int?
    var sourceChannelCount: Int?

    var duration: Double { Double(samples.count) / Double(channelCount) / sampleRate }

    func makeFormat() throws -> AVAudioFormat {
        guard !samples.isEmpty, sampleRate.isFinite, sampleRate > 0,
              channelCount > 0, channelCount <= Int(AVAudioChannelCount.max),
              samples.count.isMultiple(of: channelCount),
              let format = AVAudioFormat(
                  standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channelCount)
              )
        else { throw CocoaError(.fileReadCorruptFile) }
        return format
    }
}

struct AlignmentPlaybackSnapshot: Sendable {
    var linearClock: AlignmentPlaybackClock?
    var programTimeline = PlaybackProgramTimeline()
    var failure: AlignmentTransportFailure?
    var sourceMeters = MixerConsoleSnapshot()

    var clock: AlignmentPlaybackClock? {
        guard var result = linearClock else { return nil }
        result.programTimeline = programTimeline
        return result
    }
}

enum AlignmentPlaybackWatchdog {
    static func delay(bufferedSeconds: Double?) -> Double {
        guard let bufferedSeconds, bufferedSeconds.isFinite else { return 0.005 }
        let lowWater = Double(MixerLiveTiming.refillLowWaterFrames) / Double(MixerRecipe.sampleRate)
        let boundary = bufferedSeconds > lowWater ? bufferedSeconds - lowWater : bufferedSeconds - 0.005
        return min(0.05, max(0.005, boundary))
    }
}

private final class AlignmentPlaybackSnapshotStore: Sendable {
    private let state = Mutex(AlignmentPlaybackSnapshot())
    var value: AlignmentPlaybackSnapshot { state.withLock { $0 } }
    func publish(_ snapshot: AlignmentPlaybackSnapshot) { state.withLock { $0 = snapshot } }
}

/// Device scheduling stays monotonic; only the displayed program position wraps.
struct PlaybackProgramTimeline: Sendable {
    struct Segment: Sendable {
        let playbackFrame: Int64
        let programFrame: Int64
    }
    private(set) var segments: [Segment] = []

    mutating func append(_ segment: Segment, heardFrame: Int64?) {
        if let last = segments.last,
           last.programFrame - last.playbackFrame == segment.programFrame - segment.playbackFrame { return }
        segments.append(segment)
        if let heardFrame, let index = segments.lastIndex(where: { $0.playbackFrame <= heardFrame }), index > 0 {
            segments.removeFirst(index)
        }
    }

    func programSeconds(at playbackSeconds: Double) -> Double {
        let frame = playbackSeconds * Double(MixerRecipe.sampleRate)
        guard let segment = segments.last(where: { Double($0.playbackFrame) <= frame }) else { return playbackSeconds }
        return playbackSeconds + Double(segment.programFrame - segment.playbackFrame) / Double(MixerRecipe.sampleRate)
    }
}

struct AlignmentPlaybackClock: Sendable {
    let startSeconds: Double
    let duration: Double
    let startedAt: Date
    var audioPosition: Double? = nil
    var sampledAt: Date? = nil
    var programTimeline: PlaybackProgramTimeline? = nil

    func playhead(at now: Date = Date()) -> Double {
        let elapsed = if let audioPosition, let sampledAt {
            audioPosition + max(0, now.timeIntervalSince(sampledAt))
        } else {
            now.timeIntervalSince(startedAt)
        }
        let linear = startSeconds + min(max(0, elapsed), duration)
        return programTimeline?.programSeconds(at: linear) ?? linear
    }
}

enum AlignmentTransportFailure: LocalizedError, Sendable {
    case bufferDeadline
    case outputBuffersUnavailable
    case discontinuousWindow
    case unverifiedProductionTiming

    var errorDescription: String? {
        switch self {
        case .bufferDeadline:
            "Verified audio could not be prepared before the scheduled buffer ran out"
        case .outputBuffersUnavailable:
            "The audio device has not released enough playback buffers. Stop playback and try again."
        case .discontinuousWindow:
            "The next audio window does not continue the shared transport clock"
        case .unverifiedProductionTiming:
            "Apply or discard pending timing edits, then save and verify accepted timing before playing the production mix."
        }
    }
}

struct AlignmentTransportSources {
    private(set) var starts: [SourceID: Double] = [:]
    var prepared: Set<SourceID> { Set(starts.keys) }

    mutating func schedule(_ sources: Set<SourceID>, startingAt seconds: Double) {
        for source in sources where starts[source] == nil { starts[source] = seconds }
    }

    mutating func remove(_ source: SourceID) {
        starts[source] = nil
    }

    func pending(at seconds: Double) -> Set<SourceID> {
        Set(starts.filter { $0.value > seconds }.keys)
    }
}

struct AlignmentProductionBuffer {
    private(set) var firstFrame: Int64?
    private(set) var endFrame: Int64?
    private(set) var frameCount: Int64 = 0
    private(set) var isFinal = false

    var isReady: Bool { isFinal || frameCount >= MixerLiveTiming.startupBufferedFrames }

    mutating func finish() { isFinal = true }

    mutating func append(_ output: MixerPCMOutput, final: Bool) throws {
        guard output.frameCount > 0, !isFinal else { throw MixerFailure.incompletePCM }
        guard endFrame == nil || endFrame == output.firstFrame else {
            throw AlignmentTransportFailure.discontinuousWindow
        }
        let (end, overflow) = output.firstFrame.addingReportingOverflow(Int64(output.frameCount))
        let (count, countOverflow) = frameCount.addingReportingOverflow(Int64(output.frameCount))
        guard !overflow, !countOverflow else { throw MixerFailure.incompletePCM }
        firstFrame = firstFrame ?? output.firstFrame
        endFrame = end
        frameCount = count
        isFinal = final
    }
}

/// The graph has one serial owner; neither refill nor its audio-clock watchdog needs the UI actor.
final class AlignmentAudioPlayback: @unchecked Sendable {
    static let sourceStartLead = 0.1
    private let queue = DispatchQueue(label: "com.wavewrangler.audio-output", qos: .userInitiated)
    private let graph: AlignmentAudioPlaybackGraph
    private let snapshots: AlignmentPlaybackSnapshotStore
    private var sessionGeneration: UInt64 = 0

    init() {
        let snapshots = AlignmentPlaybackSnapshotStore()
        self.snapshots = snapshots
        graph = AlignmentAudioPlaybackGraph(queue: queue, snapshots: snapshots)
    }
    deinit { queue.sync { graph.stop() } }

    var snapshot: AlignmentPlaybackSnapshot { snapshots.value }
    var clock: AlignmentPlaybackClock? { snapshot.clock }
    var linearClock: AlignmentPlaybackClock? { snapshot.linearClock }
    var bufferedSeconds: Double { queue.sync { graph.bufferedSeconds } }
    var failure: AlignmentTransportFailure? { snapshot.failure }
    var isFinished: Bool { queue.sync { graph.isFinished } }
    var generation: UInt64 { queue.sync { sessionGeneration } }
    var preparedSources: Set<SourceID> { queue.sync { graph.preparedSources } }
    var pendingSources: Set<SourceID> { queue.sync { graph.pendingSources } }
    var sourceMeters: MixerConsoleSnapshot { snapshot.sourceMeters }

    func resetSourceMeterPeaks(for bus: MixerBusAddress) {
        queue.sync { graph.resetSourceMeterPeaks(for: bus) }
    }

    func stop() { queue.sync { sessionGeneration &+= 1; graph.stop() } }
    func stop(ifCurrent generation: UInt64, preservingClock: Bool = false) {
        queue.sync {
            guard sessionGeneration == generation else { return }
            sessionGeneration &+= 1
            graph.stop(preservingClock: preservingClock)
        }
    }
    func setGains(_ gains: [SourceID: Float]) { queue.sync { graph.setGains(gains) } }
    func setRecordingInputGains(_ gains: [RecordingInputGain], generation: UInt64) throws {
        try queue.sync {
            guard sessionGeneration == generation else { throw CancellationError() }
            guard gains.allSatisfy(\.isValid) else { throw MixerFailure.invalidRecipe("invalid recording input gain") }
            graph.setRecordingInputGains(gains)
        }
    }
    func excludeSource(_ source: SourceID) { queue.sync { graph.excludeSource(source) } }
    func setGains(_ gains: [SourceID: Float], generation: UInt64) throws {
        try queue.sync {
            guard sessionGeneration == generation else { throw CancellationError() }
            graph.setGains(gains)
        }
    }
    func excludeSource(_ source: SourceID, generation: UInt64) throws {
        try queue.sync {
            guard sessionGeneration == generation else { throw CancellationError() }
            graph.excludeSource(source)
        }
    }
    func play(_ clip: AlignmentAudioClip, startSeconds: Double) throws {
        try queue.sync { try graph.play(clip, startSeconds: startSeconds) }
    }

    func enqueueProduction(_ output: MixerPCMOutput, final: Bool, generation: UInt64? = nil,
                           diagnostics: ProductionPlaybackDiagnostics? = nil,
                           programSegments: [PlaybackProgramTimeline.Segment] = [],
                           capacityWaiter: ProductionPlaybackRefill.Waiter? = nil,
                           onBufferDeadline: @escaping @MainActor @Sendable () -> Void) throws {
        try queue.sync {
            if let generation, sessionGeneration != generation { throw CancellationError() }
            let remaining = try graph.enqueueProduction(output, final: final, diagnostics: diagnostics,
                programSegments: programSegments, onBufferDeadline: onBufferDeadline)
            if let capacityWaiter {
                graph.waitForProductionCapacity(capacityWaiter, bufferedSeconds: remaining)
            }
        }
    }

    func finishProduction(generation: UInt64) throws {
        try queue.sync {
            guard sessionGeneration == generation else { throw CancellationError() }
            if let failure = graph.failure { throw failure }
            graph.finishProduction()
        }
    }

    func waitForProductionCapacity(generation: UInt64) async throws -> ContinuousClock.Instant? {
        let waiter = ProductionPlaybackRefill.Waiter()
        try queue.sync {
            guard sessionGeneration == generation else { throw CancellationError() }
            graph.waitForProductionCapacity(waiter, bufferedSeconds: graph.bufferedSeconds)
        }
        return try await waitForProductionCapacity(waiter)
    }

    func waitForSourceCapacity(generation: UInt64) async throws {
        let waiter = ProductionPlaybackRefill.Waiter()
        try queue.sync {
            guard sessionGeneration == generation else { throw CancellationError() }
            graph.waitForSourceCapacity(waiter)
        }
        _ = try await waitForProductionCapacity(waiter)
    }

    func waitForProductionCapacity(_ waiter: ProductionPlaybackRefill.Waiter) async throws -> ContinuousClock.Instant? {
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter.install(continuation)
            }
        } onCancel: {
            waiter.finish(.failure(CancellationError()))
            self.queue.async { self.graph.cancelProductionWaiter(waiter) }
        }
    }

    func enqueue(_ clips: [SourceID: AlignmentAudioClip], startSeconds: Double, first: Bool,
                 availableSources: Set<SourceID>, final: Bool, generation: UInt64? = nil,
                 meterSpeakers: [SpeakerID: Set<SourceID>] = [:],
                 programFrame: Int64? = nil,
                 onSourcesJoined: @escaping @MainActor @Sendable () -> Void,
                 onBufferDeadline: @escaping @MainActor @Sendable () -> Void) throws {
        try queue.sync {
            if let generation, sessionGeneration != generation { throw CancellationError() }
            try graph.enqueue(clips, startSeconds: startSeconds, first: first,
                availableSources: availableSources, final: final, meterSpeakers: meterSpeakers,
                programFrame: programFrame, onSourcesJoined: onSourcesJoined,
                onBufferDeadline: onBufferDeadline)
        }
    }

    static func validateProduction(_ output: MixerPCMOutput) throws -> AlignmentAudioClip {
        try AlignmentAudioPlaybackGraph.validateProduction(output)
    }
    static func validateTransport(_ clips: [SourceID: AlignmentAudioClip]) throws -> AlignmentAudioClip {
        try AlignmentAudioPlaybackGraph.validateTransport(clips)
    }
    static func validateAppend(to clock: AlignmentPlaybackClock, startSeconds: Double, playedSeconds: Double? = nil) throws {
        try AlignmentAudioPlaybackGraph.validateAppend(to: clock, startSeconds: startSeconds, playedSeconds: playedSeconds)
    }
}

final class PlaybackCompletion: Sendable {
    let remaining: Atomic<Int>
    init(_ count: Int) { remaining = Atomic(count) }
    func finish() { remaining.wrappingSubtract(1, ordering: .releasing) }
    var isFinished: Bool { remaining.load(ordering: .acquiring) == 0 }
}

/// Queue-owned PCM storage. Only the lease's completion token crosses into the device callback.
final class AlignmentProductionBufferPool {
    struct Lease {
        let buffer: AVAudioPCMBuffer
        let completion = PlaybackCompletion(1)
    }

    static var maximumCount: Int {
        // One scheduled horizon plus bounded headroom for device-completion delivery.
        2 * ((MixerLiveTiming.maximumPreparedControlFrames + MixerLiveTiming.processingBlockFrames - 1)
            / MixerLiveTiming.processingBlockFrames)
    }
    let format: AVAudioFormat
    private var leases: [Lease] = []
    var count: Int { leases.count }

    init() throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(MixerRecipe.sampleRate), channels: 2)
        else { throw MixerFailure.incompletePCM }
        self.format = format
        leases.reserveCapacity(Self.maximumCount)
    }

    func prepare(_ output: MixerPCMOutput) throws -> Lease {
        try Self.validate(output)
        // Short cycle, latency, and tail packets must not consume full-block pool slots.
        let pooled = output.frameCount == MixerLiveTiming.processingBlockFrames
        let reusable = pooled ? leases.firstIndex(where: { $0.completion.isFinished }) : nil
        let buffer: AVAudioPCMBuffer
        if let reusable {
            buffer = leases[reusable].buffer
        } else {
            guard !pooled || leases.count < Self.maximumCount else {
                throw AlignmentTransportFailure.outputBuffersUnavailable
            }
            guard let allocated = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(output.frameCount))
            else { throw MixerFailure.incompletePCM }
            buffer = allocated
        }
        guard let data = buffer.floatChannelData else { throw MixerFailure.incompletePCM }
        buffer.frameLength = AVAudioFrameCount(output.frameCount)
        for channel in 0..<2 {
            output.channels[channel].withUnsafeBufferPointer {
                if let base = $0.baseAddress { data[channel].update(from: base, count: output.frameCount) }
            }
        }
        let lease = Lease(buffer: buffer)
        if let reusable { leases[reusable] = lease }
        else if pooled { leases.append(lease) }
        return lease
    }

    static func validate(_ output: MixerPCMOutput) throws {
        guard output.channels.count == 2, output.frameCount > 0,
              output.frameCount <= MixerRecipe.maximumWindowFrames,
              output.channels.allSatisfy({ $0.count == output.frameCount && $0.allSatisfy(\.isFinite) }) else {
            throw MixerFailure.incompletePCM
        }
    }
}

/// Every mutable field and AVFAudio object is confined to the output queue, including timer events.
private final class AlignmentAudioPlaybackGraph: @unchecked Sendable {
    private(set) var programTimeline = PlaybackProgramTimeline()
    private let queue: DispatchQueue
    private let snapshots: AlignmentPlaybackSnapshotStore
    private let engine = AVAudioEngine()
    private var players: [SourceID: AVAudioPlayerNode] = [:]
    private var inputGainNodes: [SourceID: AVAudioUnitEQ] = [:]
    private var sourceChannels: [SourceID: Int] = [:]
    private var recordingInputGains: [RecordingInputGain] = []
    private var listeningGains: [SourceID: Float] = [:]
    private var source: AVAudioSourceNode?
    private var productionPlayer: AVAudioPlayerNode?
    private var productionBuffers: AlignmentProductionBufferPool?
    private var productionBuffer = AlignmentProductionBuffer()
    private var productionDiagnostics: ProductionPlaybackDiagnostics?
    private var lastProductionAppend: ContinuousClock.Instant?
    private let productionRefill = ProductionPlaybackRefill()
    private var transportSampleRate: Double?
    private var transportHostTime: UInt64?
    private var monitor: DispatchSourceTimer?
    private var finalBuffer = true
    private var onDeadline: (@MainActor @Sendable () -> Void)?
    private(set) var failure: AlignmentTransportFailure?
    private var generation: UInt64 = 0
    private var completion = PlaybackCompletion(1)
    private var sourceJoinTasks: [SourceID: Task<Void, Never>] = [:]
    private var transportSources = AlignmentTransportSources()
    var sourceMetering = AlignmentSourceMetering()
    private(set) var clock: AlignmentPlaybackClock?
    var isFinished: Bool { finalBuffer && completion.isFinished }

    init(queue: DispatchQueue, snapshots: AlignmentPlaybackSnapshotStore) {
        self.queue = queue
        self.snapshots = snapshots
    }

    private func publishSnapshot() {
        snapshots.publish(.init(linearClock: clock, programTimeline: programTimeline, failure: failure,
            sourceMeters: readSourceMeters()))
    }

    private var elapsedAudioSeconds: Double? {
        let started = productionDiagnostics?.begin(.deviceClock)
        defer { if let started { productionDiagnostics?.end(.deviceClock, since: started) } }
        if let productionPlayer, let time = productionPlayer.lastRenderTime,
           let player = productionPlayer.playerTime(forNodeTime: time), player.isSampleTimeValid {
            return Double(player.sampleTime) / player.sampleRate
        }
        guard let clock,
              let entry = transportSources.starts.min(by: { $0.value < $1.value }),
              let node = players[entry.key], let time = node.lastRenderTime,
              let player = node.playerTime(forNodeTime: time), player.isSampleTimeValid else { return nil }
        return entry.value - clock.startSeconds + Double(player.sampleTime) / player.sampleRate
    }

    func readClock() -> AlignmentPlaybackClock? {
        if let elapsed = elapsedAudioSeconds { updateClock(elapsed: elapsed) }
        publishSnapshot()
        return clock
    }

    private func updateClock(elapsed: Double) {
        if failure == nil, let prior = clock, elapsed >= 0 {
            clock = AlignmentPlaybackClock(startSeconds: prior.startSeconds, duration: prior.duration,
                startedAt: prior.startedAt, audioPosition: elapsed, sampledAt: Date())
        }
    }

    var bufferedSeconds: Double {
        guard let clock else { return 0 }
        if let elapsed = elapsedAudioSeconds { return max(0, clock.duration - elapsed) }
        return max(0, clock.startedAt.addingTimeInterval(clock.duration).timeIntervalSinceNow)
    }

    var preparedSources: Set<SourceID> { transportSources.prepared }
    var pendingSources: Set<SourceID> {
        guard let clock else { return [] }
        let playhead = clock.playhead()
        return transportSources.pending(at: playhead)
    }

    func stop(preservingClock: Bool = false, refillFailure: any Error = CancellationError()) {
        defer { publishSnapshot() }
        let terminal: AlignmentPlaybackClock? = if preservingClock, let current = readClock() {
            AlignmentPlaybackClock(startSeconds: current.startSeconds,
                duration: max(0, current.playhead() - current.startSeconds), startedAt: current.startedAt)
        } else { nil }
        generation &+= 1
        productionRefill.stop(throwing: refillFailure)
        monitor?.cancel()
        monitor = nil
        onDeadline = nil
        finalBuffer = true
        failure = nil
        completion = PlaybackCompletion(1)
        for task in sourceJoinTasks.values { task.cancel() }
        sourceJoinTasks.removeAll()
        for player in players.values {
            player.volume = 0
            player.stop()
        }
        engine.pause()
        if let productionPlayer {
            productionPlayer.volume = 0
            productionPlayer.stop()
            engine.detach(productionPlayer)
            self.productionPlayer = nil
        }
        if let source, engine.attachedNodes.contains(source) { engine.detach(source) }
        source = nil
        productionBuffer = AlignmentProductionBuffer()
        productionBuffers = nil
        productionDiagnostics = nil
        lastProductionAppend = nil
        clock = terminal
        transportHostTime = nil
        transportSources = AlignmentTransportSources()
        sourceMetering = AlignmentSourceMetering()
        if !preservingClock { programTimeline = PlaybackProgramTimeline() }
        recordingInputGains = []
        listeningGains = [:]
        sourceChannels = [:]
        for node in inputGainNodes.values { node.globalGain = 0 }
    }

    private func watch(final: Bool, deadline: @escaping @MainActor @Sendable () -> Void) {
        finalBuffer = final
        onDeadline = deadline
        if monitor == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let expected = generation
            timer.setEventHandler { [weak self] in
                guard let self, self.generation == expected else { return }
                self.checkDeadline()
            }
            monitor = timer
            timer.resume()
        }
        scheduleDeadlineCheck()
    }

    private func scheduleDeadlineCheck(retryingClock: Bool = false) {
        guard let monitor else { return }
        let buffered = retryingClock ? nil : clock.map {
            max(0, $0.startSeconds + $0.duration - $0.playhead())
        }
        monitor.schedule(deadline: .now() + AlignmentPlaybackWatchdog.delay(bufferedSeconds: buffered),
                         leeway: .milliseconds(1))
    }

    private func checkDeadline() {
        var retryingClock = false
        defer {
            publishSnapshot()
            scheduleDeadlineCheck(retryingClock: retryingClock)
        }
        guard let scheduled = clock, let elapsed = elapsedAudioSeconds else {
            retryingClock = true
            return
        }
        updateClock(elapsed: elapsed)
        if productionPlayer != nil || !transportSources.starts.isEmpty {
            let remaining = max(0, scheduled.duration - elapsed)
            if !finalBuffer, productionPlayer != nil {
                productionDiagnostics?.recordBufferedFrames(Int64((remaining * Double(MixerRecipe.sampleRate)).rounded(.down)))
            }
            // Detect exhaustion before waking a producer: starvation is not available capacity.
            if finalBuffer || elapsed < scheduled.duration {
                productionRefill.consumed(bufferedSeconds: remaining)
            }
        }
        if finalBuffer, completion.isFinished {
            monitor?.cancel()
            monitor = nil
        }
        guard !finalBuffer, failure == nil, elapsed >= scheduled.duration else { return }
        reportUnderrun(elapsed: elapsed)
        let callback = onDeadline
        let stopped = clock
        stop(refillFailure: AlignmentTransportFailure.bufferDeadline)
        clock = stopped
        failure = .bufferDeadline
        // The callback can run before this queue turn's deferred publication.
        publishSnapshot()
        let stoppedGeneration = generation
        if let callback {
            Task { @MainActor [weak self] in
                callback()
                self?.clearTerminalClock(generation: stoppedGeneration)
            }
        }
    }

    func waitForSourceCapacity(_ waiter: ProductionPlaybackRefill.Waiter) {
        if let failure { waiter.finish(.failure(failure)) }
        else { productionRefill.register(waiter, bufferedSeconds: bufferedSeconds) }
    }

    func waitForProductionCapacity(_ waiter: ProductionPlaybackRefill.Waiter, bufferedSeconds: Double) {
        if let failure {
            waiter.finish(.failure(failure))
        } else if productionPlayer == nil {
            // Latency compensation can consume input blocks before the first output exists.
            waiter.finish(.success(nil))
        } else {
            productionRefill.register(waiter, bufferedSeconds: bufferedSeconds)
        }
    }

    func cancelProductionWaiter(_ waiter: ProductionPlaybackRefill.Waiter) {
        productionRefill.cancel(waiter)
    }

    private func clearTerminalClock(generation expected: UInt64) {
        queue.async { [weak self] in
            guard let self, self.generation == expected else { return }
            self.clock = nil
            self.failure = nil
            self.publishSnapshot()
        }
    }

    @discardableResult
    private func validateQueueAppend(startSeconds: Double) throws -> Double? {
        if let failure { throw failure }
        guard let clock else { throw AlignmentTransportFailure.discontinuousWindow }
        let elapsed = elapsedAudioSeconds
        let remaining = elapsed.map { max(0, clock.duration - $0) }
            ?? max(0, clock.startedAt.addingTimeInterval(clock.duration).timeIntervalSinceNow)
        productionDiagnostics?.recordBufferedFrames(Int64((remaining * Double(MixerRecipe.sampleRate)).rounded(.down)))
        do {
            try Self.validateAppend(to: clock, startSeconds: startSeconds, playedSeconds: elapsed)
        } catch AlignmentTransportFailure.bufferDeadline {
            if let elapsed { reportUnderrun(elapsed: elapsed) }
            throw AlignmentTransportFailure.bufferDeadline
        }
        return elapsed
    }

    private func reportUnderrun(elapsed: Double) {
        let now = ContinuousClock.now
        productionDiagnostics?.reportUnderrun(
            scheduledFrames: productionBuffer.frameCount,
            consumedFrames: Int64((elapsed * Double(MixerRecipe.sampleRate)).rounded(.down)),
            appendGap: lastProductionAppend.map { $0.duration(to: now) } ?? .zero, at: now)
    }

    private func clearPlayers() {
        for player in players.values where engine.attachedNodes.contains(player) {
            engine.detach(player)
        }
        players.removeAll()
        for node in inputGainNodes.values where engine.attachedNodes.contains(node) { engine.detach(node) }
        inputGainNodes.removeAll()
        transportSampleRate = nil
    }

    func play(_ clip: AlignmentAudioClip, startSeconds: Double) throws {
        defer { publishSnapshot() }
        stop()
        clearPlayers()
        let format = try clip.makeFormat()
        let cursor = AlignmentAudioSampleCursor(samples: clip.samples, channelCount: clip.channelCount)
        let node = cursor.makeSourceNode(format: format)
        source = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
        } catch {
            stop()
            throw error
        }
        clock = AlignmentPlaybackClock(startSeconds: startSeconds, duration: clip.duration, startedAt: Date())
    }

    func setGains(_ gains: [SourceID: Float]) {
        guard gains != listeningGains else { return }
        defer { publishSnapshot() }
        _ = readSourceMeters()
        listeningGains = gains
        updateSourceGains()
        for (source, player) in players { player.volume = gains[source] ?? 0 }
    }

    func setRecordingInputGains(_ gains: [RecordingInputGain]) {
        guard gains != recordingInputGains else { return }
        defer { publishSnapshot() }
        _ = readSourceMeters()
        recordingInputGains = gains
        updateSourceGains()
    }

    private func updateSourceGains() {
        sourceMetering.gains = listeningGains
        for (source, node) in inputGainNodes {
            let db = recordingInputGains.first { $0.source == source && $0.channel == sourceChannels[source] }?.gainDB ?? 0
            if node.globalGain != Float(db) { node.globalGain = Float(db) }
            sourceMetering.gains[source] = (listeningGains[source] ?? 0) * Float(pow(10, db / 20))
        }
    }

    func readSourceMeters() -> MixerConsoleSnapshot {
        guard let clock, transportSampleRate == Double(MixerRecipe.sampleRate) else {
            return MixerConsoleSnapshot()
        }
        return sourceMetering.read(through: Int64((clock.playhead() * Double(MixerRecipe.sampleRate)).rounded(.down)))
    }

    func resetSourceMeterPeaks(for bus: MixerBusAddress) {
        _ = readSourceMeters()
        sourceMetering.resetPeaks(for: bus)
        publishSnapshot()
    }

    static func validateProduction(_ output: MixerPCMOutput) throws -> AlignmentAudioClip {
        try AlignmentProductionBufferPool.validate(output)
        return AlignmentAudioClip(sampleRate: Double(MixerRecipe.sampleRate),
            samples: output.channels.flatMap { $0 }, channelCount: 2)
    }

    /// Only pre-rendered stereo reaches the device graph. No vendor code or Swift task is called
    /// from the output callback; the serial mixer worker owns persistent effect state.
    @discardableResult
    func enqueueProduction(_ output: MixerPCMOutput, final: Bool,
                           diagnostics: ProductionPlaybackDiagnostics?,
                           programSegments: [PlaybackProgramTimeline.Segment] = [],
                           onBufferDeadline: @escaping @MainActor @Sendable () -> Void) throws -> Double {
        defer { publishSnapshot() }
        if let failure { throw failure }
        let start = Double(output.firstFrame) / Double(MixerRecipe.sampleRate)
        if productionPlayer == nil {
            try AlignmentProductionBufferPool.validate(output)
            stop()
            clearPlayers()
            let buffers = try AlignmentProductionBufferPool()
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: buffers.format)
            productionPlayer = player
            productionBuffers = buffers
        }
        productionDiagnostics = diagnostics
        guard let productionPlayer, let productionBuffers else { throw MixerFailure.incompletePCM }
        var scheduled = productionBuffer
        try scheduled.append(output, final: final)
        let elapsed = try clock == nil ? nil : validateQueueAppend(startSeconds: start)
        let lease = try productionBuffers.prepare(output)
        if let elapsed { updateClock(elapsed: elapsed) }
        for programSegment in programSegments {
            let heardFrame = clock.map {
                Int64((($0.startSeconds + min(max(0, elapsed ?? 0), $0.duration))
                    * Double(MixerRecipe.sampleRate)).rounded(.down))
            }
            programTimeline.append(programSegment, heardFrame: heardFrame)
        }
        let finished = lease.completion
        completion = finished
        productionPlayer.scheduleBuffer(lease.buffer, completionCallbackType: .dataPlayedBack) { _ in finished.finish() }
        productionBuffer = scheduled
        lastProductionAppend = .now
        if clock == nil, scheduled.isReady, let first = scheduled.firstFrame {
            do { try engine.start() }
            catch { stop(); throw error }
            let lead = Double(MixerLiveTiming.startLeadFrames) / Double(MixerRecipe.sampleRate)
            productionPlayer.play(at: AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: lead)))
            clock = AlignmentPlaybackClock(startSeconds: Double(first) / Double(MixerRecipe.sampleRate),
                duration: Double(scheduled.frameCount) / Double(MixerRecipe.sampleRate),
                startedAt: Date().addingTimeInterval(lead))
            diagnostics?.startup?.reportStarted(mode: .mix, lead: lead)
        } else if let clock {
            self.clock = AlignmentPlaybackClock(startSeconds: clock.startSeconds,
                duration: Double(scheduled.frameCount) / Double(MixerRecipe.sampleRate), startedAt: clock.startedAt,
                audioPosition: clock.audioPosition, sampledAt: clock.sampledAt)
        }
        if clock != nil { watch(final: final, deadline: onBufferDeadline) }
        guard let clock else { return 0 }
        if let elapsed { return max(0, clock.duration - elapsed) }
        return max(0, clock.startedAt.addingTimeInterval(clock.duration).timeIntervalSinceNow)
    }

    func finishProduction() {
        productionBuffer.finish()
        finalBuffer = true
    }

    func excludeSource(_ source: SourceID) {
        defer { publishSnapshot() }
        _ = readSourceMeters()
        sourceMetering.gains[source] = nil
        sourceJoinTasks.removeValue(forKey: source)?.cancel()
        players[source]?.volume = 0
        players[source]?.stop()
        transportSources.remove(source)
    }

    static func validateTransport(_ clips: [SourceID: AlignmentAudioClip]) throws -> AlignmentAudioClip {
        guard let representative = clips.values.first, !representative.samples.isEmpty,
              representative.sampleRate.isFinite, representative.sampleRate > 0,
              representative.samples.count <= Int(AVAudioFrameCount.max),
              clips.values.allSatisfy({
                  $0.channelCount == 1 && $0.sampleRate == representative.sampleRate
                      && $0.samples.count == representative.samples.count
              })
        else { throw CocoaError(.fileReadCorruptFile) }
        return representative
    }

    static func validateAppend(
        to clock: AlignmentPlaybackClock, startSeconds: Double, playedSeconds: Double? = nil
    ) throws {
        guard startSeconds.isFinite,
              abs(startSeconds - clock.startSeconds - clock.duration) < 0.5 / 48_000 else {
            throw AlignmentTransportFailure.discontinuousWindow
        }
        if let playedSeconds {
            guard playedSeconds.isFinite, playedSeconds < clock.duration else {
                throw AlignmentTransportFailure.bufferDeadline
            }
        }
    }

    func enqueue(
        _ clips: [SourceID: AlignmentAudioClip], startSeconds: Double, first: Bool,
        availableSources: Set<SourceID>, final: Bool,
        meterSpeakers: [SpeakerID: Set<SourceID>],
        programFrame: Int64?,
        onSourcesJoined: @escaping @MainActor @Sendable () -> Void,
        onBufferDeadline: @escaping @MainActor @Sendable () -> Void
    ) throws {
        defer { publishSnapshot() }
        let representative = try Self.validateTransport(clips)
        let format = try representative.makeFormat()
        var buffers: [SourceID: AVAudioPCMBuffer] = [:]
        for (source, clip) in clips {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(clip.samples.count)),
                  let samples = buffer.floatChannelData?.pointee else {
                throw CocoaError(.fileReadCorruptFile)
            }
            buffer.frameLength = AVAudioFrameCount(clip.samples.count)
            clip.samples.withUnsafeBufferPointer { values in
                if let base = values.baseAddress { samples.update(from: base, count: values.count) }
            }
            buffers[source] = buffer
        }
        if first {
            stop()
            if Set(players.keys) != availableSources || transportSampleRate != representative.sampleRate {
                clearPlayers()
                for source in availableSources {
                    let player = AVAudioPlayerNode()
                    player.volume = 0
                    players[source] = player
                    let gain = AVAudioUnitEQ(numberOfBands: 0)
                    inputGainNodes[source] = gain
                    engine.attach(player)
                    engine.attach(gain)
                    engine.connect(player, to: gain, format: format)
                    engine.connect(gain, to: engine.mainMixerNode, format: format)
                }
            }
            do {
                try engine.start()
            } catch {
                stop()
                throw error
            }
            transportSampleRate = representative.sampleRate
        } else {
            guard let clock else { throw WaveformWindowError.invalidSamples }
            try validateQueueAppend(startSeconds: startSeconds)
        }
        guard Set(clips.keys).isSubset(of: Set(players.keys)),
              preparedSources.isSubset(of: Set(clips.keys)),
              transportSampleRate == representative.sampleRate, first || clock != nil else {
            throw WaveformWindowError.invalidSamples
        }
        if first {
            let lead = AlignmentAudioPlayback.sourceStartLead
            transportHostTime = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: lead)
            clock = AlignmentPlaybackClock(
                startSeconds: startSeconds, duration: representative.duration,
                startedAt: Date().addingTimeInterval(lead)
            )
        } else if let prior = clock {
            clock = AlignmentPlaybackClock(
                startSeconds: prior.startSeconds, duration: prior.duration + representative.duration,
                startedAt: prior.startedAt
            )
        }
        guard let clock, let transportHostTime else { throw WaveformWindowError.invalidSamples }
        var channelsChanged = first
        for (source, clip) in clips where sourceChannels[source] != clip.sourceChannel {
            sourceChannels[source] = clip.sourceChannel
            channelsChanged = true
        }
        if channelsChanged { updateSourceGains() }
        let hostTime = transportHostTime + AVAudioTime.hostTime(forSeconds: max(0, startSeconds - clock.startSeconds))
        let start = AVAudioTime(hostTime: hostTime)
        if let programFrame {
            programTimeline.append(.init(
                playbackFrame: Int64((startSeconds * Double(MixerRecipe.sampleRate)).rounded()),
                programFrame: programFrame
            ), heardFrame: readClock().map { Int64(($0.playhead() * Double(MixerRecipe.sampleRate)).rounded(.down)) })
        }
        let finished = PlaybackCompletion(buffers.count)
        completion = finished
        for (source, buffer) in buffers {
            guard let player = players[source] else { throw WaveformWindowError.invalidSamples }
            if !transportSources.prepared.contains(source) {
                player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in finished.finish() }
                player.play(at: start)
                if !first {
                    let remaining = max(0, clock.startedAt.addingTimeInterval(startSeconds - clock.startSeconds).timeIntervalSinceNow)
                    sourceJoinTasks[source] = Task { @MainActor in
                        do { try await Task.sleep(for: .seconds(remaining)) }
                        catch { return }
                        guard !Task.isCancelled else { return }
                        onSourcesJoined()
                    }
                }
            } else {
                player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in finished.finish() }
            }
        }
        transportSources.schedule(Set(clips.keys), startingAt: startSeconds)
        sourceMetering.speakers = meterSpeakers
        sourceMetering.append(buffers, firstFrame: Int64((startSeconds * Double(MixerRecipe.sampleRate)).rounded()))
        watch(final: final, deadline: onBufferDeadline)
    }
}

/// Audio render callbacks run off the main actor; AVAudioSourceNode invokes this cursor serially.
final class AlignmentAudioSampleCursor: @unchecked Sendable {
    private let samples: [Float]
    private let channelCount: Int
    private var frameCount: Int { samples.count / channelCount }
    private var index = 0

    init(samples: [Float], channelCount: Int) {
        self.samples = samples
        self.channelCount = channelCount
    }

    func makeSourceNode(format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { [self] _, _, frameCount, output in
            render(frameCount: frameCount, output: output)
        }
    }

    func render(frameCount: AVAudioFrameCount, output: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(output)
        let count = Int(frameCount)
        for (channel, buffer) in buffers.enumerated() {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            for frame in 0..<count {
                data[frame] = channel < channelCount && index + frame < self.frameCount
                    ? samples[channel * self.frameCount + index + frame] : 0
            }
        }
        index = min(self.frameCount, index + count)
        return noErr
    }
}
