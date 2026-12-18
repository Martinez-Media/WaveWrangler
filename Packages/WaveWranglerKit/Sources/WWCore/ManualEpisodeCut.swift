import Foundation

/// A human-requested removal on the original aligned 48 kHz listening grid.
/// Alignment and source recordings stay unchanged; a marker may retain its review provenance.
public struct ManualEpisodeCut: Sendable, Equatable, Codable, Identifiable {
    public let id: UUID
    public let markerID: UUID?
    public let alignmentRevision: Int
    public let startFrame: Int64
    public let endFrame: Int64

    public static let frameRate: Int64 = 48_000
    public static let frameLimit = frameRate * 86_400

    public init(id: UUID = UUID(), markerID: UUID? = nil, alignmentRevision: Int,
                startFrame: Int64, endFrame: Int64) {
        self.id = id
        self.markerID = markerID
        self.alignmentRevision = alignmentRevision
        self.startFrame = startFrame
        self.endFrame = endFrame
    }

    public var isValid: Bool {
        alignmentRevision > 0 && startFrame >= -Self.frameLimit
            && endFrame <= Self.frameLimit && endFrame > startFrame
    }

    public var alignedStart: Double { Double(startFrame) / Double(Self.frameRate) }
    public var alignedEnd: Double { Double(endFrame) / Double(Self.frameRate) }

    /// Use original aligned edges: both sides of a removed span display at the same seam.
    public static func expansionLimits(around interval: ClosedRange<Double>, among cuts: [Self],
                                       excluding id: UUID? = nil) -> ClosedRange<Double> {
        var lower = -Double.infinity
        var upper = Double.infinity
        for cut in cuts where cut.id != id {
            if cut.alignedEnd <= interval.lowerBound { lower = max(lower, cut.alignedEnd) }
            if cut.alignedStart >= interval.upperBound { upper = min(upper, cut.alignedStart) }
        }
        return lower...upper
    }
}

/// One ripple prescription shared by every track, including hidden and muted tracks.
/// Signed aligned coordinates are preserved before the first cut. Seams belong to the following audio.
public struct ManualCutTimeline: Sendable, Equatable {
    public let removals: [Range<Int64>]
    public static let unedited = Self(removals: [])
    private let removedThrough: [Int64]

    private init(removals: [Range<Int64>]) {
        self.removals = removals
        var removed: Int64 = 0
        removedThrough = removals.map {
            removed += $0.upperBound - $0.lowerBound
            return removed
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.removals == rhs.removals }

    public init(cuts: [ManualEpisodeCut]) throws(DomainError) {
        guard cuts.allSatisfy(\.isValid) else { throw .invalidCleanup }
        var merged: [Range<Int64>] = []
        for cut in cuts.sorted(by: { $0.startFrame < $1.startFrame }) {
            if let last = merged.last, cut.startFrame <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, cut.endFrame)
            } else {
                merged.append(cut.startFrame..<cut.endFrame)
            }
        }
        self.init(removals: merged)
    }

    public func editedFrame(forAlignedFrame frame: Int64) -> Int64 {
        edit(atAlignedFrame: frame).frame
    }

    package func edit(atAlignedFrame frame: Int64) -> (frame: Int64, removal: Range<Int64>?) {
        let index = removals.firstOrderedIndex { $0.upperBound > frame }
        let removed = index == 0 ? 0 : removedThrough[index - 1]
        if index < removals.count, frame >= removals[index].lowerBound {
            return (removals[index].lowerBound - removed, removals[index])
        }
        return (frame - removed, nil)
    }

    private func firstCut(afterEditedFrame frame: Int64) -> Int {
        // The end minus the cumulative removal is the collapsed seam. Equality skips it.
        removals.indices.firstOrderedIndex { removals[$0].upperBound - removedThrough[$0] > frame }
    }

    public func alignedFrame(forEditedFrame frame: Int64) -> Int64 {
        let index = firstCut(afterEditedFrame: frame)
        return index == 0 ? frame : frame + removedThrough[index - 1]
    }

    public func editedTime(forAlignedTime time: Double) -> Double {
        var removed = 0.0
        for span in removals {
            let lo = Double(span.lowerBound) / Double(ManualEpisodeCut.frameRate)
            let hi = Double(span.upperBound) / Double(ManualEpisodeCut.frameRate)
            if time < lo { break }
            removed += min(time, hi) - lo
            if time < hi { break }
        }
        return time - removed
    }

    public func alignedTime(forEditedTime time: Double) -> Double {
        var removed = 0.0
        for span in removals {
            let lo = Double(span.lowerBound) / Double(ManualEpisodeCut.frameRate)
            if time < lo - removed { break }
            removed += Double(span.count) / Double(ManualEpisodeCut.frameRate)
        }
        return time + removed
    }

    /// Split a bounded listening request without ever decoding the removed interval.
    public func alignedRanges(forEditedFrames frames: Range<Int64>) -> [Range<Int64>] {
        var result: [Range<Int64>] = []
        var cursor = frames.lowerBound
        let first = firstCut(afterEditedFrame: cursor)
        var removed = first == 0 ? 0 : removedThrough[first - 1]
        for index in first..<removals.count {
            let seam = removals[index].lowerBound - removed
            if seam >= frames.upperBound { break }
            result.append((cursor + removed)..<removals[index].lowerBound)
            cursor = seam
            removed = removedThrough[index]
        }
        if cursor < frames.upperBound {
            result.append((cursor + removed)..<(frames.upperBound + removed))
        }
        return result
    }

    public func keptAlignedRanges(in range: ClosedRange<Double>) -> [ClosedRange<Double>] {
        var result: [ClosedRange<Double>] = []
        var cursor = range.lowerBound
        let first = removals.firstOrderedIndex { Double($0.upperBound) / Double(ManualEpisodeCut.frameRate) > cursor }
        for span in removals[first...] {
            let lo = Double(span.lowerBound) / Double(ManualEpisodeCut.frameRate)
            let hi = Double(span.upperBound) / Double(ManualEpisodeCut.frameRate)
            if lo > range.upperBound { break }
            if lo > cursor { result.append(cursor...min(lo, range.upperBound)) }
            cursor = max(cursor, hi)
            if cursor > range.upperBound { break }
        }
        if cursor <= range.upperBound { result.append(cursor...range.upperBound) }
        return result
    }
}

extension RandomAccessCollection where Index == Int {
    /// First true position in a false-then-true partition, or endIndex.
    @inlinable package func firstOrderedIndex(where predicate: (Element) -> Bool) -> Int {
        var lo = startIndex, hi = endIndex
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if predicate(self[mid]) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }
}

extension Episode {
    public var activeManualCuts: [ManualEpisodeCut] {
        (cleanup?.manualCuts ?? []).filter { $0.alignmentRevision == alignment?.acceptedRevision }
    }

    public func manualCutTimeline(revealing cutID: UUID? = nil) throws(DomainError) -> ManualCutTimeline {
        try ManualCutTimeline(cuts: activeManualCuts.filter { $0.id != cutID })
    }
}
