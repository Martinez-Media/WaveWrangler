import Foundation
import Synchronization
import WWCommonEdit
import WWCore

/// Targets may change between prepared windows. Ramps are linear amplitude, 10 ms, sample-clocked.
/// Insert topology/state/routing changes require a fresh recipe; they never mutate an offline job.
public struct MixerLiveControls: Sendable {
    public var inputGainDB: [ChannelReference: Double]
    public var speakers: [SpeakerID: SpeakerMixState]
    public var audioTracks: [AudioTrackID: AudioTrackMixState]
    public var masterGainDB: Double
    public var bypassedSlots: Set<AudioUnitSlotID>
    public var mutedSpeakers: Set<SpeakerID> = []
    public var soloedSpeakers: Set<SpeakerID> = []
    public var mutedAudioTracks: Set<AudioTrackID> = []
    public var soloedAudioTracks: Set<AudioTrackID> = []
    public var masterMuted = false

    public init(recipe: MixerRecipe) {
        inputGainDB = Dictionary(uniqueKeysWithValues: recipe.routes.map { ($0.reference, $0.inputGainDB) })
        speakers = Dictionary(uniqueKeysWithValues: recipe.routes.map { ($0.speaker, $0.strip) })
        audioTracks = Dictionary(uniqueKeysWithValues: recipe.audioTracks.map { ($0.track, $0.strip) })
        masterGainDB = recipe.master.gainDB
        bypassedSlots = Set((recipe.routes.flatMap(\.strip.inserts)
            + recipe.audioTracks.flatMap(\.strip.inserts) + recipe.master.inserts)
            .filter(\.bypassed).map(\.id))
    }
}

public enum MixerLoadingEvent: Sendable {
    case loading(AudioUnitSlotID)
    case ready(MixerUnitStatus)
}

/// Explicit cancellation for observations submitted by an unstructured operation queue.
/// Check on the processor too, so a getter queued behind rendering can become obsolete.
public final class MixerStateCaptureCancellation: Sendable {
    private let canceled = Atomic<Bool>(false)

    public init() {}
    public func cancel() { canceled.store(true, ordering: .releasing) }
    fileprivate func check() throws {
        if canceled.load(ordering: .acquiring) { throw CancellationError() }
    }
}

