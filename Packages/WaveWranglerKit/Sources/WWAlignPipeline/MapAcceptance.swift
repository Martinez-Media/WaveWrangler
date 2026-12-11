import Foundation
import WWAlignEstimate
import WWCore
import WWDerived
import WWTimeMap

/// One anchor of a manual map: a time in the epoch's source (seconds from the occurrence's first frame) and
/// the aligned time the person says it belongs at.
public struct AlignmentAnchor: Sendable, Hashable, Codable {
    public var sourceSeconds: Double
    public var alignedSeconds: Double

    public init(sourceSeconds: Double, alignedSeconds: Double) {
        self.sourceSeconds = sourceSeconds
        self.alignedSeconds = alignedSeconds
    }
}

/// Canonical transport for the exact anchor pairs behind `manual(.anchors)` while the show schema keeps
/// manual provenance's existing free-text note. The prefix makes ordinary notes unambiguous.
public enum AlignmentAnchorNote {
    private static let prefix = "ww.anchors.v1:"
    private static let sourcePrefix = "ww.anchors.v2:"
    private struct SourceAnchors: Codable {
        let source: SourceID
        let anchors: [AlignmentAnchor]
    }

    public static func encode(_ anchors: [AlignmentAnchor]) -> String {
        guard let data = try? JSONEncoder().encode(anchors) else { return "" }
        return prefix + data.base64EncodedString()
    }

    public static func decode(_ note: String) -> [AlignmentAnchor]? {
        if note.hasPrefix(sourcePrefix),
           let data = Data(base64Encoded: String(note.dropFirst(sourcePrefix.count))) {
            return try? JSONDecoder().decode(SourceAnchors.self, from: data).anchors
        }
        guard note.hasPrefix(prefix),
              let data = Data(base64Encoded: String(note.dropFirst(prefix.count)))
        else { return nil }
        return try? JSONDecoder().decode([AlignmentAnchor].self, from: data)
    }

    public static func encode(_ anchors: [AlignmentAnchor], source: SourceID) -> String {
        guard let data = try? JSONEncoder().encode(SourceAnchors(source: source, anchors: anchors)) else { return "" }
        return sourcePrefix + data.base64EncodedString()
    }

    public static func source(in note: String) -> SourceID? {
        guard note.hasPrefix(sourcePrefix),
              let data = Data(base64Encoded: String(note.dropFirst(sourcePrefix.count)))
        else { return nil }
        return try? JSONDecoder().decode(SourceAnchors.self, from: data).source
    }
}

/// What the person decided for one epoch. There is deliberately no way to pass a `MapProvenance`: this layer
/// chooses provenance itself and can only produce `.timelineReference` (the reference epoch) or
/// `.manual(...)` (a decided epoch). Undecided proposals never enter a playable map.
public enum EpochMapDecision: Sendable, Hashable {
    /// Accept the epoch's current acoustic proposal over the interval it was measured on. Recorded as
    /// `manual(.acceptedAcousticProposal)`: human acceptance of a proposal is not a clock correction. Frames
    /// outside the measured interval stay `outsideCoverage` (no extrapolation, M2-C3).
    case acceptProposal(note: String = "")
    /// Explicitly extend the current proposal's rate and offset over the whole epoch: a separate manual
    /// decision, recorded as `manual(.acceptedAcousticProposal)` with a note saying it was extended.
    case extendProposalToEpoch(note: String = "")
    /// Keep the proposal's early alignment point but place the epoch at original speed.
    case acceptProposalOffsetOnly
    /// Rate correction in ppm (quantized to 1 ppb) and offset in milliseconds (quantized to 1 ns).
    case numeric(ppm: Double, offsetMilliseconds: Double, note: String = "")
    /// At least two anchors; fitted by least squares, quantized like numeric entry.
    case anchors([AlignmentAnchor], note: String = "")
    /// Source-specific anchors preserve the source clock when a recorder group contains multiple files.
    case anchorsForSource(SourceID, [AlignmentAnchor], note: String = "")
    /// Leave the epoch unsupported (rejecting any proposal).
    case unmapped
}

