import Foundation
import Synchronization
import Testing
import WWAlignPipeline
import WWCore
import WWMix
@testable import WaveWrangler

@MainActor
@Suite("Persistent playback cycles (synthetic only)", .serialized)
struct PlaybackCycleHostedTests {
    @Test(arguments: [480_004..<480_010, -480_010 ..< -480_004] as [Range<Int64>])
    func productionPlaybackPreservesExactEpisodeEndpoints(_ extent: Range<Int64>) throws {
        let start = Double(extent.lowerBound) / 48_000
        let end = Double(extent.upperBound) / 48_000
        #expect(try ProductionPlaybackBounds.frames(in: extent, start: start) == extent)
        #expect(try ProductionPlaybackBounds.frames(in: extent, start: start, end: end) == extent)
        #expect(try ProductionPlaybackBounds.frames(in: extent, start: end) == extent)
        #expect(try ProductionPlaybackBounds.frames(in: extent, start: start - 1, end: end + 1) == extent)
        #expect(throws: WaveformWindowError.invalidWindow) {
            try ProductionPlaybackBounds.frames(in: extent, start: start - 1, end: start)
        }
    }

    @Test func restartCacheRetainsOnlyABoundedRawWorkingSetAndHonorsCancellation() async throws {
        let cache = ProductionPlaybackPCMCache()
        let decodes = Mutex(0)
        let reference = ChannelReference(sourceID: SourceID(), channel: .unknown)
        let prepare: @Sendable (Range<Int64>) async throws -> MixerPCMWindow = { frames in
            decodes.withLock { $0 += 1 }
            return .init(frames: frames, channels: [reference: frames.map { Float($0) }])
        }
        for frame: Int64 in 0..<12 {
            _ = try await cache.window(frame..<(frame + 1), startup: nil, prepare: prepare)
        }
        #expect(await cache.retainedWindowCount == 8)
        let startup = ProductionPlaybackStartup()
        let warm = try await cache.window(11..<12, startup: startup, prepare: prepare)
        #expect(warm.channels[reference] == [11])
        #expect(decodes.withLock { $0 } == 12 && startup.snapshot.cachedWindows == 1)
        _ = try await cache.window(0..<1, startup: nil, prepare: prepare)
        #expect(decodes.withLock { $0 } == 13, "Evicted PCM must be prepared again.")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await cache.window(11..<12, startup: nil, prepare: prepare)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(decodes.withLock { $0 } == 13)
    }

    @Test func cutCacheKeepsOnlyUnchangedOriginalFrameMappings() async throws {
        let f = try await MixerHostedTests().ready(durationSeconds: 8)
        defer { f.close() }
        let model = f.document.store.residentModel
        let episode = try #require(model.episode(f.model.episodeID))
        let revision = try #require(episode.alignment?.acceptedRevision)
        let prior = try await f.runtime.mixerRecipe(model: model, episode: episode.id, programFrames: 0..<144_000)
        let cut = ManualEpisodeCut(alignmentRevision: revision, startFrame: 60_000, endFrame: 66_000)
        let edited = try model.settingCleanup(EpisodeCleanup(manualCuts: [cut]), in: episode.id)
        let next = try await f.runtime.mixerRecipe(model: edited, episode: episode.id, programFrames: 0..<144_000)
        let cache = ProductionPlaybackPCMCache()
        let ranges: [Range<Int64>] = [0..<48_000, 48_000..<96_000, 96_000..<144_000]
        let runtime = f.runtime
        for range in ranges {
            _ = try await cache.window(range, startup: nil) { frames in
                try await runtime.productionPCM(recipe: prior, model: model, frames: frames)
            }
        }
        let carried = try await cache.retainingUnchangedWindows(from: prior, to: next)
        let prepared = Mutex<[Range<Int64>]>([])
        for range in ranges {
            let actual = try await carried.window(range, startup: nil) { frames in
                prepared.withLock { $0.append(frames) }
                return try await runtime.productionPCM(recipe: next, model: edited, frames: frames)
            }
            let expected = try await runtime.productionPCM(recipe: next, model: edited, frames: range)
            let matches = actual.channels == expected.channels
            #expect(matches)
        }
        #expect(prepared.withLock { $0 } == Array(ranges.dropFirst()))
    }

    @Test func cyclesCatchAtTheEndWithoutSeekingAtEnableTime() {
        var cursor = PlaybackCycleCursor(frame: 0, end: 100)
        #expect(cursor.next(maximumFrames: 15, cycle: 10..<20) == 0..<15)
        #expect(cursor.next(maximumFrames: 15, cycle: 10..<20) == 15..<20)
        #expect(cursor.next(maximumFrames: 15, cycle: 10..<20) == 10..<20)
        #expect(cursor.next(maximumFrames: 15, cycle: nil) == 20..<35)
        #expect(cursor.next(maximumFrames: 15, cycle: 5..<10) == 35..<50)
        #expect(cursor.next(maximumFrames: 80, cycle: 40..<100) == 50..<100)
        #expect(cursor.next(maximumFrames: 80, cycle: 40..<100) == 40..<100)
        #expect(cursor.next(maximumFrames: 80, cycle: nil) == nil)

        var changed = PlaybackCycleCursor(frame: 12, end: 100)
        #expect(changed.next(maximumFrames: 3, cycle: nil) == 12..<15)
        #expect(changed.next(maximumFrames: 9, cycle: 10..<20) == 15..<20)
        #expect(changed.next(maximumFrames: 9, cycle: 5..<25) == 20..<25)
        #expect(changed.next(maximumFrames: 9, cycle: 5..<25) == 5..<14)
        #expect(changed.next(maximumFrames: 0, cycle: 5..<25) == nil)

        var boundary = PlaybackCycleCursor(frame: 100, end: 100)
        #expect(boundary.next(maximumFrames: 100, cycle: 40..<100) == 40..<100)
    }

    @Test func programClockWrapsOnTheExactScheduledFrameAndPrunesHeardPasses() {
        let rate = Double(MixerRecipe.sampleRate)
        var timeline = PlaybackProgramTimeline()
        timeline.append(.init(playbackFrame: 0, programFrame: 0), heardFrame: nil)
        timeline.append(.init(playbackFrame: 96_000, programFrame: 48_000), heardFrame: 48_000)
        #expect(timeline.programSeconds(at: 95_999 / rate) == 95_999 / rate)
        #expect(timeline.programSeconds(at: 2) == 1)
        timeline.append(.init(playbackFrame: 144_000, programFrame: 48_000), heardFrame: 120_000)
        #expect(timeline.segments.count == 2)
        #expect(timeline.programSeconds(at: 3.25) == 1.25)
        timeline.append(.init(playbackFrame: 156_000, programFrame: 60_000), heardFrame: nil)
        #expect(timeline.segments.count == 2)
    }

    @Test func offGridStartUsesTwoTilesAndWrapsBeforeItsOrigin() async throws {
        let reads = Mutex<[Range<Int64>]>([])
        let reference = ChannelReference(sourceID: SourceID(), statedChannel: 0)
        let cache = ProductionCyclePCMCache(bounds: -500..<160_000, origin: 17_333) { frames in
            reads.withLock { $0.append(frames) }
            return .init(frames: frames, channels: [reference: frames.map { Float($0) }])
        }
        for first: Int64 in [17_333, 65_333] {
            _ = try await cache.window(first..<(first + 48_000), retaining: nil)
        }
        let initial = reads.withLock { $0 }
        #expect(initial == [17_333..<65_333, 65_333..<113_333])
        let wrap: Range<Int64> = -500..<17_350
        let result = try await cache.window(wrap, retaining: wrap)
        let matches = result.channels[reference] == wrap.map { Float($0) }
        #expect(matches)
    }

    @Test func rawCycleTilesAreReusedAcrossPassesAndReleasedWhenTheCycleMoves() async throws {
        let decodes = Mutex(0)
        let reference = ChannelReference(sourceID: SourceID(), channel: .unknown)
        let track = AudioTrackID()
        let cache = ProductionCyclePCMCache(bounds: 0..<240_000) { frames in
            decodes.withLock { $0 += 1 }
            let samples = frames.map { Float($0 % 1000) }
            return .init(frames: frames, channels: [reference: samples],
                         audioTracks: [track: [samples, samples.map { -$0 }]])
        }
        let cycle: Range<Int64> = 47_990..<96_010
        let first = try await cache.window(cycle, retaining: cycle)
        for _ in 0..<3 {
            let repeated = try await cache.window(cycle, retaining: cycle)
            #expect(repeated.channels == first.channels && repeated.audioTracks == first.audioTracks)
        }
        #expect(first.channels[reference] == cycle.map { Float($0 % 1000) })
        #expect(decodes.withLock { $0 } == 3)
        _ = try await cache.window(144_010..<144_020, retaining: 144_010..<144_020)
        let retained = await cache.retainedTileCount
        #expect(retained == 1 && decodes.withLock { $0 } == 4)
        _ = try await cache.window(192_010..<192_020, retaining: nil)
        let disabled = await cache.retainedTileCount
        #expect(disabled == 1)
        await #expect(throws: MixerFailure.incompletePCM) {
            try await cache.window(239_990..<240_010, retaining: nil)
        }
    }

    @Test func longCyclesRetainTheWrapPointWithinThePCMByteBudget() async throws {
        let width: Int64 = 48_000
        let bytes = Int(width) * MemoryLayout<Float>.stride
        let reference = ChannelReference(sourceID: SourceID(), channel: .unknown)
        let track = AudioTrackID()
        let reads = Mutex<[Int64]>([])
        let cycle: Range<Int64> = 0..<(8 * width)
        let cache = ProductionCyclePCMCache(bounds: cycle, byteLimit: 6 * bytes) { frames in
            reads.withLock { $0.append(frames.lowerBound) }
            let samples = [Float](repeating: Float(frames.lowerBound), count: frames.count)
            return .init(frames: frames, channels: [reference: samples], audioTracks: [track: [samples, samples]])
        }
        for index in 0..<8 {
            let first = Int64(index) * width
            _ = try await cache.window(first..<(first + width), retaining: cycle)
            #expect(await cache.retainedByteCount <= 6 * bytes)
        }
        _ = try await cache.window(0..<width, retaining: cycle)
        #expect(reads.withLock { $0.count } == 8)
        _ = try await cache.window(width..<(2 * width), retaining: cycle)
        #expect(reads.withLock { $0.last } == width)
    }

    @Test func rawSourceCyclesRetainChannelMetadataAndReuseUngainedTiles() async throws {
        let decodes = Mutex(0)
        let source = SourceID()
        let cache = SourceCyclePCMCache(bounds: 0..<240_000, width: 48_000) { sources, frames in
            decodes.withLock { $0 += 1 }
            return Dictionary(uniqueKeysWithValues: sources.map {
                ($0, AlignmentAudioClip(sampleRate: 48_000, samples: frames.map { Float($0 % 1000) },
                    sourceChannel: 1, sourceChannelCount: 2))
            })
        }
        let cycle: Range<Int64> = 47_990..<96_010
        for _ in 0..<3 {
            let window = try await cache.window(cycle, sources: [source], retaining: cycle)
            #expect(window.frames == cycle)
            #expect(window.clips[source]?.samples == cycle.map { Float($0 % 1000) })
            #expect(window.clips[source]?.sourceChannel == 1 && window.clips[source]?.sourceChannelCount == 2)
        }
        #expect(decodes.withLock { $0 } == 3)
        await #expect(throws: WaveformWindowError.invalidWindow) {
            try await cache.window(239_990..<240_010, sources: [source], retaining: nil)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func runningTransportsCatchNewCyclesWithoutRebuildingAndContinueWhenDisabled(
        enabledAtStart: Bool, production: Bool
    ) async throws {
        let helper = MixerHostedTests()
        let f = try await helper.ready(durationSeconds: 8)
        defer { f.close() }
        f.model.waveformPlayheadSeconds = 0
        f.model.listening.setCycleRange(0.6...1.0)
        f.model.listening.cycleEnabled = enabledAtStart
        if production { f.model.playProductionMix() } else { f.model.playEnabledTracks() }
        try await helper.wait { f.model.isAuditioning || f.model.lastError != nil }
        try #require(f.model.isAuditioning, Comment(rawValue: f.model.lastError ?? f.model.auditionLabel))
        let processor = f.model.mixer.processor
        if production { try #require(processor != nil) }
        let initialClock = f.model.playbackClockForTesting
        let clock = try #require(initialClock)
        #expect(clock.playhead() < 0.6, "An enabled cycle must not seek directly to its beginning.")
        if !enabledAtStart { f.model.listening.cycleEnabled = true }
        var previous = clock.playhead()
        var wraps = 0
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while wraps < 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            let currentClock = f.model.playbackClockForTesting
            let current = try #require(currentClock, Comment(rawValue: f.model.lastError ?? f.model.auditionLabel))
            if current.playhead() < previous - 0.15 { wraps += 1 }
            previous = current.playhead()
            let playing = f.model.isAuditioning
            let preparing = f.model.isPreparingAudition
            #expect(playing && !preparing)
            #expect(current.startedAt == clock.startedAt)
            if production { #expect(f.model.mixer.processor === processor) }
        }
        #expect(wraps == 3, Comment(rawValue: f.model.lastError ?? f.model.auditionLabel))
        f.model.listening.setCycleRange(1.0...1.4)
        try await helper.wait { f.model.waveformPlayheadSeconds > 1.15 || !f.model.isAuditioning }
        #expect(f.model.isAuditioning && f.model.playbackClockForTesting?.startedAt == clock.startedAt)
        f.model.listening.cycleEnabled = false
        try await helper.wait { f.model.waveformPlayheadSeconds > 1.7 || !f.model.isAuditioning }
        let continued = f.model.isAuditioning
        #expect(continued && f.model.waveformPlayheadSeconds > 1.7)
        #expect(f.model.playbackClockForTesting?.startedAt == clock.startedAt)
        f.model.stopAudition()
    }

    @Test(arguments: [false, true])
    func cyclesEndingAtTheEpisodeEndFinishNormallyAfterDisabling(production: Bool) async throws {
        let helper = MixerHostedTests()
        let f = try await helper.ready(durationSeconds: 2)
        defer { f.close() }
        f.model.listening.setCycleRange(1.2...2)
        f.model.listening.cycleEnabled = true
        if production { f.model.playProductionMix() } else { f.model.playEnabledTracks() }
        try await helper.wait { f.model.isAuditioning || f.model.lastError != nil }
        let initialClock = f.model.playbackClockForTesting
        let clock = try #require(initialClock)
        var previous = clock.playhead()
        var wrapped = false
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !wrapped, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            let position = f.model.playbackClockForTesting?.playhead() ?? previous
            wrapped = position < previous - 0.3
            previous = position
        }
        try #require(wrapped, Comment(rawValue: f.model.lastError ?? f.model.auditionLabel))
        f.model.listening.cycleEnabled = false
        try await helper.wait { !f.model.canStopAudition }
        #expect(f.model.lastError == nil && abs(f.model.waveformPlayheadSeconds - 2) < 0.001)
    }
}