/// One serial non-realtime DSP owner. Playback and offline use independent instances of this exact
/// graph. Only authorized program-grid mono speaker/stereo track PCM enters; no readers reach effects.
public actor MixerProcessor {
    public nonisolated let recipe: MixerRecipe
    public nonisolated let latencyFrames: Int
    public nonisolated let tailFrames: Int
    public nonisolated let diagnostics = MixerProcessingDiagnostics()
    private var speakerUnits: [[NativeAudioUnit]]
    private var audioTrackUnits: [[NativeAudioUnit]]
    private var masterUnits: [NativeAudioUnit]
    private var exposedForEditing = false
    private var transferred = false
    private var delays: [FrameDelay]
    private var audioTrackDelays: [[FrameDelay]]
    private var speakerMeterDelays: [FrameDelay]
    private var audioTrackMeterDelays: [[FrameDelay]]
    private var audioTrackGains: [[GainRamp]]
    private var inputGains: [GainRamp]
    private var leftGains: [GainRamp]
    private var rightGains: [GainRamp]
    private var masterGain: GainRamp
    private var nextInput: Int64
    private var renderFrame: Int64
    private let parallelLatency: Int
    private var discarded: Int
    private var emitted: Int64 = 0
    private var flushRemaining: Int?
    private var terminal = false
    private var failure: (any Error)?
    private let livePlayback: Bool
    private let blockFrames: Int
    private var playbackInputFrames: Int64 = 0
    private var playbackStartOffset: Int64 = 0
    private var playbackSegments: [(streamFrame: Int64, programFrame: Int64)] = []

    public static func load(
        recipe: MixerRecipe,
        livePlayback: Bool = false,
        offlineRendering: Bool = false,
        progress: @Sendable (MixerLoadingEvent) -> Void = { _ in }
    ) async throws -> MixerProcessor {
        try Task.checkCancellation()
        guard !offlineRendering || !livePlayback else {
            throw MixerFailure.invalidRecipe("offline rendering cannot use a live processor")
        }
        #if !arch(arm64)
        throw MixerFailure.invalidRecipe("native arm64 is required for this qualification")
        #else
        func chain(_ slots: [AudioUnitSlot], channels: Int) async throws -> [NativeAudioUnit] {
            var units: [NativeAudioUnit] = []
            for slot in slots {
                try Task.checkCancellation()
                progress(.loading(slot.id))
                let unit = try await NativeAudioUnit.load(slot, channels: channels, policy: recipe.policy,
                    supportsLiveBypass: livePlayback, offlineRendering: offlineRendering)
                units.append(unit)
                progress(.ready(unit.status))
            }
            return units
        }
        var speakers: [[NativeAudioUnit]] = []
        for route in recipe.routes { speakers.append(try await chain(route.strip.inserts, channels: 1)) }
        var tracks: [[NativeAudioUnit]] = []
        for route in recipe.audioTracks { tracks.append(try await chain(route.strip.inserts, channels: 2)) }
        let master = try await chain(recipe.master.inserts, channels: 2)
        try Task.checkCancellation()
        return try MixerProcessor(recipe: recipe, speakerUnits: speakers, masterUnits: master,
            audioTrackUnits: tracks, livePlayback: livePlayback, offlineRendering: offlineRendering)
        #endif
    }

    init(recipe: MixerRecipe, speakerUnits: [[NativeAudioUnit]], masterUnits: [NativeAudioUnit],
         audioTrackUnits: [[NativeAudioUnit]] = [], livePlayback: Bool = false,
         offlineRendering: Bool = false) throws {
        guard speakerUnits.count == recipe.routes.count, audioTrackUnits.count == recipe.audioTracks.count else {
            throw MixerFailure.invalidRecipe("unit chains do not match bus routes")
        }
        self.recipe = recipe
        self.livePlayback = livePlayback
        guard !offlineRendering || !livePlayback else {
            throw MixerFailure.invalidRecipe("offline rendering cannot use a live processor")
        }
        let units = (speakerUnits + audioTrackUnits).flatMap { $0 } + masterUnits
        blockFrames = min(offlineRendering ? MixerRecipe.offlineBlockFrames : MixerRecipe.blockFrames,
                          units.map(\.maximumFrames).min() ?? MixerRecipe.offlineBlockFrames)
        self.speakerUnits = speakerUnits
        self.audioTrackUnits = audioTrackUnits
        self.masterUnits = masterUnits
        let latencies = (speakerUnits + audioTrackUnits).map { $0.reduce(0) { $0 + $1.latencyFrames } }
        let parallelLatency = latencies.max() ?? 0
        self.parallelLatency = parallelLatency
        let masterLatency = masterUnits.reduce(0) { $0 + $1.latencyFrames }
        latencyFrames = parallelLatency + masterLatency
        let reportedTail = ((speakerUnits + audioTrackUnits).map { $0.reduce(0) { $0 + $1.tailFrames } }.max() ?? 0)
            + masterUnits.reduce(0) { $0 + $1.tailFrames }
        guard latencyFrames <= recipe.policy.maximumLatencyFrames else { throw MixerFailure.latencyLimit }
        guard recipe.policy.tail == .truncate || reportedTail <= recipe.policy.maximumTailFrames else {
            throw MixerFailure.tailLimit
        }
        tailFrames = recipe.policy.tail == .truncate ? 0 : reportedTail
        delays = latencies.prefix(speakerUnits.count).map { FrameDelay(frames: parallelLatency - $0) }
        audioTrackDelays = latencies.dropFirst(speakerUnits.count).map {
            [FrameDelay(frames: parallelLatency - $0), FrameDelay(frames: parallelLatency - $0)]
        }
        speakerMeterDelays = recipe.routes.map { _ in FrameDelay(frames: masterLatency) }
        audioTrackMeterDelays = recipe.audioTracks.map { _ in
            [FrameDelay(frames: masterLatency), FrameDelay(frames: masterLatency)]
        }
        audioTrackGains = recipe.audioTracks.map {
            let balance = MixerStereoBalance.gains(balance: $0.strip.balance)
            let gain = Self.amplitude($0.strip.gainDB)
            return [GainRamp(balance.left * gain), GainRamp(balance.right * gain)]
        }
        inputGains = recipe.routes.map { GainRamp(Self.amplitude($0.inputGainDB)) }
        leftGains = recipe.routes.map {
            GainRamp(recipe.panLaw.gains(pan: $0.strip.pan).left * Self.amplitude($0.strip.gainDB))
        }
        rightGains = recipe.routes.map {
            GainRamp(recipe.panLaw.gains(pan: $0.strip.pan).right * Self.amplitude($0.strip.gainDB))
        }
        masterGain = GainRamp(Self.amplitude(recipe.master.gainDB))
        nextInput = recipe.programFrames.lowerBound - Int64(recipe.policy.prerollFrames)
        renderFrame = nextInput
        discarded = recipe.policy.prerollFrames + latencyFrames
    }

    public func unitStatuses() -> [MixerUnitStatus] { allUnits.map(\.status) }

    public func parameters(slot: AudioUnitSlotID) throws -> [MixerParameter] {
        try unit(slot).parameters()
    }

    public func editor(slot: AudioUnitSlotID) throws -> MixerUnitEditor {
        exposedForEditing = true
        return MixerUnitEditor(try unit(slot).unit)
    }

    public func setParameter(slot: AudioUnitSlotID, address: UInt64, value: Float) throws {
        if let failure { throw failure }
        exposedForEditing = true
        try unit(slot).setParameter(address: address, value: value)
    }

    /// Background observers may call once per slot, yielding the actor to rendering between units.
    /// The caller must validate the complete candidate and publish atomically, never slot by slot.
    public func captureDocumentState(slot: AudioUnitSlotID,
                                    cancellation: MixerStateCaptureCancellation? = nil) throws -> AudioUnitSlot {
        try cancellation?.check()
        let captured = try diagnostics.measure(.stateCapture) { try unit(slot).capture() }
        try cancellation?.check()
        return captured
    }

    /// Authoritative Save/Undo/close capture: no suspension between units. Background observers
    /// must still periodically capture every unit to detect opaque edits without notifications.
    public func captureDocumentStates() throws -> [AudioUnitSlot] {
        guard !transferred else { throw MixerFailure.staleDependencies }
        let start = diagnostics.begin(.stateCapture)
        defer { diagnostics.end(.stateCapture, since: start) }
        let captured = try allUnits.map { try $0.capture() }
        guard captured.reduce(0, { $0 + ($1.documentState?.count ?? 0) }) <= EpisodeMixState.maximumDocumentStateBytes else {
            throw MixerFailure.invalidRecipe("combined captured document state exceeds the episode budget")
        }
        return captured
    }

    public func setLiveControls(_ controls: MixerLiveControls, submittedAt: ContinuousClock.Instant? = nil) throws {
        if let submittedAt { diagnostics.end(.controlsWait, since: submittedAt) }
        try ensureActive()
        guard Set(controls.inputGainDB.keys) == Set(recipe.routes.map(\.reference)),
              Set(controls.speakers.keys) == Set(recipe.routes.map(\.speaker)),
              Set(controls.audioTracks.keys) == Set(recipe.audioTracks.map(\.track)),
              controls.inputGainDB.values.allSatisfy(EpisodeMixState.isValidGain),
              EpisodeMixState.isValidGain(controls.masterGainDB),
              controls.bypassedSlots.isSubset(of: Set(allUnits.map(\.slot.id))),
              controls.mutedSpeakers.isSubset(of: Set(controls.speakers.keys)),
              controls.soloedSpeakers.isSubset(of: Set(controls.speakers.keys)),
              controls.mutedAudioTracks.isSubset(of: Set(controls.audioTracks.keys)),
              controls.soloedAudioTracks.isSubset(of: Set(controls.audioTracks.keys)),
              controls.audioTracks.values.allSatisfy({
                  EpisodeMixState.isValidGain($0.gainDB) && $0.balance.isFinite && (-1...1).contains($0.balance)
              }),
              controls.speakers.values.allSatisfy({
                  EpisodeMixState.isValidGain($0.gainDB) && $0.pan.isFinite && (-1...1).contains($0.pan)
              }) else {
            throw MixerFailure.invalidRecipe("invalid live controls")
        }
        guard recipe.routes.allSatisfy({ route in
            controls.speakers[route.speaker]?.speaker == route.speaker
                && controls.speakers[route.speaker]?.inserts == route.strip.inserts
        }), recipe.audioTracks.allSatisfy({
            controls.audioTracks[$0.track]?.track == $0.track
                && controls.audioTracks[$0.track]?.inserts == $0.strip.inserts
        }) else { throw MixerFailure.staleDependencies }
        guard allUnits.allSatisfy({
            $0.supportsLiveBypass || $0.status.bypassed == controls.bypassedSlots.contains($0.slot.id)
        }) else { throw MixerFailure.staleDependencies }
        for unit in allUnits { try unit.setBypassed(controls.bypassedSlots.contains(unit.slot.id)) }
        let hasSolo = !controls.soloedSpeakers.isEmpty || !controls.soloedAudioTracks.isEmpty
        for (index, route) in recipe.routes.enumerated() {
            guard let gain = controls.inputGainDB[route.reference], let strip = controls.speakers[route.speaker] else {
                throw MixerFailure.staleDependencies
            }
            let pan = recipe.panLaw.gains(pan: strip.pan)
            let audible = !controls.mutedSpeakers.contains(route.speaker)
                && (!hasSolo || controls.soloedSpeakers.contains(route.speaker))
            let fader = audible ? Self.amplitude(strip.gainDB) : 0
            inputGains[index].set(Self.amplitude(gain))
            leftGains[index].set(fader * pan.left)
            rightGains[index].set(fader * pan.right)
        }
        for (index, route) in recipe.audioTracks.enumerated() {
            guard let strip = controls.audioTracks[route.track] else { throw MixerFailure.staleDependencies }
            let audible = !controls.mutedAudioTracks.contains(route.track)
                && (!hasSolo || controls.soloedAudioTracks.contains(route.track))
            let balance = MixerStereoBalance.gains(balance: strip.balance)
            let gain = audible ? Self.amplitude(strip.gainDB) : 0
            audioTrackGains[index][0].set(gain * balance.left)
            audioTrackGains[index][1].set(gain * balance.right)
        }
        masterGain.set(controls.masterMuted ? 0 : Self.amplitude(controls.masterGainDB))
    }

    /// Includes real, authorized preroll if requested by policy. Never pad a missing program input.
    public func process(_ window: MixerPCMWindow, submittedAt: ContinuousClock.Instant? = nil) throws -> MixerPCMOutput {
        if let submittedAt { diagnostics.end(.processWait, since: submittedAt) }
        try ensureActive()
        try Task.checkCancellation()
        guard flushRemaining == nil, window.frames.lowerBound == nextInput,
              window.frames.upperBound <= recipe.programFrames.upperBound else {
            throw MixerFailure.discontinuousPCM
        }
        guard !window.frames.isEmpty, window.frames.count <= MixerRecipe.maximumWindowFrames,
              window.channels.count == recipe.routes.count,
              recipe.routes.allSatisfy({ window.channels[$0.reference]?.count == window.frames.count }),
              Set(window.audioTracks.keys) == Set(recipe.audioTracks.map(\.track)),
              window.audioTracks.values.allSatisfy({
                  $0.count == 2 && $0.allSatisfy({ $0.count == window.frames.count })
              }) else {
            throw MixerFailure.incompletePCM
        }
        guard window.channels.values.allSatisfy(Self.isFinite),
              window.audioTracks.values.allSatisfy({ $0.allSatisfy(Self.isFinite) }) else {
            throw MixerFailure.nonfinitePCM
        }
        do {
            let result = try render(channels: window.channels, audioTracks: window.audioTracks, count: window.frames.count)
            nextInput = window.frames.upperBound
            if livePlayback {
                playbackInputFrames += Int64(window.frames.count)
                if let index = playbackSegments.lastIndex(where: {
                    $0.streamFrame <= playbackInputFrames - Int64(latencyFrames)
                }), index > 0 { playbackSegments.removeFirst(index) }
            }
            return result
        } catch {
            terminal = true
            failure = error
            throw error
        }
    }

    /// Reuse a live graph and its warm effects at a program boundary; device output remains monotonic.
    public func beginPlaybackPass(at frame: Int64) throws {
        try ensureActive()
        guard livePlayback, flushRemaining == nil,
              frame >= recipe.programFrames.lowerBound - Int64(recipe.policy.prerollFrames),
              frame < recipe.programFrames.upperBound else { throw MixerFailure.staleDependencies }
        if playbackInputFrames == 0 {
            playbackStartOffset = frame + Int64(recipe.policy.prerollFrames) - recipe.programFrames.lowerBound
            emitted = playbackStartOffset
        }
        nextInput = frame
        renderFrame = frame
        playbackSegments.append((playbackInputFrames, frame))
    }

    /// After the prior producer has joined, move an unedited live chain to a fresh
    /// program clock. The old actor must never be able to touch the units again.
    public func transferAfterCut(to next: MixerRecipe) throws -> MixerProcessor? {
        try Task.checkCancellation()
        guard livePlayback, failure == nil, !exposedForEditing, next.isCutRevision(of: recipe) else { return nil }
        defer {
            transferred = true
            failure = MixerFailure.staleDependencies
            speakerUnits = []
            audioTrackUnits = []
            masterUnits = []
        }
        for unit in allUnits {
            try unit.setBypassed(unit.slot.bypassed)
            try unit.resetForPlayback()
        }
        return try MixerProcessor(recipe: next, speakerUnits: speakerUnits, masterUnits: masterUnits,
                                  audioTrackUnits: audioTrackUnits, livePlayback: true)
    }

    /// A stopped transport starts a new stream; cycle passes deliberately do not reset effects.
    public func restartPlayback(controls: MixerLiveControls) throws {
        guard livePlayback else { throw MixerFailure.staleDependencies }
        if let failure { throw failure }
        try Task.checkCancellation()
        terminal = false
        do {
            try setLiveControls(controls)
            for unit in allUnits { try unit.resetForPlayback() }
            for index in delays.indices { delays[index].reset() }
            for index in speakerMeterDelays.indices { speakerMeterDelays[index].reset() }
            for index in audioTrackDelays.indices {
                for channel in audioTrackDelays[index].indices { audioTrackDelays[index][channel].reset() }
                for channel in audioTrackMeterDelays[index].indices { audioTrackMeterDelays[index][channel].reset() }
                for channel in audioTrackGains[index].indices { audioTrackGains[index][channel].reset() }
            }
            for index in inputGains.indices { inputGains[index].reset() }
            for index in leftGains.indices { leftGains[index].reset() }
            for index in rightGains.indices { rightGains[index].reset() }
            masterGain.reset()
            nextInput = recipe.programFrames.lowerBound - Int64(recipe.policy.prerollFrames)
            renderFrame = nextInput
            discarded = recipe.policy.prerollFrames + latencyFrames
            emitted = 0
            flushRemaining = nil
            playbackInputFrames = 0
            playbackStartOffset = 0
            playbackSegments.removeAll(keepingCapacity: true)
        } catch {
            terminal = true
            failure = error
            throw error
        }
    }

    /// Drain latency and the declared tail in bounded windows. Call until nil; no device/file output.
    public func finishNext(maximumFrames: Int = MixerRecipe.maximumWindowFrames,
                           submittedAt: ContinuousClock.Instant? = nil) throws -> MixerPCMOutput? {
        if let submittedAt { diagnostics.end(.processWait, since: submittedAt) }
        if let failure { throw failure }
        if terminal { return nil }
        try Task.checkCancellation()
        guard (1...MixerRecipe.maximumWindowFrames).contains(maximumFrames) else {
            throw MixerFailure.incompletePCM
        }
        guard nextInput == recipe.programFrames.upperBound else { throw MixerFailure.incompletePCM }
        if flushRemaining == nil { flushRemaining = latencyFrames + tailFrames }
        guard let remaining = flushRemaining else { throw MixerFailure.incompletePCM }
        if remaining == 0 {
            let expected = livePlayback
                ? playbackStartOffset + playbackInputFrames - Int64(recipe.policy.prerollFrames) + Int64(tailFrames)
                : Int64(recipe.programFrames.count + tailFrames)
            guard emitted == expected, discarded == 0 else { throw MixerFailure.incompletePCM }
            terminal = true
            return nil
        }
        let count = min(maximumFrames, remaining)
        let silence = [Float](repeating: 0, count: count)
        let stereoSilence = [silence, silence]
        let zeros = Dictionary(uniqueKeysWithValues: recipe.routes.map { ($0.reference, silence) })
        let tracks = Dictionary(uniqueKeysWithValues: recipe.audioTracks.map { ($0.track, stereoSilence) })
        do {
            let result = try render(channels: zeros, audioTracks: tracks, count: count)
            flushRemaining = remaining - count
            return result
        } catch {
            terminal = true
            failure = error
            throw error
        }
    }

    private var allUnits: [NativeAudioUnit] { (speakerUnits + audioTrackUnits).flatMap { $0 } + masterUnits }
    private func unit(_ id: AudioUnitSlotID) throws -> NativeAudioUnit {
        guard let unit = allUnits.first(where: { $0.slot.id == id }) else { throw MixerFailure.missingUnit(id) }
        return unit
    }
    private func ensureActive() throws {
        if let failure { throw failure }
        guard !terminal else { throw MixerFailure.finished }
    }
    private static func amplitude(_ db: Double) -> Float { Float(pow(10, db / 20)) }
    private static func isFinite(_ samples: [Float]) -> Bool { samples.allSatisfy { $0.isFinite } }

    private func render(_ samples: inout [[Float]], through unit: NativeAudioUnit) throws {
        try diagnostics.measure(.unitRender) { try unit.renderInPlace(&samples) }
    }

    private func programPosition(at offset: Int64) -> Int64 {
        let flushed = flushRemaining.map { latencyFrames + tailFrames - $0 } ?? 0
        let streamFrame = playbackInputFrames + Int64(flushed) + offset
        guard livePlayback, let segment = playbackSegments.last(where: {
            $0.streamFrame <= streamFrame
        }) ?? playbackSegments.first else { return renderFrame + offset }
        return segment.programFrame + streamFrame - segment.streamFrame
    }

    private func render(channels: [ChannelReference: [Float]], audioTracks: [AudioTrackID: [[Float]]],
                        count: Int) throws -> MixerPCMOutput {
        let start = diagnostics.begin(.render)
        defer { diagnostics.end(.render, since: start) }
        let firstFrame = recipe.programFrames.lowerBound + emitted
        let speechGate = recipe.production.flatMap { $0.restrictSpeech ? $0 : nil }
        let emittedCount = max(0, count - discarded)
        var outputLeft = [Float](repeating: 0, count: emittedCount)
        var outputRight = [Float](repeating: 0, count: emittedCount)
        var written = 0
        var master = masterGain
        var metered = recipe.routes.map { _ in MixerMeter.Accumulator() }
        var trackMeters = recipe.audioTracks.map { _ in [MixerMeter.Accumulator(), MixerMeter.Accumulator()] }

        // One scratch block per layout, reused across routes and inserts. Only the last
        // block can be short; its exact length must reach the effects and delay lines.
        var sum = [[Float](), [Float]()]
        var mono = [[Float]()]
        var stereo = recipe.audioTracks.isEmpty ? [] : [[Float](), [Float]()]
        for offset in stride(from: 0, to: count, by: blockFrames) {
            try Task.checkCancellation()
            let blockCount = min(blockFrames, count - offset)
            let skip = min(discarded, blockCount)
            discarded -= skip
            for channel in 0..<2 {
                if sum[channel].count == blockCount {
                    sum[channel].withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
                } else {
                    sum[channel] = .init(repeating: 0, count: blockCount)
                }
            }
            if !recipe.routes.isEmpty, mono[0].count != blockCount {
                mono[0] = .init(repeating: 0, count: blockCount)
            }
            for (index, route) in recipe.routes.enumerated() {
                guard let source = channels[route.reference] else { throw MixerFailure.incompletePCM }
                var inputGain = inputGains[index]
                if speechGate == nil, let gain = inputGain.constant {
                    mono[0].withUnsafeMutableBufferPointer { samples in
                        for frame in samples.indices { samples[frame] = source[offset + frame] * gain }
                    }
                } else {
                    mono[0].withUnsafeMutableBufferPointer { samples in
                        for frame in samples.indices {
                            let position = renderFrame + Int64(offset + frame)
                            let allowed = speechGate == nil || speechGate?.speakerProgramFrames?.contains(position) == true
                            samples[frame] = (allowed ? source[offset + frame] : 0) * inputGain.next()
                        }
                    }
                    inputGains[index] = inputGain
                }
                for unit in speakerUnits[index] { try render(&mono, through: unit) }
                delays[index].process(&mono[0])
                var leftGain = leftGains[index], rightGain = rightGains[index]
                sum.withUnsafeMutableBufferPointer { planes in
                    mixSpeaker(&mono[0], left: &planes[0], right: &planes[1],
                        leftGain: &leftGain, rightGain: &rightGain, gate: speechGate, offset: offset)
                }
                leftGains[index] = leftGain
                rightGains[index] = rightGain
                speakerMeterDelays[index].process(&mono[0])
                metered[index].append(mono[0].dropFirst(skip))
            }
            for (index, route) in recipe.audioTracks.enumerated() {
                guard let input = audioTracks[route.track] else { throw MixerFailure.incompletePCM }
                for channel in 0..<2 {
                    let source = input[channel][offset..<(offset + blockCount)]
                    stereo[channel].replaceSubrange(stereo[channel].indices, with: source)
                }
                for unit in audioTrackUnits[index] { try render(&stereo, through: unit) }
                for channel in 0..<2 {
                    audioTrackDelays[index][channel].process(&stereo[channel])
                    try mixTrack(&stereo[channel], into: &sum[channel], gain: &audioTrackGains[index][channel])
                    audioTrackMeterDelays[index][channel].process(&stereo[channel])
                    trackMeters[index][channel].append(stereo[channel].dropFirst(skip))
                }
            }
            for unit in masterUnits { try render(&sum, through: unit) }
            let l = sum[0], r = sum[1]
            for frame in 0..<blockCount {
                let gain = master.next()
                let left = l[frame] * gain, right = r[frame] * gain
                guard left.isFinite, right.isFinite else { throw MixerFailure.nonfinitePCM }
                if frame >= skip {
                    outputLeft[written] = left
                    outputRight[written] = right
                    written += 1
                }
            }
        }
        masterGain = master
        renderFrame += Int64(count)
        emitted += Int64(outputLeft.count)
        return MixerPCMOutput(firstFrame: firstFrame, channels: [outputLeft, outputRight],
            speakerMeters: Dictionary(uniqueKeysWithValues: zip(recipe.routes, metered).map {
                ($0.0.speaker, MixerMeter($0.1))
            }), audioTrackMeters: Dictionary(uniqueKeysWithValues: zip(recipe.audioTracks, trackMeters).map {
                ($0.0.track, $0.1.map(MixerMeter.init))
            }))
    }

    private func mixSpeaker(_ samples: inout [Float], left: inout [Float], right: inout [Float],
                            leftGain: inout GainRamp, rightGain: inout GainRamp,
                            gate: EpisodeProductionProjection?, offset: Int) {
        if gate == nil, let leftScale = leftGain.constant, let rightScale = rightGain.constant {
            samples.withUnsafeMutableBufferPointer { samples in
                left.withUnsafeMutableBufferPointer { left in
                    right.withUnsafeMutableBufferPointer { right in
                        for frame in samples.indices {
                            let value = samples[frame]
                            let l = value * leftScale, r = value * rightScale
                            left[frame] += l
                            right[frame] += r
                            samples[frame] = max(abs(l), abs(r))
                        }
                    }
                }
            }
            return
        }
        for frame in samples.indices {
            let speech = samples[frame] * (gate?.speechGain(atProgramFrame:
                programPosition(at: Int64(offset + frame - parallelLatency))) ?? 1)
            let l = speech * leftGain.next()
            let r = speech * rightGain.next()
            left[frame] += l
            right[frame] += r
            samples[frame] = max(abs(l), abs(r))
        }
    }

    private func mixTrack(_ samples: inout [Float], into sum: inout [Float], gain: inout GainRamp) throws {
        for frame in samples.indices {
            let sample = samples[frame] * gain.next()
            guard sample.isFinite else { throw MixerFailure.nonfinitePCM }
            sum[frame] += sample
            samples[frame] = sample
        }
    }
}