public enum AlignmentAcceptanceError: Error, LocalizedError, Sendable, Equatable {
    case episodeNotFound(EpisodeID)
    case noReference
    /// The reference (or a decided epoch's sources) has no probed facts; analyze it first.
    case referenceFactsUnavailable(SourceID)
    case unknownEpoch(RecordingEpochID)
    /// The reference epoch is the identity by definition; it takes no decision.
    case decisionForReferenceEpoch(RecordingEpochID)
    case noCurrentProposal(RecordingEpochID)
    /// The proposal was measured against a different reference or a different revision of its sources.
    case proposalNotCurrent(RecordingEpochID)
    case invalidNumericEntry(RecordingEpochID, String)
    case insufficientAnchors(RecordingEpochID)
    case invalidAnchors(RecordingEpochID, String)
    /// No source of the epoch has probed facts, so nothing can be placed under the map.
    case noPlaceableSource(RecordingEpochID)
    /// The accepted map claims a clock approval for this epoch. It is never carried forward; decide the
    /// epoch explicitly to replace it.
    case priorMapHasClockApproval(RecordingEpochID)
    case priorMapUnreadable(MapHistoryError)
    case invalidMap(String)
    case history(MapHistoryError)
    case coordinatorShutDown
    /// The analysis (or the accepted map) no longer describes the current sources, format or placements.
    /// Re-analyze; a stale plan is never accepted or applied.
    case analysisStale([AlignmentDependencyChange])
    /// The episode's alignment changed since this acceptance's snapshot (another acceptance was activated,
    /// or the document passed in is not the one last activated). Accept again on the current document.
    case staleSnapshot
    /// A later acceptance on the same snapshot replaced this one; only the latest may be activated.
    case supersededAcceptance
    /// The persisted map revision is not the map this acceptance built.
    case mapContentMismatch

    public var errorDescription: String? {
        switch self {
        case .episodeNotFound: "This episode is no longer available for alignment."
        case .noReference: "Choose a timing reference before aligning tracks."
        case .referenceFactsUnavailable: "The timing reference has not been verified."
        case .unknownEpoch: "The selected recording segment is no longer part of this episode."
        case .decisionForReferenceEpoch: "The timing reference defines the timeline and cannot be moved by an alignment proposal."
        case .noCurrentProposal: "There is no current alignment proposal for this recording segment."
        case .proposalNotCurrent: "This proposal was measured against different timing or recordings."
        case let .invalidNumericEntry(_, reason): "The manual timing values are invalid. \(reason)"
        case .insufficientAnchors: "Place at least two valid anchors before applying anchor-based timing."
        case let .invalidAnchors(_, reason): "The timing anchors cannot be applied. \(reason)"
        case .noPlaceableSource: "No verified recording can be placed using the selected timing."
        case .priorMapHasClockApproval: "The saved clock-approved timing requires an explicit replacement decision."
        case .priorMapUnreadable: "The previously accepted timing could not be read."
        case let .invalidMap(reason): "The alignment could not be verified. \(reason)"
        case .history: "The show's alignment history could not be verified."
        case .coordinatorShutDown: "Alignment processing is no longer available in this session."
        case .analysisStale: "The recordings or timing inputs changed after this alignment was analyzed."
        case .staleSnapshot: "The alignment result no longer matches the current timing."
        case .supersededAcceptance: "A newer alignment result replaced this one."
        case .mapContentMismatch: "The saved timing does not match the alignment result being activated."
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .noReference, .referenceFactsUnavailable, .noPlaceableSource:
            "Check the timing reference, source access, and speaker channels in Recordings & Speakers, then run Align Tracks."
        case .invalidNumericEntry, .insufficientAnchors, .invalidAnchors:
            "Review the manual timing values or anchors before applying them again."
        case .decisionForReferenceEpoch:
            "Choose a target recording other than the timing reference."
        case .priorMapHasClockApproval:
            "Review an explicit replacement for this recording segment before accepting new timing."
        case .coordinatorShutDown:
            "Save the show, then close and reopen its episode window before trying alignment again."
        case .priorMapUnreadable, .history, .mapContentMismatch:
            "Reopen the show to reload its verified alignment history before accepting more timing changes."
        case .staleSnapshot, .supersededAcceptance:
            "Refresh audio to reload the saved timing. If needed, run Align Tracks again and review its results."
        case .episodeNotFound, .unknownEpoch, .noCurrentProposal, .proposalNotCurrent, .analysisStale, .invalidMap:
            "Refresh the episode and run Align Tracks again. Review the current recordings and results before accepting."
        }
    }
}

/// The result of accepting a map: the new document value (persist it), the new accepted revision and map.
/// Only this module creates one; activation re-verifies it against the ledger and the document.
public struct AcceptedAlignment: Sendable {
    public let model: ShowDocumentModel
    public let revision: MapRevisionReference
    public let map: AlignedTimelineMap
    /// Sources with probed facts that the map leaves unplaced because no frame of theirs lies inside their
    /// epoch's supported interval (they are `outsideCoverage` entirely).
    public let sourcesOutsideCoverage: [SourceID]
    /// The verified content identity of the new map revision.
    public var mapContentDigest: String { identity.digest }

