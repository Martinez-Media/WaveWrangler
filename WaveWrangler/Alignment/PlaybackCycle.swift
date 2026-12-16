import Foundation
import WWAlignPipeline
import WWCore
import WWMix
import WWSources

struct PlaybackCycleCursor {
    var frame: Int64
    let end: Int64
    private var cycle: Range<Int64>?
    private var armed = false

    init(frame: Int64, end: Int64) {
        self.frame = frame
        self.end = end
    }

    mutating func prepare(cycle: Range<Int64>?) {
        if cycle != self.cycle {
            self.cycle = cycle
            armed = cycle.map { !$0.isEmpty && frame <= $0.upperBound && $0.upperBound <= end } ?? false
        }
        if let cycle, armed, frame == cycle.upperBound { frame = cycle.lowerBound }
    }

    mutating func next(maximumFrames: Int64, cycle: Range<Int64>?) -> Range<Int64>? {
        prepare(cycle: cycle)
        let boundary = armed ? min(end, cycle?.upperBound ?? end) : end
        guard maximumFrames > 0, frame < boundary else { return nil }
        let result = frame..<min(boundary, frame + maximumFrames)
        frame = result.upperBound
        return result
    }
}

/// Ungained samples in original aligned coordinates, before cuts or speaker
/// mutes. The runtime checks current access and the accepted map on both sides.
struct PlaybackDialogueCache {
    struct Key: Equatable {
        let source: MixerSourceSnapshot
        let generation: DeviceAccessGeneration
        let channel: Int
        let media: EpisodeMediaInputs
    }
    private struct Entry {
        let key: Key
        let frames: Range<Int64>
        let samples: [Float]
    }
    private var entries: [Entry] = []
    private var count = 0
    private let sampleLimit = (16 << 20) / MemoryLayout<Float>.stride

    mutating func insert(_ samples: [Float], frames: Range<Int64>, key: Key) {
        guard !frames.isEmpty, samples.count == frames.count, samples.count <= sampleLimit else { return }
        while entries.count >= 64 || count + samples.count > sampleLimit {
            count -= entries.removeFirst().samples.count
        }
        entries.append(Entry(key: key, frames: frames, samples: samples))
        count += samples.count
    }

    func samples(for frames: Range<Int64>, key: Key) -> [Float]? {
        var cursor = frames.lowerBound
        var result: [Float] = []
        while cursor < frames.upperBound {
            guard let hit = entries.last(where: { $0.frames.contains(cursor) && $0.key == key }) else { return nil }
            if hit.frames == frames { return hit.samples }
            let end = min(frames.upperBound, hit.frames.upperBound)
            let lower = Int(cursor - hit.frames.lowerBound)
            result.append(contentsOf: hit.samples[lower..<(lower + Int(end - cursor))])
            cursor = end
        }
        return result
    }
}

/// A small, controller-owned raw working set survives Stop. It retains no readers or access grants.
actor ProductionPlaybackPCMCache {
    private var windows: [MixerPCMWindow] = []
    private let capacity = MixerLiveTiming.sourcePrefetchWindows + 3
    private var generations: [SourceID: DeviceAccessGeneration]?

    func bind(to session: PlaybackVerification, recipe: MixerRecipe) throws {
        var current: [SourceID: DeviceAccessGeneration] = [:]
        for source in recipe.routes.map(\.source) + recipe.audioSources {
            guard let input = session.input(source.source), input.snapshot == source else {
                throw MixerFailure.staleDependencies
            }
            guard let generation = input.access.mutationGeneration else {
                generations = nil
                windows.removeAll()
                return
            }
            current[source.source] = generation
        }
        if generations != current { windows.removeAll() }
        generations = current
    }

    /// Transfer only whole, identical program spans. A shifted join or a moved clip
    /// must go back through the source renderer, never a same-offset cache hit.
    func retainingUnchangedWindows(from prior: MixerRecipe, to next: MixerRecipe) throws -> ProductionPlaybackPCMCache {
        guard next.isCutRevision(of: prior), let old = prior.composition, let new = next.composition,
              old.clips == new.clips else { return ProductionPlaybackPCMCache() }
        let retained = try windows.filter { window in
            try old.timeline.segments(in: window.frames) == new.timeline.segments(in: window.frames)
        }
        return ProductionPlaybackPCMCache(windows: retained, generations: generations)
    }

    init() {}
    private init(windows: [MixerPCMWindow], generations: [SourceID: DeviceAccessGeneration]?) {
        self.windows = windows
        self.generations = generations
    }

    func window(_ frames: Range<Int64>, startup: ProductionPlaybackStartup?,
                prepare: @Sendable (Range<Int64>) async throws -> MixerPCMWindow) async throws -> MixerPCMWindow {
        try Task.checkCancellation()
        if let index = windows.firstIndex(where: { $0.frames == frames }) {
            let window = windows.remove(at: index)
            windows.append(window)
            startup?.reusedWindow()
            return window
        }
        let window = try await prepare(frames)
        try Task.checkCancellation()
        guard window.frames == frames else { throw MixerFailure.discontinuousPCM }
        windows.removeAll { $0.frames == frames }
        windows.append(window)
        if windows.count > capacity { windows.removeFirst(windows.count - capacity) }
        return window
    }

    #if DEBUG
    var retainedWindowCount: Int { windows.count }
    #endif
}

/// Anchor the grid at Play, not episode zero. The first two windows never
/// require a third decode; a cycle may still wrap to before the starting point.
private struct PlaybackGrid {
    let bounds: Range<Int64>
    let width: Int64
    let origin: Int64