struct GainRamp {
    private var value: Float
    private var target: Float
    private var remaining = 0
    var constant: Float? { remaining == 0 ? value : nil }
    init(_ value: Float) { self.value = value; target = value }
    mutating func reset() { value = target; remaining = 0 }
    mutating func set(_ target: Float) {
        guard target != self.target else { return }
        self.target = target
        remaining = 480
    }
    mutating func next() -> Float {
        if remaining > 0 {
            value += (target - value) / Float(remaining)
            remaining -= 1
        }
        return value
    }
}

struct FrameDelay {
    private var samples: [Float]
    private var cursor = 0
    init(frames: Int) { samples = .init(repeating: 0, count: frames) }
    mutating func reset() {
        samples = .init(repeating: 0, count: samples.count)
        cursor = 0
    }
    mutating func process(_ block: inout [Float]) {
        guard !samples.isEmpty else { return }
        for index in block.indices {
            swap(&block[index], &samples[cursor])
            cursor += 1
            if cursor == samples.count { cursor = 0 }
        }
    }
}

/// No whole-program collection or file writing. The sink must stage results and publish only after
/// this call returns successfully; cancellation/staleness may invalidate previously delivered blocks.
public enum MixerOfflineRenderer {
    public static func render(
        recipe: MixerRecipe,
        isCurrent: @escaping @Sendable () async throws -> Bool,
        input: @escaping @Sendable (Range<Int64>) async throws -> MixerPCMWindow,
        sink: @Sendable (MixerPCMOutput) async throws -> Void
    ) async throws {
        let processor = try await MixerProcessor.load(recipe: recipe, offlineRendering: true)
        try await withThrowingTaskGroup(of: MixerPCMWindow.self) { group in
            let start = recipe.programFrames.lowerBound - Int64(recipe.policy.prerollFrames)
            var next = start
            @Sendable func prepare(_ frames: Range<Int64>) async throws -> MixerPCMWindow {
                try Task.checkCancellation()
                guard try await isCurrent() else { throw MixerFailure.staleDependencies }
                let window = try await input(frames)
                try Task.checkCancellation()
                guard window.frames == frames else { throw MixerFailure.discontinuousPCM }
                return window
            }
            let first = next..<min(next + Int64(MixerRecipe.maximumWindowFrames), recipe.programFrames.upperBound)
            group.addTask { try await prepare(first) }
            while let window = try await group.next() {
                try Task.checkCancellation()
                guard window.frames.lowerBound == next else { throw MixerFailure.discontinuousPCM }
                guard try await isCurrent() else { throw MixerFailure.staleDependencies }
                next = window.frames.upperBound
                if next < recipe.programFrames.upperBound {
                    let frames = next..<min(next + Int64(MixerRecipe.maximumWindowFrames), recipe.programFrames.upperBound)
                    // Only one next window is prepared while the current one is mixed and written.
                    group.addTask { try await prepare(frames) }
                }
                let output = try await processor.process(window)
                try Task.checkCancellation()
                guard try await isCurrent() else { throw MixerFailure.staleDependencies }
                if output.frameCount > 0 { try await sink(output) }
            }
        }
        while let output = try await processor.finishNext() {
            try Task.checkCancellation()
            guard try await isCurrent() else { throw MixerFailure.staleDependencies }
            if output.frameCount > 0 { try await sink(output) }
        }
        try Task.checkCancellation()
        guard try await isCurrent() else { throw MixerFailure.staleDependencies }
    }
}