    let identity: AcceptedMapIdentity
    let token: UInt64
    let base: AcceptanceLedger.Snapshot
    let result: AcceptanceLedger.Snapshot
}

enum MapAcceptance {
    static let nanosecond: Int64 = 1_000_000_000

    struct Built {
        let map: AlignedTimelineMap
        let inputs: [TimeMapSourceInput]
        let outsideCoverage: [SourceID]
    }

    /// Builds the full aligned map from the plan, probed facts, current analysis records, the person's
    /// decisions and (for undecided epochs) verified prior manual decisions. Pure.
    static func build(
        plan: AlignmentPlan,
        facts: [SourceID: SourceFacts],
        analyses: [RecordingEpochID: EpochAnalysisRecord],
        decisions: [RecordingEpochID: EpochMapDecision],
        prior: AlignedTimelineMap?,
        priorIsCurrent: Bool = false,
        priorAcceptedProposals: [String: String] = [:],
        currentAnalyses: [RecordingEpochID: String] = [:],
        analysisReferences: [RecordingEpochID: AlignmentReferenceChoice] = [:]
    ) throws(AlignmentAcceptanceError) -> Built {
        guard let reference = plan.reference else { throw .noReference }
        guard facts[reference.source] != nil else { throw .referenceFactsUnavailable(reference.source) }
        for epoch in decisions.keys {
            guard let planned = plan.epoch(epoch) else { throw .unknownEpoch(epoch) }
            if epoch == reference.epoch { throw .decisionForReferenceEpoch(epoch) }
            if case let .anchorsForSource(source, _, _) = decisions[epoch],
               !planned.sources.contains(source) { throw .noPlaceableSource(epoch) }
            // A decision needing a proposal is checked where it is applied (`mapping`), which binds the proposal.
        }
        let timelineReference = TimelineReference(group: reference.group, epoch: reference.epoch, occurrence: reference.occurrence)
        var priorMappings: [RecordingEpochID: EpochClockMap.Mapping] = [:]
        if let prior, prior.reference == timelineReference {
            for group in prior.groups {
                for epoch in group.epochs { priorMappings[epoch.epoch] = epoch.mapping }
            }
        }

        var groupOrder: [RecorderGroupID] = []
        var epochsByGroup: [RecorderGroupID: [PlannedEpoch]] = [:]
        for planned in plan.epochs {
            if epochsByGroup[planned.group] == nil { groupOrder.append(planned.group) }
            epochsByGroup[planned.group, default: []].append(planned)
        }

        var groups: [GroupTimeMap] = []
        var inputs: [TimeMapSourceInput] = []
        var outsideCoverage: [SourceID] = []
        for groupID in groupOrder {
            let planned = epochsByGroup[groupID] ?? []
            var epochEnd: [RecordingEpochID: ExactRational] = [:]
            for epoch in planned {
                for source in epoch.sources {
                    guard let sourceFacts = facts[source] else { continue }
                    let end = try exact(sourceFacts.frameCount, Int64(sourceFacts.sampleRate))
                    if let current = epochEnd[epoch.epoch], current >= end { continue }
                    epochEnd[epoch.epoch] = end
                }
            }
            var epochMaps: [EpochClockMap] = []
            var placements: [OccurrencePlacement] = []
            var placedPerEpoch: [RecordingEpochID: Int] = [:]
            for epoch in planned {
                let mapping = try mapping(
                    for: epoch.epoch, reference: reference, end: epochEnd[epoch.epoch],
                    decision: decisions[epoch.epoch], analysis: analyses[epoch.epoch], facts: facts,
                    prior: priorMappings[epoch.epoch], priorIsCurrent: priorIsCurrent,
                    priorAcceptedProposal: priorAcceptedProposals[epoch.epoch.description],
                    currentAnalysis: currentAnalyses[epoch.epoch],
                    analysisReference: analysisReferences[epoch.epoch] ?? reference
                )
                epochMaps.append(EpochClockMap(epoch: epoch.epoch, mapping: mapping))
                for source in epoch.sources {
                    guard let sourceFacts = facts[source] else { continue }
                    guard let placement = try placement(source, facts: sourceFacts, epoch: epoch.epoch, mapping: mapping) else {
                        outsideCoverage.append(source)
                        continue
                    }
                    placements.append(placement)
                    placedPerEpoch[epoch.epoch, default: 0] += 1
                    inputs.append(TimeMapSourceInput(sourceID: source, formatInterpretationVersion: sourceFacts.formatInterpretationVersion))
                }
            }
            for epoch in planned where decisions[epoch.epoch] != nil && decisions[epoch.epoch] != .unmapped && placedPerEpoch[epoch.epoch] == nil {
                throw .noPlaceableSource(epoch.epoch)
            }
            guard !placements.isEmpty else {
                for epoch in planned where decisions[epoch.epoch] != nil { throw .noPlaceableSource(epoch.epoch) }
                continue
            }
            do throws(TimeMapError) {
                groups.append(try GroupTimeMap(group: groupID, reference: timelineReference, epochs: epochMaps, placements: placements))
            } catch {
                throw .invalidMap(String(describing: error))
            }
        }
        do throws(TimeMapError) {
            return Built(map: try AlignedTimelineMap(reference: timelineReference, groups: groups), inputs: inputs, outsideCoverage: outsideCoverage)
        } catch {
            throw .invalidMap(String(describing: error))
        }
    }

