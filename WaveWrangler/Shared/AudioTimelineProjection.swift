import Foundation
import WWCommonEdit
import WWCore

/// Immutable presentation geometry only. Clip placement, track names, selection and live controls
/// are deliberately absent so they cannot invalidate static dialogue/word/marker geometry.
struct AudioTimelineProjection: Sendable, Equatable {
    static let unedited = AudioTimelineProjection()
    let cuts: ManualCutTimeline
    var removals: [Range<Int64>] { cuts.removals }
    private let canonicalCuts: ManualCutTimeline
    private let dialogue: [ProgramDialogueSpan]
    private let insertions: [ProgramInsertion]
    private let insertionBoundaries: [Double]
    private let insertedSeconds: [Double]
    private let usesProgram: Bool
    private let cutGeometry: CutGeometry
    private let canonicalCutGeometry: CutGeometry
    private let dialogueBoundaries: [Double]

    private struct CutGeometry: Sendable {
        let ranges: [ClosedRange<Double>]
        let ends: [Double]
        let removedBefore: [Double]

        init(_ cuts: ManualCutTimeline) {
            ranges = cuts.removals.map { Double($0.lowerBound) / 48_000...Double($0.upperBound) / 48_000 }
            ends = ranges.map(\.upperBound)
            var totals = [0.0]
            var removed = 0.0
            for range in ranges {
                removed += range.upperBound - range.lowerBound
                totals.append(removed)
            }
            removedBefore = totals
        }

        func editedTime(_ time: Double) -> Double {
            let index = AudioTimelineProjection.firstIndex(in: ends) { $0 > time }
            let partial = index < ranges.count ? max(0, time - ranges[index].lowerBound) : 0
            return time - (removedBefore[index] + partial)
        }

        func keptRanges(in range: ClosedRange<Double>) -> [ClosedRange<Double>] {
            var result: [ClosedRange<Double>] = []
            var cursor = range.lowerBound
            let first = AudioTimelineProjection.firstIndex(in: ends) { $0 > cursor }
            for span in ranges[first...] {
                if span.lowerBound > range.upperBound { break }
                if span.lowerBound > cursor { result.append(cursor...min(span.lowerBound, range.upperBound)) }
                cursor = max(cursor, span.upperBound)
                if cursor > range.upperBound { break }
            }
            if cursor <= range.upperBound { result.append(cursor...range.upperBound) }
            return result
        }
    }