    func tile(at frame: Int64) -> Range<Int64> {
        let offset = frame - origin
        let index = offset < 0 ? (offset - width + 1) / width : offset / width
        let key = origin + index * width
        return max(bounds.lowerBound, key)..<min(bounds.upperBound, key + width)
    }
}

/// Retain ungained cycle tiles and the current decode tile, never rendered/frozen controls.
actor ProductionCyclePCMCache {
    private var tiles: [Int64: MixerPCMWindow] = [:]
    private let grid: PlaybackGrid
    private let prepare: @Sendable (Range<Int64>) async throws -> MixerPCMWindow

    init(bounds: Range<Int64>, origin: Int64? = nil,
         prepare: @escaping @Sendable (Range<Int64>) async throws -> MixerPCMWindow) {
        grid = .init(bounds: bounds, width: Int64(MixerLiveTiming.sourceWindowFrames), origin: origin ?? bounds.lowerBound)
        self.prepare = prepare
    }

    func window(_ frames: Range<Int64>, retaining cycle: Range<Int64>?) async throws -> MixerPCMWindow {
        guard !frames.isEmpty, frames.lowerBound >= grid.bounds.lowerBound,
              frames.upperBound <= grid.bounds.upperBound else { throw MixerFailure.incompletePCM }
        tiles = tiles.filter { _, tile in
            tile.frames.contains(frames.lowerBound) || (cycle.map { $0.overlaps(tile.frames) } ?? false)
        }
        var channels: [ChannelReference: [Float]] = [:]
        var tracks: [AudioTrackID: [[Float]]] = [:]
        var next = frames.lowerBound
        while next < frames.upperBound {
            let range = grid.tile(at: next)
            let key = range.lowerBound
            let tile: MixerPCMWindow
            if let cached = tiles[key] { tile = cached }
            else {
                tile = try await prepare(range)
                try Task.checkCancellation()
                guard tile.frames == range else { throw MixerFailure.discontinuousPCM }
                guard tile.channels.values.allSatisfy({ $0.count == range.count }),
                      tile.audioTracks.values.allSatisfy({
                          $0.count == 2 && $0.allSatisfy({ $0.count == range.count })
                      }) else { throw MixerFailure.incompletePCM }
                tiles[key] = tile
            }
            if tile.frames == frames { return tile }
            let last = min(frames.upperBound, range.upperBound)
            let slice = Int(next - key)..<Int(last - key)
            for (reference, samples) in tile.channels { channels[reference, default: []].append(contentsOf: samples[slice]) }
            for (track, samples) in tile.audioTracks {
                var stereo = tracks[track] ?? [[], []]
                for channel in stereo.indices { stereo[channel].append(contentsOf: samples[channel][slice]) }
                tracks[track] = stereo
            }
            next = last
        }
        return .init(frames: frames, channels: channels, audioTracks: tracks)
    }

    #if DEBUG
    var retainedTileCount: Int { tiles.count }
    #endif
}

struct SourcePCMWindow: PlaybackPCMWindow {
    let frames: Range<Int64>
    let clips: [SourceID: AlignmentAudioClip]
}

actor SourceCyclePCMCache {
    private var tiles: [Int64: [SourceID: AlignmentAudioClip]] = [:]
    private let grid: PlaybackGrid
    private let prepare: @Sendable ([SourceID], Range<Int64>) async throws -> [SourceID: AlignmentAudioClip]

    init(bounds: Range<Int64>, width: Int64, origin: Int64? = nil,
         prepare: @escaping @Sendable ([SourceID], Range<Int64>) async throws -> [SourceID: AlignmentAudioClip]) {
        grid = .init(bounds: bounds, width: width, origin: origin ?? bounds.lowerBound)
        self.prepare = prepare
    }

    func window(_ frames: Range<Int64>, sources: [SourceID], retaining cycle: Range<Int64>?) async throws -> SourcePCMWindow {
        guard !frames.isEmpty, frames.lowerBound >= grid.bounds.lowerBound, frames.upperBound <= grid.bounds.upperBound else {
            throw WaveformWindowError.invalidWindow
        }
        tiles = tiles.filter { key, _ in
            let range = grid.tile(at: key)
            return range.contains(frames.lowerBound) || (cycle?.overlaps(range) ?? false)
        }
        var result: [SourceID: AlignmentAudioClip] = [:]
        var next = frames.lowerBound
        while next < frames.upperBound {
            let range = grid.tile(at: next)
            let key = range.lowerBound
            var clips = tiles[key] ?? [:]
            let missing = sources.filter { clips[$0] == nil }
            if !missing.isEmpty {
                let prepared = try await prepare(missing, range)
                try Task.checkCancellation()
                guard Set(prepared.keys) == Set(missing),
                      prepared.values.allSatisfy({
                          $0.channelCount == 1 && $0.sampleRate == Double(MixerRecipe.sampleRate)
                              && $0.samples.count == range.count
                      }) else { throw WaveformWindowError.invalidSamples }
                clips.merge(prepared) { _, new in new }
                tiles[key] = clips
            }
            if frames == range, clips.count == sources.count { return .init(frames: frames, clips: clips) }
            let last = min(frames.upperBound, range.upperBound)
            let slice = Int(next - key)..<Int(last - key)
            for source in sources {
                guard var clip = clips[source] else { throw WaveformWindowError.invalidSamples }
                let samples = Array(clip.samples[slice])
                if var existing = result[source] {
                    existing.samples += samples
                    result[source] = existing
                } else {
                    clip.samples = samples
                    result[source] = clip
                }
            }
            next = last
        }
        return .init(frames: frames, clips: result)
    }
}