    /// The source's frames whose group-clock time `n/F` lies inside the mapping's supported interval (all
    /// of them for an unsupported epoch); `nil` when none does. Frames outside it stay unplaced, so the map
    /// answers `outsideCoverage` for them in both directions instead of extrapolating.
    private static func placement(_ source: SourceID, facts: SourceFacts, epoch: RecordingEpochID, mapping: EpochClockMap.Mapping) throws(AlignmentAcceptanceError) -> OccurrencePlacement? {
        do throws(TimeMapError) {
            let occurrence = try SourceOccurrence(
                id: alignmentOccurrenceID(for: source), source: source,
                nominalRate: NominalRate(Int64(facts.sampleRate)), frameCount: facts.frameCount
            )
            var start: Int64 = 0
            var end = facts.frameCount
            if case let .mapped(segments, _) = mapping, let first = segments.first, let last = segments.last {
                let rate = ExactRational(Int64(facts.sampleRate))
                // u(n) = n/F in [lo, hi)  <=>  n in [ceil(lo*F), ceil(hi*F)).
                let lo = try first.groupClockStart.multiplied(by: rate).ceil()
                let hi = try last.groupClockEnd.multiplied(by: rate).ceil()
                start = Int64(clamping: max(lo, 0))
                end = Int64(clamping: min(hi, Int128(facts.frameCount)))
            }
            guard end > start else { return nil }
            return OccurrencePlacement(occurrence: occurrence, spans: [EpochSpan(startFrame: start, endFrame: end, epoch: epoch, groupClockOffset: .zero)])
        } catch {
            throw .invalidMap(String(describing: error))
        }
    }