    private static func firstIndex(in sorted: [Double], where predicate: (Double) -> Bool) -> Int {
        var lower = 0, upper = sorted.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if predicate(sorted[middle]) { upper = middle } else { lower = middle + 1 }
        }
        return lower
    }

    private struct Opening: Sendable, Equatable {
        let original: Range<Int64>
        let programSeam: Int64
        let displayStart: Int64
    }
    private let openings: [Opening]

    init(cuts: ManualCutTimeline = .unedited, program: ProgramTimeline? = nil, expanded: ManualEpisodeCut? = nil) {
        self.cuts = cuts
        canonicalCuts = program?.cuts ?? cuts
        dialogue = program?.dialogueSpans ?? []
        insertions = program?.insertions ?? []
        insertionBoundaries = insertions.map { Double($0.baseFrame) / 48_000 }
        var inserted = 0.0
        insertedSeconds = insertions.map {
            inserted += Double($0.region.durationFrames) / 48_000
            return inserted
        }
        usesProgram = program != nil
        cutGeometry = CutGeometry(cuts)
        canonicalCutGeometry = canonicalCuts == cuts ? cutGeometry : CutGeometry(canonicalCuts)
        dialogueBoundaries = (program?.dialogueSpans ?? []).flatMap {
            [Double($0.originalFrames.lowerBound) / 48_000, Double($0.originalFrames.upperBound) / 48_000]
        }.sorted()
        var restored: [Range<Int64>] = []
        if let program, expanded != nil {
            var first = 0
            for removal in program.cuts.removals {
                var cursor = removal.lowerBound
                while first < cuts.removals.count, cuts.removals[first].upperBound <= cursor { first += 1 }
                for keptCut in cuts.removals[first...] {
                    if keptCut.lowerBound >= removal.upperBound { break }
                    if cursor < keptCut.lowerBound { restored.append(cursor..<min(keptCut.lowerBound, removal.upperBound)) }
                    cursor = max(cursor, keptCut.upperBound)
                }
                if cursor < removal.upperBound { restored.append(cursor..<removal.upperBound) }
            }
        }
        var offset: Int64 = 0
        openings = restored.map { original in
            let base = (program?.cuts ?? cuts).editedFrame(forAlignedFrame: original.lowerBound)
            let seam = base + (program?.insertions ?? []).filter { $0.baseFrame <= base }
                .reduce(0) { $0 + $1.region.durationFrames }
            let opening = Opening(original: original, programSeam: seam, displayStart: seam + offset)
            offset += Int64(original.count)
            return opening
        }
    }

    var hasInsertions: Bool { !insertions.isEmpty }
    var hasExpandedCut: Bool { !openings.isEmpty }
    var reviewOnlyDisplayRanges: [Range<Double>] {
        openings.map {
            let start = Double($0.displayStart) / 48_000
            return start..<(start + Double($0.original.count) / 48_000)
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.cuts == rhs.cuts && lhs.canonicalCuts == rhs.canonicalCuts && lhs.dialogue == rhs.dialogue
            && lhs.insertions == rhs.insertions && lhs.usesProgram == rhs.usesProgram
            && lhs.openings == rhs.openings
    }

    func editedTime(forAlignedTime time: Double) -> Double {
        forward(time, followingInsertions: true)
    }

    private func forward(_ time: Double, followingInsertions: Bool) -> Double {
        guard !insertions.isEmpty else { return cutGeometry.editedTime(time) }
        let base = canonicalCutGeometry.editedTime(time)
        let restoredEndpoint = openings.contains {
            time > Double($0.original.lowerBound) / 48_000 && time <= Double($0.original.upperBound) / 48_000
        }
        let count = Self.firstIndex(in: insertionBoundaries) { boundary in
            followingInsertions || restoredEndpoint ? boundary > base : boundary >= base
        }
        let shift = count == 0 ? 0 : insertedSeconds[count - 1]
        return cutGeometry.editedTime(time) + shift
    }

    func displayTime(forProgramTime time: Double) -> Double {
        time + openings.filter { time >= Double($0.programSeam) / 48_000 }
            .reduce(0) { $0 + Double($1.original.count) / 48_000 }
    }

    /// Expanded removed audio has no production coordinate; insertion-only program time has no
    /// recorder inverse. Neither refusal may be used as an alignment anchor or a saved clip position.
    func programTime(forDisplayTime time: Double) -> Double? {
        guard time.isFinite else { return nil }
        var removed = 0.0
        for opening in openings {
            let start = Double(opening.displayStart) / 48_000
            let duration = Double(opening.original.count) / 48_000
            if time >= start, time < start + duration { return nil }
            if time >= start + duration { removed += duration }
        }
        return time - removed
    }

    /// Keep a cursor inside a retained region, or clamp a removed offset to its new seam.
    /// This is presentation state only, including Show cut's separate display offsets.
    func reprojectInsertedDisplayTime(_ time: Double, to next: Self) -> Double? {
        guard let program = programTime(forDisplayTime: time),
              let index = insertions.firstIndex(where: {
                  program >= Double($0.programFrames.lowerBound) / 48_000
                      && program < Double($0.programFrames.upperBound) / 48_000
              }) else { return nil }
        let prior = insertions[index]
        let offset = program - Double(prior.programFrames.lowerBound) / 48_000
        let destination: Double
        if let retained = next.insertions.first(where: { $0.region.id == prior.region.id }) {
            destination = Double(retained.programFrames.lowerBound) / 48_000
                + min(offset, Double(retained.region.durationFrames) / 48_000)
        } else {
            let base: Int64
            switch prior.region.anchor {
            case .dialogue(let anchor): base = next.canonicalCuts.editedFrame(forAlignedFrame: anchor.frame)
            case .programOrigin(let frame): base = frame
            case .absolute, .insertion: return nil
            }
            let preceding = Set(insertions.prefix(index).map(\.region.id))
            let inserted = next.insertions.filter {
                $0.baseFrame < base || $0.baseFrame == base && preceding.contains($0.region.id)
            }.reduce(0.0) { $0 + Double($1.region.durationFrames) / 48_000 }
            destination = Double(base) / 48_000 + inserted
        }
        return next.displayTime(forProgramTime: destination)
    }

    func originalTime(forDisplayTime time: Double) -> Double? {
        guard time.isFinite, abs(time) <= 172_800 else { return nil }
        guard usesProgram else { return cuts.alignedTime(forEditedTime: time) }
        if let opening = openings.first(where: {
            time >= Double($0.displayStart) / 48_000
                && time < Double($0.displayStart + Int64($0.original.count)) / 48_000
        }) {
            return Double(opening.original.lowerBound) / 48_000 + time - Double(opening.displayStart) / 48_000
        }
        guard let program = programTime(forDisplayTime: time) else { return nil }
        let frame = program * 48_000
        guard let span = dialogue.first(where: {
            frame >= Double($0.programFrames.lowerBound) && frame < Double($0.programFrames.upperBound)
        }) else {
            if let last = dialogue.last, frame == Double(last.programFrames.upperBound) {
                return Double(last.originalFrames.upperBound) / 48_000
            }
            return nil
        }
        return Double(span.originalFrames.lowerBound) / 48_000
            + program - Double(span.programFrames.lowerBound) / 48_000
    }

    /// The upper bound of a half-open dialogue selection belongs to the preceding dialogue,
    /// not the insertion or removed interval that starts there. This is not a sample inverse.
    func originalTime(forExclusiveDisplayEnd time: Double) -> Double? {
        guard time.isFinite, abs(time) <= 172_800 else { return nil }
        guard usesProgram else {
            var removed = 0.0
            for removal in cuts.removals {
                if time <= Double(removal.lowerBound) / 48_000 - removed { break }
                removed += Double(removal.count) / 48_000
            }
            return time + removed
        }
        var program = time
        for opening in openings {
            let start = Double(opening.displayStart) / 48_000
            let end = start + Double(opening.original.count) / 48_000
            if time > start, time <= end { return nil }
            if time > end { program -= Double(opening.original.count) / 48_000 }
        }
        let frame = program * 48_000
        guard let span = dialogue.last(where: {
            frame > Double($0.programFrames.lowerBound) && frame <= Double($0.programFrames.upperBound)
        }) else { return nil }
        return Double(span.originalFrames.lowerBound) / 48_000
            + program - Double(span.programFrames.lowerBound) / 48_000
    }

    func alignedTime(forEditedTime time: Double) -> Double {
        originalTime(forDisplayTime: time) ?? .nan
    }

    func keptAlignedRanges(in range: ClosedRange<Double>) -> [ClosedRange<Double>] {
        originalRanges(in: range)
    }

    struct Segment: Sendable {
        let aligned: Range<Int64>
        let displayed: Range<Int64>
    }

    func alignedSegments(forDisplayFrames frames: Range<Int64>, includingExpandedCuts: Bool = true) -> [Segment] {
        guard usesProgram else {
            var cursor = frames.lowerBound
            return cuts.alignedRanges(forEditedFrames: frames).map {
                let display = cursor..<(cursor + Int64($0.count))
                cursor = display.upperBound
                return Segment(aligned: $0, displayed: display)
            }
        }
        var result: [Segment] = []
        for span in dialogue {
            let start = Int64((displayTime(forProgramTime: Double(span.programFrames.lowerBound) / 48_000) * 48_000).rounded())
            let end = start + Int64(span.programFrames.count)
            let lo = max(start, frames.lowerBound), hi = min(end, frames.upperBound)
            if lo < hi {
                let original = span.originalFrames.lowerBound + lo - start
                result.append(.init(aligned: original..<(original + hi - lo), displayed: lo..<hi))
            }
        }
        for opening in openings where includingExpandedCuts {
            let seam = opening.displayStart
            let lo = max(seam, frames.lowerBound), hi = min(seam + Int64(opening.original.count), frames.upperBound)
            if lo < hi {
                let original = opening.original.lowerBound + lo - seam
                result.append(.init(aligned: original..<(original + hi - lo), displayed: lo..<hi))
            }
        }
        return result.sorted { $0.displayed.lowerBound < $1.displayed.lowerBound }
    }

    func originalRanges(in range: ClosedRange<Double>) -> [ClosedRange<Double>] {
        return cutGeometry.keptRanges(in: range).flatMap { kept in
            let first = Self.firstIndex(in: dialogueBoundaries) { $0 > kept.lowerBound }
            let last = Self.firstIndex(in: dialogueBoundaries) { $0 >= kept.upperBound }
            let interior = first < last ? Array(dialogueBoundaries[first..<last]) : []
            let splits = [kept.lowerBound] + interior + [kept.upperBound]
            return zip(splits, splits.dropFirst()).map { $0...$1 }
        }
    }

    func displayRange(forOriginalRange range: ClosedRange<Double>) -> ClosedRange<Double> {
        let lo = forward(range.lowerBound, followingInsertions: true)
        let hi = max(lo, forward(range.upperBound, followingInsertions: false))
        return lo...hi
    }

    /// Bins entirely between seams translate by one constant; split only bins touching a seam.
    func forEachCutDisplayRange(in strokes: [AlignmentWaveformStroke],
                                _ draw: (AlignmentWaveformStroke, Double, Double) -> Void) {
        var cut = 0
        for stroke in strokes {
            let range = stroke.displayRange
            guard stroke.mapped else {
                draw(stroke, range.lowerBound, range.upperBound)
                continue
            }
            if cut > 0 && range.lowerBound < cutGeometry.ends[cut - 1] {
                cut = Self.firstIndex(in: cutGeometry.ends) { $0 > range.lowerBound }
            }
            while cut < cutGeometry.ends.count && cutGeometry.ends[cut] <= range.lowerBound { cut += 1 }
            if cut == cutGeometry.ranges.count || range.upperBound < cutGeometry.ranges[cut].lowerBound {
                let shift = cutGeometry.removedBefore[cut]
                draw(stroke, range.lowerBound - shift, range.upperBound - shift)
            } else {
                for span in cutGeometry.keptRanges(in: range) {
                    draw(stroke, cutGeometry.editedTime(span.lowerBound), cutGeometry.editedTime(span.upperBound))
                }
            }
        }
    }

    func project(_ strokes: [AlignmentWaveformStroke]) -> [AlignmentWaveformStroke] {
        var result: [AlignmentWaveformStroke] = []
        result.reserveCapacity(strokes.count)
        for stroke in strokes {
            guard stroke.mapped else {
                result.append(stroke)
                continue
            }
            let full = stroke.displayRange.upperBound - stroke.displayRange.lowerBound
            let scale = full > 0 ? (stroke.groupRange.upperBound - stroke.groupRange.lowerBound) / full : 0
            func append(_ span: ClosedRange<Double>) {
                let groupStart = stroke.groupRange.lowerBound + (span.lowerBound - stroke.displayRange.lowerBound) * scale
                let groupEnd = stroke.groupRange.lowerBound + (span.upperBound - stroke.displayRange.lowerBound) * scale
                let source = stroke.sourceSeconds + (groupStart + groupEnd) / 2 - stroke.groupSeconds
                let display = displayRange(forOriginalRange: span)
                result.append(AlignmentWaveformStroke(sourceSeconds: source,
                    groupSeconds: (groupStart + groupEnd) / 2,
                    displaySeconds: (display.lowerBound + display.upperBound) / 2,
                    low: stroke.low, high: stroke.high, mapped: true, epoch: stroke.epoch,
                    displayRange: display, groupRange: groupStart...groupEnd))
            }
            let cut = Self.firstIndex(in: cutGeometry.ends) { $0 > stroke.displayRange.lowerBound }
            let boundary = Self.firstIndex(in: dialogueBoundaries) { $0 > stroke.displayRange.lowerBound }
            // Most bins do not straddle an edit. Avoid building temporary split arrays for each one.
            if (cut == cutGeometry.ranges.count || cutGeometry.ranges[cut].lowerBound > stroke.displayRange.upperBound),
               (boundary == dialogueBoundaries.count || dialogueBoundaries[boundary] >= stroke.displayRange.upperBound) {
                append(stroke.displayRange)
            } else {
                for span in originalRanges(in: stroke.displayRange) { append(span) }
            }
        }
        return result
    }
}