    private static func mapping(
        for epoch: RecordingEpochID,
        reference: AlignmentReferenceChoice,
        end: ExactRational?,
        decision: EpochMapDecision?,
        analysis: EpochAnalysisRecord?,
        facts: [SourceID: SourceFacts],
        prior: EpochClockMap.Mapping?,
        priorIsCurrent: Bool,
        priorAcceptedProposal: String?,
        currentAnalysis: String?,
        analysisReference: AlignmentReferenceChoice
    ) throws(AlignmentAcceptanceError) -> EpochClockMap.Mapping {
        if epoch == reference.epoch {
            guard let end else { throw .referenceFactsUnavailable(reference.source) }
            return .mapped(segments: [try segment(end: end, rate: .one, offset: .zero)], provenance: .timelineReference)
        }
        guard let decision else {
            if let prior {
                if case let .mapped(_, provenance) = prior, provenance.kind.isClockApproved {
                    throw .priorMapHasClockApproval(epoch)
                }
                if priorIsCurrent {
                    switch prior {
                    case let .mapped(_, .manual(correction))
                        where correction.basis == .numericEntry || correction.basis == .anchors:
                        return prior
                    case let .mapped(segments, .manual(correction))
                        where correction.basis == .acceptedAcousticProposal:
                        if currentAnalysis == nil {
                            return prior
                        }
                        if let analysis, let proposal = analysis.proposal,
                           isCurrent(analysis, epoch: epoch, reference: analysisReference, facts: facts),
                           let priorAcceptedProposal, priorAcceptedProposal == currentAnalysis,
                           segments.count == 1, let segment = segments.first,
                           segment == proposal.segment || (
                               correction.note.hasPrefix("proposal extended to the whole epoch")
                               && segment.rateRatio == proposal.segment.rateRatio
                               && segment.alignedOffset == proposal.segment.alignedOffset
                               && segment.groupClockStart <= proposal.segment.groupClockStart
                               && segment.groupClockEnd >= proposal.segment.groupClockEnd
                           ) {
                            return prior
                        }
                    case .unsupported:
                        return prior
                    default:
                        break
                    }
                }
            }
            // A current proposal remains available in the analysis report for review, never in an
            // accepted, playable map merely because a different epoch was accepted.
            return .unsupported(analysis?.abstention?.abstentionReason?.unsupportedReason ?? .notAttempted)
        }
        let rate: ExactRational
        let offset: ExactRational
        let basis: ManualCorrection.Basis
        let note: String
        switch decision {
        case .unmapped:
            // Reject: back to U8. A rejected proposal records `notAttempted`; an abstention keeps its reason.
            return .unsupported(analysis?.abstention?.abstentionReason?.unsupportedReason ?? .notAttempted)
        case let .acceptProposal(text):
            guard let analysis, let proposal = analysis.proposal else { throw .noCurrentProposal(epoch) }
            guard isCurrent(analysis, epoch: epoch, reference: analysisReference, facts: facts) else { throw .proposalNotCurrent(epoch) }
            guard end != nil else { throw .noPlaceableSource(epoch) }
            // The measured interval only; frames outside it stay outsideCoverage.
            return .mapped(segments: [proposal.segment], provenance: .manual(ManualCorrection(basis: .acceptedAcousticProposal, note: text)))
        case let .extendProposalToEpoch(text):
            guard let analysis, let proposal = analysis.proposal else { throw .noCurrentProposal(epoch) }
            guard isCurrent(analysis, epoch: epoch, reference: analysisReference, facts: facts) else { throw .proposalNotCurrent(epoch) }
            rate = proposal.segment.rateRatio
            offset = proposal.segment.alignedOffset
            basis = .acceptedAcousticProposal
            note = Self.extendedNote(text)
        case .acceptProposalOffsetOnly:
            guard let analysis, let proposal = analysis.proposal else { throw .noCurrentProposal(epoch) }
            guard isCurrent(analysis, epoch: epoch, reference: analysisReference, facts: facts) else { throw .proposalNotCurrent(epoch) }
            (rate, offset) = try numeric(epoch, ppm: 0, offsetSeconds: proposal.offsetOnlySeconds)
            basis = .acceptedAcousticProposal
            note = analysis.isQuickMatch
                ? "Quick Match: one early shared passage; offset only at original speed. Later timing was not verified."
                : "Offset only at original speed, using the beginning of the measured interval."
        case let .numeric(ppm, offsetMilliseconds, text):
            (rate, offset) = try numeric(epoch, ppm: ppm, offsetSeconds: offsetMilliseconds / 1000)
            basis = .numericEntry
            note = text
        case let .anchors(anchors, text):
            (rate, offset) = try fit(epoch, anchors: anchors)
            basis = .anchors
            note = text.isEmpty ? AlignmentAnchorNote.encode(anchors) : text
        case let .anchorsForSource(source, anchors, text):
            guard facts[source] != nil else { throw .noPlaceableSource(epoch) }
            (rate, offset) = try fit(epoch, anchors: anchors)
            basis = .anchors
            note = text.isEmpty ? AlignmentAnchorNote.encode(anchors, source: source) : text
        }
        guard let end else { throw .noPlaceableSource(epoch) }
        let segment: AffineClockSegment
        do throws(AlignmentAcceptanceError) {
            segment = try Self.segment(end: end, rate: rate, offset: offset)
        } catch {
            if case .invalidMap(let detail) = error, decision != .unmapped {
                if case .anchors = decision { throw .invalidAnchors(epoch, detail) }
                if case .anchorsForSource = decision { throw .invalidAnchors(epoch, detail) }
                throw .invalidNumericEntry(epoch, detail)
            }
            throw error
        }
        return .mapped(segments: [segment], provenance: .manual(ManualCorrection(basis: basis, note: note)))
    }

    /// The note recorded when a person extends a proposal beyond its measured interval.
    static func extendedNote(_ text: String) -> String {
        text.isEmpty ? "proposal extended to the whole epoch" : "proposal extended to the whole epoch: \(text)"
    }

    /// The record was measured against this reference and the sources' current revisions.
    private static func isCurrent(_ analysis: EpochAnalysisRecord, epoch: RecordingEpochID, reference: AlignmentReferenceChoice, facts: [SourceID: SourceFacts]) -> Bool {
        analysis.reference.source == reference.source && analysis.reference.epoch == reference.epoch
            && analysis.reference.group == reference.group && analysis.target.epoch == epoch
            && facts[analysis.reference.source]?.revisionToken == analysis.reference.revisionToken
            && facts[analysis.target.source]?.revisionToken == analysis.target.revisionToken
    }

    /// One segment over the whole placed span `[0, end)` (every source of the epoch starts at group-clock 0).
    private static func segment(end: ExactRational, rate: ExactRational, offset: ExactRational) throws(AlignmentAcceptanceError) -> AffineClockSegment {
        do throws(TimeMapError) {
            return try AffineClockSegment(groupClockStart: .zero, groupClockEnd: end, rateRatio: rate, alignedOffset: offset)
        } catch {
            throw .invalidMap(String(describing: error))
        }
    }

    private static func exact(_ numerator: Int64, _ denominator: Int64) throws(AlignmentAcceptanceError) -> ExactRational {
        do throws(TimeMapError) {
            return try ExactRational(numerator, denominator)
        } catch {
            throw .invalidMap(String(describing: error))
        }
    }

    /// `a = 1 + ppb/1e9`, `b = ns/1e9`, both rounded half away from zero from the typed values.
    static func numeric(_ epoch: RecordingEpochID, ppm: Double, offsetSeconds: Double) throws(AlignmentAcceptanceError) -> (ExactRational, ExactRational) {
        guard ppm.isFinite, offsetSeconds.isFinite else { throw .invalidNumericEntry(epoch, "values must be finite") }
        let ppb = (ppm * 1000).rounded()
        let ns = (offsetSeconds * 1e9).rounded()
        // The rate envelope is [1/2, 2] (|ppm| <= 1e6) and times are bounded by 2^31 s.
        guard abs(ppb) <= 1e9 else { throw .invalidNumericEntry(epoch, "rate correction outside ±1,000,000 ppm") }
        guard abs(ns) < 2.1e18 else { throw .invalidNumericEntry(epoch, "offset outside the supported time range") }
        let rate: ExactRational
        let offset: ExactRational
        do throws(TimeMapError) {
            rate = try ExactRational(nanosecond + Int64(ppb), nanosecond)
            offset = try ExactRational(Int64(ns), nanosecond)
        } catch {
            throw .invalidNumericEntry(epoch, String(describing: error))
        }
        guard rate > .zero else { throw .invalidNumericEntry(epoch, "rate must be positive") }
        return (rate, offset)
    }

    /// Least-squares `aligned = a * source + b` through the anchors, then quantized like numeric entry.
    static func fit(_ epoch: RecordingEpochID, anchors: [AlignmentAnchor]) throws(AlignmentAcceptanceError) -> (ExactRational, ExactRational) {
        guard anchors.count >= 2 else { throw .insufficientAnchors(epoch) }
        guard anchors.allSatisfy({ $0.sourceSeconds.isFinite && $0.alignedSeconds.isFinite && $0.sourceSeconds >= 0 }) else {
            throw .invalidAnchors(epoch, "anchor times must be finite and source times non-negative")
        }
        guard Set(anchors.map { ($0.sourceSeconds * 1e9).rounded() }).count == anchors.count else {
            throw .invalidAnchors(epoch, "two anchors share a source time")
        }
        let n = Double(anchors.count)
        let meanU = anchors.reduce(0) { $0 + $1.sourceSeconds } / n
        let meanT = anchors.reduce(0) { $0 + $1.alignedSeconds } / n
        var suu = 0.0
        var sut = 0.0
        for anchor in anchors {
            let du = anchor.sourceSeconds - meanU
            suu += du * du
            sut += du * (anchor.alignedSeconds - meanT)
        }
        guard suu > 0 else { throw .invalidAnchors(epoch, "anchors must span time") }
        let a = sut / suu
        guard a.isFinite, a > 0 else { throw .invalidAnchors(epoch, "the anchors do not describe a forward-running clock") }
        let b = meanT - a * meanU
        do throws(AlignmentAcceptanceError) {
            return try numeric(epoch, ppm: (a - 1) * 1e6, offsetSeconds: b)
        } catch {
            if case let .invalidNumericEntry(_, detail) = error { throw .invalidAnchors(epoch, detail) }
            throw error
        }
    }
}
